import AVFoundation
import Accelerate
import Foundation
import QuartzCore

struct AudioDiagnosticSnapshot {
    let activePortName: String
    let activeSourceName: String
    let activeOrientation: String
    let activeLocation: String
    let sampleRate: Double
    let channels: Int
    let availableSources: [MicSourceInfo]
    let statusMessage: String
}

/// Dedicated AVAudioEngine pipeline that forces the iPhone's Bottom (charging-port)
/// microphone regardless of which camera (front / back 1x / back 2x) is active.
final class BottomMicAudioEngine {
    private let audioQueue = DispatchQueue(label: "com.bottommiccam.audio", qos: .userInteractive)
    private var engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var isRunning = false

    private let stateLock = NSLock()
    private var gainLinear: Float = 1.0
    private var gainDBValue: Float = 0.0
    private var mutedValue: Bool = false
    private var preset: AudioSessionPreset = .measurement
    private var forcedDataSourceID: Int? = nil // nil = auto-lock Bottom mic

    private var pcmAccumulator = Data()
    private let chunkBytes = StreamConstants.audioChunkSamples * MemoryLayout<Int16>.size // 1920 bytes = 20 ms
    private let startTime = CACurrentMediaTime()

    var onAudioPCM: ((Data, UInt32) -> Void)?
    var onMeterUpdate: ((Float, Float) -> Void)? // (rmsDB, peakDB)
    var onDiagnosticsChanged: ((AudioDiagnosticSnapshot) -> Void)?

    private var routeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var lastMeterNotifyTime: CFTimeInterval = 0

    init() {
        registerNotifications()
    }

    deinit {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        stop()
    }

    func setGainDB(_ db: Float) {
        let clamped = max(-12.0, min(24.0, db))
        stateLock.lock()
        gainDBValue = clamped
        gainLinear = powf(10.0, clamped / 20.0)
        stateLock.unlock()
    }

    func setMuted(_ muted: Bool) {
        stateLock.lock()
        mutedValue = muted
        stateLock.unlock()
    }

    func setAudioPreset(_ newPreset: AudioSessionPreset) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.preset = newPreset
            if self.isRunning {
                self.restartLocked()
            }
        }
    }

    func selectDataSource(id: Int?) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.forcedDataSourceID = id
            if self.isRunning {
                self.restartLocked()
            }
        }
    }

    func selectBackMic() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            let session = AVAudioSession.sharedInstance()
            if let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }),
               let back = mic.dataSources?.first(where: { $0.orientation == .back || $0.dataSourceName.lowercased().contains("back") }) {
                self.forcedDataSourceID = back.dataSourceID.intValue
                if self.isRunning {
                    self.restartLocked()
                }
            }
        }
    }

    func start() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.restartLocked()
        }
    }

    func stop() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.stopEngineLocked()
            self.isRunning = false
        }
    }

    func reassertBottomMic() {
        audioQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.applyPreferredBottomMicLocked()
        }
    }

    private func stopEngineLocked() {
        if engine.isRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        } else {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.reset()
        converter = nil
        pcmAccumulator.removeAll(keepingCapacity: true)
    }

    private func restartLocked() {
        stopEngineLocked()
        let snapshot = configureSessionAndMicLocked()
        DispatchQueue.main.async { [weak self] in
            self?.onDiagnosticsChanged?(snapshot)
        }

        // Re-create engine after AVAudioSession reconfiguration to avoid stale hardware format
        engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)

        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            let errSnap = AudioDiagnosticSnapshot(
                activePortName: snapshot.activePortName,
                activeSourceName: snapshot.activeSourceName,
                activeOrientation: snapshot.activeOrientation,
                activeLocation: snapshot.activeLocation,
                sampleRate: 0,
                channels: 0,
                availableSources: snapshot.availableSources,
                statusMessage: "Chưa sẵn sàng phần cứng micro (sampleRate=0)"
            )
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnosticsChanged?(errSnap)
            }
            return
        }

        guard let targetFloatFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: StreamConstants.audioSampleRate,
            channels: AVAudioChannelCount(StreamConstants.audioChannels),
            interleaved: false
        ) else { return }

        guard let audioConverter = AVAudioConverter(from: hwFormat, to: targetFloatFormat) else { return }
        audioConverter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        self.converter = audioConverter

        // Tap size ~20 ms at hardware sample rate
        let tapFrames = AVAudioFrameCount(max(512, Int(hwFormat.sampleRate * 0.020)))
        inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: hwFormat) { [weak self] buffer, _ in
            self?.processInputBuffer(buffer, targetFormat: targetFloatFormat)
        }

        do {
            engine.prepare()
            try engine.start()
            isRunning = true
            let finalSnapshot = readCurrentDiagnosticsLocked(
                availableSources: snapshot.availableSources,
                statusMessage: "Đang thu 48kHz Mono"
            )
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnosticsChanged?(finalSnapshot)
            }
        } catch {
            isRunning = false
            let failSnap = AudioDiagnosticSnapshot(
                activePortName: snapshot.activePortName,
                activeSourceName: snapshot.activeSourceName,
                activeOrientation: snapshot.activeOrientation,
                activeLocation: snapshot.activeLocation,
                sampleRate: hwFormat.sampleRate,
                channels: Int(hwFormat.channelCount),
                availableSources: snapshot.availableSources,
                statusMessage: "Lỗi khởi động AVAudioEngine: \(error.localizedDescription)"
            )
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnosticsChanged?(failSnap)
            }
        }
    }

    private func configureSessionAndMicLocked() -> AudioDiagnosticSnapshot {
        let session = AVAudioSession.sharedInstance()
        var statusNote = "OK"

        do {
            let mode: AVAudioSession.Mode = (preset == .measurement) ? .measurement : .default
            // Deliberately omit .allowBluetooth so Bluetooth accessories don't hijack the bottom mic.
            try session.setCategory(.playAndRecord, mode: mode, options: [.defaultToSpeaker, .mixWithOthers])
            try? session.setPreferredSampleRate(StreamConstants.audioSampleRate)
            try? session.setPreferredIOBufferDuration(0.010)
            try? session.setPreferredInputNumberOfChannels(1)
            try session.setActive(true, options: [])
        } catch {
            statusNote = "Lỗi AVAudioSession: \(error.localizedDescription)"
        }

        let sources = applyPreferredBottomMicLocked()
        return readCurrentDiagnosticsLocked(availableSources: sources, statusMessage: statusNote)
    }

    @discardableResult
    private func applyPreferredBottomMicLocked() -> [MicSourceInfo] {
        let session = AVAudioSession.sharedInstance()
        guard let inputs = session.availableInputs,
              let builtInMic = inputs.first(where: { $0.portType == .builtInMic }) else {
            return []
        }

        try? session.setPreferredInput(builtInMic)

        guard let dataSources = builtInMic.dataSources, !dataSources.isEmpty else {
            return []
        }

        // Choose explicitly requested source or auto-select Bottom/Lower mic
        var chosen: AVAudioSessionDataSourceDescription?
        if let forcedID = forcedDataSourceID {
            chosen = dataSources.first(where: { $0.dataSourceID.intValue == forcedID })
        }

        if chosen == nil {
            chosen = dataSources.first(where: { isBottomMic($0) }) ?? dataSources.first
        }

        if let target = chosen {
            // Avoid stereo polar pattern because iPhone XS Max stereo mixes broken front/back mics
            if let patterns = target.supportedPolarPatterns {
                if patterns.contains(.omnidirectional) {
                    try? target.setPreferredPolarPattern(.omnidirectional)
                } else if patterns.contains(.cardioid) {
                    try? target.setPreferredPolarPattern(.cardioid)
                }
            }
            try? builtInMic.setPreferredDataSource(target)
        }

        try? session.setPreferredInput(builtInMic)
        try? session.setPreferredInputNumberOfChannels(1)

        let activeID = session.currentRoute.inputs.first?.selectedDataSource?.dataSourceID.intValue
            ?? builtInMic.selectedDataSource?.dataSourceID.intValue
            ?? chosen?.dataSourceID.intValue

        return dataSources.map { ds in
            MicSourceInfo(
                id: ds.dataSourceID.intValue,
                name: ds.dataSourceName,
                location: locationLabel(ds.location),
                orientation: orientationLabel(ds.orientation),
                isBottomCandidate: isBottomMic(ds),
                isSelected: ds.dataSourceID.intValue == activeID
            )
        }
    }

    private func readCurrentDiagnosticsLocked(availableSources: [MicSourceInfo], statusMessage: String) -> AudioDiagnosticSnapshot {
        let session = AVAudioSession.sharedInstance()
        let activeInput = session.currentRoute.inputs.first
        let activeDS = activeInput?.selectedDataSource

        let updatedSources = availableSources.map { src in
            var copy = src
            if let currentID = activeDS?.dataSourceID.intValue {
                copy.isSelected = (src.id == currentID)
            }
            return copy
        }

        return AudioDiagnosticSnapshot(
            activePortName: activeInput?.portName ?? "Không tìm thấy Mic",
            activeSourceName: activeDS?.dataSourceName ?? "Mặc định (Mic chính)",
            activeOrientation: orientationLabel(activeDS?.orientation),
            activeLocation: locationLabel(activeDS?.location),
            sampleRate: session.sampleRate,
            channels: session.inputNumberOfChannels,
            availableSources: updatedSources,
            statusMessage: statusMessage
        )
    }

    private func processInputBuffer(_ inputBuffer: AVAudioPCMBuffer, targetFormat: AVAudioFormat) {
        guard let converter = self.converter else { return }

        let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

        var error: NSError?
        var inputConsumed = false
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if inputConsumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            inputConsumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error, error == nil, outBuffer.frameLength > 0,
              let floatChannel = outBuffer.floatChannelData?[0] else { return }

        let frameCount = Int(outBuffer.frameLength)

        stateLock.lock()
        let gain = gainLinear
        let muted = mutedValue
        stateLock.unlock()

        var sumSquares: Float = 0.0
        var peak: Float = 0.0
        var int16Samples = [Int16](repeating: 0, count: frameCount)

        if muted {
            // Emit clean silence so PC Virtual Mic never starves
            sumSquares = 0.0
            peak = 0.0
        } else {
            for i in 0..<frameCount {
                var s = floatChannel[i] * gain
                // Gentle soft limiter above 0.90 to prevent harsh digital clipping during loud gaming moments
                if abs(s) > 0.90 {
                    s = tanhf(s)
                }
                let clamped = max(-1.0, min(1.0, s))
                sumSquares += clamped * clamped
                let absVal = abs(clamped)
                if absVal > peak { peak = absVal }
                int16Samples[i] = Int16(clamped * 32767.0)
            }
        }

        let now = CACurrentMediaTime()
        if now - lastMeterNotifyTime >= 0.05 { // 20 Hz UI meter updates
            lastMeterNotifyTime = now
            let rms = sqrtf(sumSquares / Float(max(1, frameCount)))
            let rmsDB = rms > 0.00001 ? 20.0 * log10f(rms) : -90.0
            let peakDB = peak > 0.00001 ? 20.0 * log10f(peak) : -90.0
            onMeterUpdate?(max(-90.0, rmsDB), max(-90.0, peakDB))
        }

        int16Samples.withUnsafeBytes { rawBuf in
            pcmAccumulator.append(contentsOf: rawBuf)
        }

        let tsMs = UInt32((now - startTime) * 1000.0)
        while pcmAccumulator.count >= chunkBytes {
            let chunk = Data(pcmAccumulator.prefix(chunkBytes))
            pcmAccumulator.removeFirst(chunkBytes)
            onAudioPCM?(chunk, tsMs)
        }
    }

    private func registerNotifications() {
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.audioQueue.asyncAfter(deadline: .now() + 0.15) {
                if self.isRunning {
                    let sources = self.applyPreferredBottomMicLocked()
                    let snap = self.readCurrentDiagnosticsLocked(
                        availableSources: sources,
                        statusMessage: "Đã tự động giữ lại mic dưới sau thay đổi tuyến âm thanh"
                    )
                    DispatchQueue.main.async {
                        self.onDiagnosticsChanged?(snap)
                    }
                }
            }
        }

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let info = notification.userInfo,
                  let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }

            if type == .ended {
                self.audioQueue.asyncAfter(deadline: .now() + 0.25) {
                    self.restartLocked()
                }
            }
        }
    }

    private func isBottomMic(_ ds: AVAudioSessionDataSourceDescription) -> Bool {
        if ds.orientation == .bottom { return true }
        if ds.location == .lower { return true }
        let name = ds.dataSourceName.lowercased()
        return name.contains("bottom") || name.contains("lower") || name.contains("dưới")
    }

    private func locationLabel(_ location: AVAudioSession.Location?) -> String {
        guard let location else { return "Không rõ" }
        switch location {
        case .lower: return "Phía dưới (Chân sạc)"
        case .upper: return "Phía trên"
        default: return location.rawValue
        }
    }

    private func orientationLabel(_ orientation: AVAudioSession.Orientation?) -> String {
        guard let orientation else { return "Không rõ" }
        switch orientation {
        case .bottom: return "Bottom (Dưới)"
        case .top: return "Top (Trên)"
        case .front: return "Front (Trước)"
        case .back: return "Back (Sau)"
        case .left: return "Left (Trái)"
        case .right: return "Right (Phải)"
        default: return orientation.rawValue
        }
    }
}
