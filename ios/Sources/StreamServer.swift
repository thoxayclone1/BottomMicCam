import Darwin
import Foundation
import Network
import UIKit

/// TCP streaming server (Port 45888) + UDP LAN discovery beacon (Port 45889).
/// Listening on TCP 45888 accepts BOTH USB Lightning (via Windows usbmuxd -> 127.0.0.1:45888)
/// AND Wi-Fi LAN connections seamlessly.
final class StreamServer {
    private let networkQueue = DispatchQueue(label: "com.bottommiccam.network", qos: .userInteractive)
    private var listener: NWListener?
    private var activeConnection: NWConnection?

    private var inFlightVideoCount: Int = 0
    private let maxInFlightVideo: Int = 12
    private var needsKeyFrameAfterDrop: Bool = false
    private var lastKeyFrameRequestTime: CFAbsoluteTime = 0

    private var beaconTimer: DispatchSourceTimer?
    private var beaconSocketFD: Int32 = -1
    private var deviceName: String = "iPhone"

    var onClientStateChanged: ((Bool, String, String) -> Void)? // (connected, peerDescription, connectionKind)
    var onListenerStateChanged: ((Bool, String) -> Void)?      // (ready, statusText)
    var onControlCommand: ((ControlCommand) -> Void)?
    var onRequestKeyFrame: (() -> Void)?
    var onBytesSent: ((Int) -> Void)?
    private var permissionBrowser: NWBrowser?

    deinit {
        stop()
    }

    func start(deviceName: String) {
        self.deviceName = deviceName
        networkQueue.async { [weak self] in
            self?.triggerLocalNetworkPermissionLocked()
            self?.startListenerLocked()
            self?.startDiscoveryBeaconLocked()
        }
    }

    func stop() {
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.stopDiscoveryBeaconLocked()
            self.permissionBrowser?.cancel()
            self.permissionBrowser = nil
            self.activeConnection?.cancel()
            self.activeConnection = nil
            self.listener?.cancel()
            self.listener = nil
        }
    }

    func sendVideo(annexB: Data, isKeyframe: Bool, timestampMs: UInt32) {
        networkQueue.async { [weak self] in
            guard let self, let conn = self.activeConnection, conn.state == .ready else { return }

            // Drop stale non-keyframe frames only under sustained backpressure so normal 60fps bursts flow smoothly
            if self.inFlightVideoCount >= self.maxInFlightVideo {
                if !isKeyframe {
                    self.needsKeyFrameAfterDrop = true
                    return
                }
            }

            if self.needsKeyFrameAfterDrop {
                if isKeyframe {
                    self.needsKeyFrameAfterDrop = false
                } else {
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - self.lastKeyFrameRequestTime >= 0.6 {
                        self.lastKeyFrameRequestTime = now
                        self.onRequestKeyFrame?()
                    }
                    return
                }
            }

            let flags: UInt8 = isKeyframe ? 0x01 : 0x00
            let packet = PacketBuilder.makePacket(type: .video, flags: flags, timestampMs: timestampMs, payload: annexB)
            self.inFlightVideoCount += 1
            self.onBytesSent?(packet.count)

            conn.send(content: packet, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.inFlightVideoCount = max(0, self.inFlightVideoCount - 1)
                if error != nil {
                    self.dropConnectionLocked(conn)
                }
            })
        }
    }

    func sendAudio(pcmData: Data, timestampMs: UInt32) {
        networkQueue.async { [weak self] in
            guard let self, let conn = self.activeConnection, conn.state == .ready else { return }
            let packet = PacketBuilder.makePacket(type: .audio, flags: 0, timestampMs: timestampMs, payload: pcmData)
            self.onBytesSent?(packet.count)
            conn.send(content: packet, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.dropConnectionLocked(conn)
                }
            })
        }
    }

    func sendStatus(_ status: StatusPayload) {
        guard let json = try? JSONEncoder().encode(status) else { return }
        networkQueue.async { [weak self] in
            guard let self, let conn = self.activeConnection, conn.state == .ready else { return }
            let packet = PacketBuilder.makePacket(type: .status, flags: 0, timestampMs: 0, payload: json)
            conn.send(content: packet, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.dropConnectionLocked(conn)
                }
            })
        }
    }

    /// Triggers iOS 17 Local Network Privacy prompt explicitly via Bonjour browser.
    private func triggerLocalNetworkPermissionLocked() {
        permissionBrowser?.cancel()
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_bottommiccam._tcp", domain: "local.")
        let browser = NWBrowser(for: descriptor, using: .tcp)
        browser.start(queue: networkQueue)
        permissionBrowser = browser
        networkQueue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.permissionBrowser?.cancel()
            self?.permissionBrowser = nil
        }
    }

    private func startListenerLocked() {
        listener?.cancel()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 5

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        guard let port = NWEndpoint.Port(rawValue: StreamConstants.tcpPort),
              let newListener = try? NWListener(using: params, on: port) else {
            DispatchQueue.main.async { [weak self] in
                self?.onListenerStateChanged?(false, "Lỗi mở cổng 45888")
            }
            return
        }

        // Advertising Bonjour service matching Info.plist NSBonjourServices ensures iOS 17 allows LAN traffic
        newListener.service = NWListener.Service(name: deviceName, type: "_bottommiccam._tcp")

        newListener.newConnectionHandler = { [weak self] newConn in
            self?.acceptConnectionLocked(newConn)
        }

        newListener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                DispatchQueue.main.async {
                    self.onListenerStateChanged?(true, "TCP OK")
                }
            case .waiting(let err):
                let msg = "Chờ Mạng cục bộ (\(err.localizedDescription))"
                DispatchQueue.main.async {
                    self.onListenerStateChanged?(false, msg)
                }
            case .failed(let err):
                let msg = "Lỗi TCP (\(err.localizedDescription))"
                DispatchQueue.main.async {
                    self.onListenerStateChanged?(false, msg)
                }
                self.networkQueue.asyncAfter(deadline: .now() + 1.5) {
                    self.startListenerLocked()
                }
            default:
                break
            }
        }

        newListener.start(queue: networkQueue)
        self.listener = newListener
    }

    private func acceptConnectionLocked(_ newConn: NWConnection) {
        if let existing = activeConnection {
            existing.stateUpdateHandler = nil
            existing.cancel()
        }

        activeConnection = newConn
        inFlightVideoCount = 0
        needsKeyFrameAfterDrop = false

        let (peerDesc, kind) = describeEndpoint(newConn.endpoint)

        newConn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onRequestKeyFrame?()
                DispatchQueue.main.async {
                    self.onClientStateChanged?(true, peerDesc, kind)
                }
                self.receiveNextHeaderLocked(on: newConn)
            case .failed, .cancelled:
                self.dropConnectionLocked(newConn)
            default:
                break
            }
        }

        newConn.start(queue: networkQueue)
    }

    private func dropConnectionLocked(_ conn: NWConnection) {
        guard activeConnection === conn else { return }
        activeConnection = nil
        inFlightVideoCount = 0
        needsKeyFrameAfterDrop = false
        conn.stateUpdateHandler = nil
        conn.cancel()
        DispatchQueue.main.async { [weak self] in
            self?.onClientStateChanged?(false, "Chờ kết nối PC...", "none")
        }
    }

    private func receiveNextHeaderLocked(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: StreamConstants.headerSize, maximumLength: StreamConstants.headerSize) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                self.dropConnectionLocked(conn)
                return
            }
            guard let header = data, header.count == StreamConstants.headerSize else {
                self.dropConnectionLocked(conn)
                return
            }

            let bytes = [UInt8](header)
            guard bytes[0] == StreamConstants.magic[0],
                  bytes[1] == StreamConstants.magic[1],
                  bytes[2] == StreamConstants.magic[2],
                  bytes[3] == StreamConstants.magic[3] else {
                self.dropConnectionLocked(conn)
                return
            }

            let typeRaw = bytes[4]
            let payloadLen = Int(
                UInt32(bytes[8]) |
                (UInt32(bytes[9]) << 8) |
                (UInt32(bytes[10]) << 16) |
                (UInt32(bytes[11]) << 24)
            )

            guard payloadLen >= 0, payloadLen <= 1_048_576 else {
                self.dropConnectionLocked(conn)
                return
            }

            if payloadLen == 0 {
                self.handleIncomingPacket(typeRaw: typeRaw, payload: Data())
                self.receiveNextHeaderLocked(on: conn)
            } else {
                conn.receive(minimumIncompleteLength: payloadLen, maximumLength: payloadLen) { [weak self] payloadData, _, done, err in
                    guard let self else { return }
                    if err != nil || done {
                        self.dropConnectionLocked(conn)
                        return
                    }
                    if let payloadData {
                        self.handleIncomingPacket(typeRaw: typeRaw, payload: payloadData)
                    }
                    self.receiveNextHeaderLocked(on: conn)
                }
            }
        }
    }

    private func handleIncomingPacket(typeRaw: UInt8, payload: Data) {
        guard let packetType = PacketType(rawValue: typeRaw) else { return }
        switch packetType {
        case .control:
            if let cmd = try? JSONDecoder().decode(ControlCommand.self, from: payload) {
                DispatchQueue.main.async { [weak self] in
                    self?.onControlCommand?(cmd)
                }
            }
        case .ping:
            break
        default:
            break
        }
    }

    private func describeEndpoint(_ endpoint: NWEndpoint) -> (String, String) {
        let raw = String(describing: endpoint)
        if raw.contains("127.0.0.1") || raw.contains("::1") || raw.contains("localhost") {
            return ("USB Lightning (127.0.0.1)", "USB")
        }
        return ("Wi-Fi (\(raw))", "Wi-Fi")
    }

    // MARK: - UDP Discovery Beacon (Wi-Fi LAN)

    private func startDiscoveryBeaconLocked() {
        stopDiscoveryBeaconLocked()

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        var broadcastEnable: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcastEnable, socklen_t(MemoryLayout<Int32>.size))
        beaconSocketFD = fd

        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 1.5)
        timer.setEventHandler { [weak self] in
            self?.sendDiscoveryBeaconLocked()
        }
        timer.resume()
        beaconTimer = timer
    }

    private func stopDiscoveryBeaconLocked() {
        beaconTimer?.cancel()
        beaconTimer = nil
        if beaconSocketFD >= 0 {
            close(beaconSocketFD)
            beaconSocketFD = -1
        }
    }

    private func sendDiscoveryBeaconLocked() {
        guard beaconSocketFD >= 0 else { return }
        let ip = Self.getWiFiIPAddress() ?? ""
        let payload: [String: Any] = [
            "app": "BottomMicCam",
            "name": deviceName,
            "ip": ip,
            "port": Int(StreamConstants.tcpPort),
            "version": "1.0"
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = StreamConstants.discoveryPort.bigEndian
        addr.sin_addr.s_addr = INADDR_BROADCAST

        data.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.baseAddress else { return }
            withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    _ = sendto(beaconSocketFD, base, data.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    static func getWiFiIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var candidate: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let family = interface.ifa_addr.pointee.sa_family
            if family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name == "en0" || name == "en1" || name.hasPrefix("bridge") {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(
                        interface.ifa_addr,
                        socklen_t(interface.ifa_addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    let ip = String(cString: hostname)
                    if !ip.hasPrefix("169.254.") && ip != "127.0.0.1" {
                        if name == "en0" { return ip }
                        candidate = ip
                    }
                }
            }
            ptr = interface.ifa_next
        }
        return candidate
    }
}
