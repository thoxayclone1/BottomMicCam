import AVFoundation
import Combine
import Foundation
import UIKit

private final class StreamMetricsCounter {
    private let lock = NSLock()
    private var frameCount: Int = 0
    private var byteCount: Int = 0

    func addFrame() {
        lock.lock()
        frameCount += 1
        lock.unlock()
    }

    func addBytes(_ count: Int) {
        lock.lock()
        byteCount += count
        lock.unlock()
    }

    func consume() -> (frames: Int, bytes: Int) {
        lock.lock()
        let result = (frameCount, byteCount)
        frameCount = 0
        byteCount = 0
        lock.unlock()
        return result
    }
}

@MainActor
final class AppController: ObservableObject {
    // Camera settings
    @Published var selectedLens: CameraLens = .backWide
    @Published var hasTelephoto: Bool = true
    @Published var resolution: VideoResolution = .p1080
    @Published var targetFPS: Int = 30
    @Published var bitrateMbps: Double = 6.0
    @Published var orientation: StreamOrientation = .landscapePortRight
    @Published var mirrored: Bool = false
    @Published var afAeLocked: Bool = false
    @Published var exposureBias: Float = 0.0
    @Published var zoomFactor: Float = 1.0
    @Published var torchLevel: Float = 0.0

    // Audio settings & diagnostics
    @Published var audioPreset: AudioSessionPreset = .measurement
    @Published var micGainDB: Float = 6.0
    @Published var micMuted: Bool = false
    @Published var micLevelDB: Float = -90.0
    @Published var micPeakDB: Float = -90.0
    @Published var availableMics: [MicSourceInfo] = []
    @Published var activeMicName: String = "Đang khởi tạo..."
    @Published var activeMicOrientation: String = "-"
    @Published var activeMicLocation: String = "-"
    @Published var audioStatusNote: String = "Đang khóa Mic chân sạc..."

    // Connection & system health
    @Published var isConnected: Bool = false
    @Published var listenerReady: Bool = false
    @Published var listenerStatusText: String = "Đang mở TCP..."
    @Published var peerDescription: String = "Chờ kết nối PC..."
    @Published var connectionKind: String = "none"
    @Published var wifiIP: String = "Chưa có Wi-Fi"
    @Published var actualFPS: Double = 0.0
    @Published var actualBitrateMbps: Double = 0.0
    @Published var thermalLabel: String = "Mát"
    @Published var batteryPercent: Int = 100
    @Published var batteryCharging: Bool = false
    @Published var blackoutMode: Bool = false
    @Published var permissionsGranted: Bool = false
    @Published var permissionError: String?

    let cameraEngine = CameraCaptureEngine()
    private let audioEngine = BottomMicAudioEngine()
    private let encoder = H264HardwareEncoder()
    private let server = StreamServer()

    private var statsTimer: Timer?
    private let metrics = StreamMetricsCounter()
    private var isStarted = false

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        updateSystemMetrics()
        wireEngines()
    }

    func startIfNeeded() {
        guard !isStarted else { return }
        isStarted = true
        UIApplication.shared.isIdleTimerDisabled = true
        requestPermissionsAndStart()
    }

    private func requestPermissionsAndStart() {
        Task {
            let camGranted = await AVCaptureDevice.requestAccess(for: .video)
            let micGranted = await AVCaptureDevice.requestAccess(for: .audio)

            if camGranted && micGranted {
                self.permissionsGranted = true
                self.permissionError = nil
                self.launchPipelines()
            } else {
                self.permissionsGranted = false
                self.permissionError = "Cần cấp cả quyền Camera và Micro trong Cài đặt iPhone."
            }
        }
    }

    private func launchPipelines() {
        wifiIP = StreamServer.getWiFiIPAddress() ?? "Chỉ USB (Chưa kết nối Wi-Fi)"
        encoder.updateParameters(fps: targetFPS, bitrateMbps: bitrateMbps)
        audioEngine.setGainDB(micGainDB)
        audioEngine.setMuted(micMuted)
        audioEngine.setAudioPreset(audioPreset)

        // Start audio first, then video-only capture session, then re-verify bottom mic lock
        audioEngine.start()
        cameraEngine.start(
            lens: selectedLens,
            resolution: resolution,
            fps: targetFPS,
            orientation: orientation,
            mirrored: mirrored
        )

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.audioEngine.reassertBottomMic()
        }

        server.start(deviceName: UIDevice.current.name)

        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickEverySecond()
            }
        }
    }

    private func wireEngines() {
        let encoderRef = self.encoder
        let serverRef = self.server
        let metricsRef = self.metrics

        cameraEngine.onLensAvailability = { [weak self] hasTele in
            Task { @MainActor in
                self?.hasTelephoto = hasTele
            }
        }

        cameraEngine.onVideoFrame = { pixelBuffer, pts in
            encoderRef.encode(pixelBuffer: pixelBuffer, presentationTimeStamp: pts)
        }

        encoder.onEncodedFrame = { annexB, isKeyframe, tsMs in
            metricsRef.addFrame()
            serverRef.sendVideo(annexB: annexB, isKeyframe: isKeyframe, timestampMs: tsMs)
        }

        audioEngine.onAudioPCM = { pcm, tsMs in
            serverRef.sendAudio(pcmData: pcm, timestampMs: tsMs)
        }

        audioEngine.onMeterUpdate = { [weak self] rmsDB, peakDB in
            Task { @MainActor in
                self?.micLevelDB = rmsDB
                self?.micPeakDB = peakDB
            }
        }

        audioEngine.onDiagnosticsChanged = { [weak self] snap in
            Task { @MainActor in
                guard let self else { return }
                self.availableMics = snap.availableSources
                self.activeMicName = snap.activeSourceName
                self.activeMicOrientation = snap.activeOrientation
                self.activeMicLocation = snap.activeLocation
                self.audioStatusNote = snap.statusMessage
            }
        }

        server.onBytesSent = { byteCount in
            metricsRef.addBytes(byteCount)
        }

        server.onClientStateChanged = { [weak self] connected, desc, kind in
            Task { @MainActor in
                guard let self else { return }
                self.isConnected = connected
                self.peerDescription = desc
                self.connectionKind = kind
                if connected {
                    self.encoder.requestKeyFrame()
                    self.pushStatusToPC()
                }
            }
        }

        server.onListenerStateChanged = { [weak self] ready, text in
            Task { @MainActor in
                guard let self else { return }
                self.listenerReady = ready
                self.listenerStatusText = text
            }
        }

        server.onRequestKeyFrame = {
            encoderRef.requestKeyFrame()
        }

        server.onControlCommand = { [weak self] cmd in
            Task { @MainActor in
                self?.handleRemoteCommand(cmd)
            }
        }
    }

    // MARK: - User & Remote Actions

    func selectLens(_ lens: CameraLens) {
        selectedLens = lens
        zoomFactor = 1.0
        exposureBias = 0.0
        afAeLocked = false
        torchLevel = 0.0
        if lens == .front {
            mirrored = true
            cameraEngine.setMirrored(true)
        } else {
            mirrored = false
            cameraEngine.setMirrored(false)
        }
        cameraEngine.setLens(lens)
        encoder.requestKeyFrame()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.audioEngine.reassertBottomMic()
        }
        pushStatusToPC()
    }

    func setResolutionAndFPS(resolution newRes: VideoResolution, fps newFPS: Int) {
        resolution = newRes
        targetFPS = newFPS
        cameraEngine.setResolution(newRes, fps: newFPS)
        encoder.updateParameters(fps: newFPS, bitrateMbps: bitrateMbps)
        pushStatusToPC()
    }

    func setBitrate(_ mbps: Double) {
        bitrateMbps = max(2.0, min(14.0, mbps))
        encoder.updateParameters(fps: targetFPS, bitrateMbps: bitrateMbps)
        pushStatusToPC()
    }

    func setOrientation(_ newOrientation: StreamOrientation) {
        orientation = newOrientation
        cameraEngine.setOrientation(newOrientation)
        encoder.requestKeyFrame()
        pushStatusToPC()
    }

    func toggleMirror() {
        mirrored.toggle()
        cameraEngine.setMirrored(mirrored)
        pushStatusToPC()
    }

    func toggleAFAELock() {
        afAeLocked.toggle()
        cameraEngine.setAFAELock(afAeLocked)
        pushStatusToPC()
    }

    func tapToFocus(normalizedPoint: CGPoint) {
        afAeLocked = false
        cameraEngine.focusAndExpose(at: normalizedPoint)
    }

    func setExposureBias(_ bias: Float) {
        exposureBias = bias
        cameraEngine.setExposureBias(bias)
        pushStatusToPC()
    }

    func setZoom(_ factor: Float) {
        zoomFactor = factor
        cameraEngine.setZoom(factor)
        pushStatusToPC()
    }

    func setTorch(_ level: Float) {
        torchLevel = level
        cameraEngine.setTorchLevel(level)
        pushStatusToPC()
    }

    func setMicGain(_ db: Float) {
        micGainDB = db
        audioEngine.setGainDB(db)
        pushStatusToPC()
    }

    func toggleMicMute() {
        micMuted.toggle()
        audioEngine.setMuted(micMuted)
        pushStatusToPC()
    }

    func setAudioPreset(_ preset: AudioSessionPreset) {
        audioPreset = preset
        audioEngine.setAudioPreset(preset)
        pushStatusToPC()
    }

    func selectMicSource(id: Int?) {
        audioEngine.selectDataSource(id: id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.pushStatusToPC()
        }
    }

    func toggleBlackout() {
        blackoutMode.toggle()
        pushStatusToPC()
    }

    private func handleRemoteCommand(_ cmd: ControlCommand) {
        switch cmd.action {
        case "switch_camera":
            if let raw = cmd.stringValue, let lens = CameraLens(rawValue: raw) {
                selectLens(lens)
            }
        case "set_resolution":
            if let raw = cmd.stringValue, let res = VideoResolution(rawValue: raw) {
                setResolutionAndFPS(resolution: res, fps: cmd.intValue ?? targetFPS)
            }
        case "set_fps":
            if let f = cmd.intValue {
                setResolutionAndFPS(resolution: resolution, fps: f == 60 ? 60 : 30)
            }
        case "set_bitrate":
            if let b = cmd.floatValue {
                setBitrate(Double(b))
            }
        case "set_orientation":
            if let raw = cmd.stringValue, let ori = StreamOrientation(rawValue: raw) {
                setOrientation(ori)
            }
        case "set_mirror":
            if let m = cmd.boolValue {
                mirrored = m
                cameraEngine.setMirrored(m)
                pushStatusToPC()
            }
        case "set_af_ae_lock":
            if let l = cmd.boolValue {
                afAeLocked = l
                cameraEngine.setAFAELock(l)
                pushStatusToPC()
            }
        case "set_exposure":
            if let e = cmd.floatValue { setExposureBias(e) }
        case "set_zoom":
            if let z = cmd.floatValue { setZoom(z) }
        case "set_torch":
            if let t = cmd.floatValue { setTorch(t) }
        case "set_gain":
            if let g = cmd.floatValue { setMicGain(g) }
        case "set_mute":
            if let m = cmd.boolValue {
                micMuted = m
                audioEngine.setMuted(m)
                pushStatusToPC()
            }
        case "set_audio_mode":
            if let raw = cmd.stringValue, let mode = AudioSessionPreset(rawValue: raw) {
                setAudioPreset(mode)
            }
        case "set_mic_source":
            selectMicSource(id: cmd.intValue)
        case "lock_bottom_mic":
            selectMicSource(id: nil)
        case "lock_back_mic":
            audioEngine.selectBackMic()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.pushStatusToPC()
            }
        case "set_blackout":
            if let b = cmd.boolValue {
                blackoutMode = b
                pushStatusToPC()
            }
        case "request_keyframe":
            encoder.requestKeyFrame()
        default:
            break
        }
    }

    private func tickEverySecond() {
        let (frames, bytes) = metrics.consume()

        actualFPS = Double(frames)
        actualBitrateMbps = (Double(bytes) * 8.0) / 1_000_000.0
        wifiIP = StreamServer.getWiFiIPAddress() ?? "Chỉ USB (Chưa kết nối Wi-Fi)"
        updateSystemMetrics()
        pushStatusToPC()
    }

    private func updateSystemMetrics() {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermalLabel = "Mát"
        case .fair: thermalLabel = "Hơi ấm"
        case .serious: thermalLabel = "Nóng (nên giảm 720p)"
        case .critical: thermalLabel = "Quá nhiệt!"
        @unknown default: thermalLabel = "Không rõ"
        }

        let level = UIDevice.current.batteryLevel
        batteryPercent = level >= 0 ? Int(round(level * 100)) : 100
        let state = UIDevice.current.batteryState
        batteryCharging = (state == .charging || state == .full)
    }

    private func pushStatusToPC() {
        guard isConnected else { return }
        let payload = StatusPayload(
            deviceName: UIDevice.current.name,
            camera: selectedLens.rawValue,
            resolution: resolution.rawValue,
            fps: targetFPS,
            bitrateMbps: bitrateMbps,
            orientation: orientation.rawValue,
            mirrored: mirrored,
            afAeLocked: afAeLocked,
            exposureBias: exposureBias,
            zoomFactor: zoomFactor,
            torchLevel: torchLevel,
            audioMode: audioPreset.rawValue,
            micActiveName: activeMicName,
            micActiveOrientation: activeMicOrientation,
            micActiveLocation: activeMicLocation,
            micGainDB: micGainDB,
            micMuted: micMuted,
            micLevelDB: micLevelDB,
            micPeakDB: micPeakDB,
            availableMics: availableMics,
            actualFPS: actualFPS,
            actualBitrateMbps: actualBitrateMbps,
            thermalState: thermalLabel,
            batteryPercent: batteryPercent,
            batteryCharging: batteryCharging,
            blackout: blackoutMode,
            connectionKind: connectionKind
        )
        server.sendStatus(payload)
    }
}
