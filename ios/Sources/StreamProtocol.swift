import Foundation

enum StreamConstants {
    static let magic: [UInt8] = [0x42, 0x4D, 0x43, 0x31] // "BMC1"
    static let headerSize = 16
    static let tcpPort: UInt16 = 45888
    static let discoveryPort: UInt16 = 45889
    static let audioSampleRate: Double = 48_000
    static let audioChannels: Int = 1
    static let audioChunkSamples: Int = 960 // 20 ms at 48 kHz
}

enum PacketType: UInt8 {
    case video = 0x01
    case audio = 0x02
    case status = 0x03
    case control = 0x04
    case ping = 0x05
}

enum PacketBuilder {
    static func makePacket(type: PacketType, flags: UInt8 = 0, timestampMs: UInt32, payload: Data) -> Data {
        var packet = Data(capacity: StreamConstants.headerSize + payload.count)
        packet.append(contentsOf: StreamConstants.magic)
        packet.append(type.rawValue)
        packet.append(flags)
        packet.append(0)
        packet.append(0)
        var lengthLE = UInt32(payload.count).littleEndian
        var tsLE = timestampMs.littleEndian
        withUnsafeBytes(of: &lengthLE) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &tsLE) { packet.append(contentsOf: $0) }
        packet.append(payload)
        return packet
    }
}

enum CameraLens: String, CaseIterable, Codable, Identifiable {
    case front = "front"
    case backWide = "back_wide"
    case backTele = "back_tele"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .front: return "Cam Trước"
        case .backWide: return "Cam Sau 1x"
        case .backTele: return "Cam Sau 2x"
        }
    }
}

enum VideoResolution: String, CaseIterable, Codable, Identifiable {
    case p720 = "720p"
    case p1080 = "1080p"

    var id: String { rawValue }

    var landscapeWidth: Int32 {
        switch self {
        case .p720: return 1280
        case .p1080: return 1920
        }
    }

    var landscapeHeight: Int32 {
        switch self {
        case .p720: return 720
        case .p1080: return 1080
        }
    }
}

enum StreamOrientation: String, CaseIterable, Codable, Identifiable {
    case landscapePortRight = "landscape_right_port" // Charging port on right (rotation 0)
    case landscapePortLeft = "landscape_left_port"   // Charging port on left (rotation 180)
    case portrait = "portrait"                       // Upright portrait (rotation 90)

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .landscapePortRight: return "Ngang (Sạc Phải)"
        case .landscapePortLeft: return "Ngang (Sạc Trái)"
        case .portrait: return "Dọc"
        }
    }

    var rotationAngle: CGFloat {
        switch self {
        case .landscapePortRight: return 0
        case .landscapePortLeft: return 180
        case .portrait: return 90
        }
    }

    var isPortrait: Bool {
        self == .portrait
    }
}

enum AudioSessionPreset: String, CaseIterable, Codable, Identifiable {
    case measurement = "measurement"
    case standard = "standard"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .measurement: return "Raw (Khuyên dùng)"
        case .standard: return "Chuẩn iOS"
        }
    }
}

struct MicSourceInfo: Codable, Identifiable, Equatable {
    let id: Int
    let name: String
    let location: String
    let orientation: String
    let isBottomCandidate: Bool
    var isSelected: Bool
}

struct StatusPayload: Codable {
    let deviceName: String
    let camera: String
    let resolution: String
    let fps: Int
    let bitrateMbps: Double
    let orientation: String
    let mirrored: Bool
    let afAeLocked: Bool
    let exposureBias: Float
    let zoomFactor: Float
    let torchLevel: Float
    let audioMode: String
    let micActiveName: String
    let micActiveOrientation: String
    let micActiveLocation: String
    let micGainDB: Float
    let micMuted: Bool
    let micLevelDB: Float
    let micPeakDB: Float
    let availableMics: [MicSourceInfo]
    let actualFPS: Double
    let actualBitrateMbps: Double
    let thermalState: String
    let batteryPercent: Int
    let batteryCharging: Bool
    let blackout: Bool
    let connectionKind: String
}

struct ControlCommand: Codable {
    let action: String
    let stringValue: String?
    let floatValue: Float?
    let intValue: Int?
    let boolValue: Bool?
}
