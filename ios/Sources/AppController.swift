import AVFoundation
import Combine
import Foundation
import UIKit

private final class StreamMetricsCounter {
    private let lock = NSLock()
    private var frameCount: Int = 0
    private var byteCount: Int = 0
    private var videoStreamingEnabled: Bool = true
    private var audioStreamingEnabled: Bool = true

    func setStreaming(video: Bool, audio: Bool) {
        lock.lock()
        videoStreamingEnabled = video
        audioStreamingEnabled = audio
        lock.unlock()
    }

    func isVideoStreamingEnabled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return videoStreamingEnabled
    }

    func isAudioStreamingEnabled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return audioStreamingEnabled
    }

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
    // App Mode: Webcam PC vs Pro 4K Vlog
    @Published var appMode: AppMode = .webcam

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
    @Published var whiteBalance: WhiteBalancePreset = .auto

    // Vlog-specific Pro camera & recording settings
    @Published var vlogResolution: VideoResolution = .p2160
    @Published var vlogFPS: Int = 30
    @Published var vlogCodec: VlogCodec = .hevc
    @Published var vlogQuality: VlogQualityTier = .high
    @Published var vlogStabilization: StabilizationOption = .cinematic
    @Published var vlogVideoHDR: Bool = true
    @Published var vlogCountdownSeconds: Int = 0 // 0, 3, or 5
    @Published var showGrid: Bool = true
    @Published var showHorizonLevel: Bool = true

    // Live Vlog Recording state
    @Published var isRecordingVlog: Bool = false
    @Published var countdownRemaining: Int = 0
    @Published var recordingDurationSec: Double = 0.0
    @Published var recordingSizeMB: Double = 0.0
    @Published var freeStorageGB: Double = 0.0
    @Published var lastRecordedURL: URL? = nil
    @Published var toastMessage: String? = nil
    @Published var toastIsError: Bool = false

    // Actual hardware readback
    @Published var activeHardwareResText: String = "1080p 30fps"
    @Published var activeStabilizationText: String = "Tắt"
    @Published var activeHDRText: String = "SDR"

    // Audio settings & diagnostics
    @Published var audioPreset: AudioSessionPreset = .measurement
    @Published var windFilter: WindFilterMode = .off
    @Published var micGainDB: Float = 6.0
    @Published var micMuted: Bool = false
    @Published var micLevelDB: Float = -90.0
    @Published var micPeakDB: Float = -90.0
    @Published var isMicClipping: Bool = false
    @Published var availableMics: [MicSourceInfo] = []
    @Published var activeMicName: String = "Đang khởi tạo..."
    @Published var activeMicOrientation: String = "-"
    @Published var activeMicLocation: String = "-"
    @Published var audioStatusNote: String = "Đang khóa Mic chân sạc..."

    // Connection & system health (Webcam PC mode)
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
    @Published var pipAutoEnabled: Bool = false
    @Published var isPiPActive: Bool = false
    @Published var multitaskingCameraReady: Bool = false
    @Published var permissionsGranted: Bool = false
    @Published var permissionError: String?

    let cameraEngine = CameraCaptureEngine()
    let horizonMonitor = HorizonLevelMonitor()
    private let pipManager = WebcamPiPManager()
    private weak var pipSourceView: UIView?
    private let audioEngine = BottomMicAudioEngine()
    private let encoder = H264HardwareEncoder()
    private let server = StreamServer()
    private let vlogRecorder = VlogRecorder()

    private var statsTimer: Timer?
    private var countdownTimer: Timer?
    private var toastHideTask: Task<Void, Never>?
    private var bgObserver: NSObjectProtocol?
    private var fgObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?
    private var savedBrightness: CGFloat? = nil
    private let metrics = StreamMetricsCounter()
    private var isStarted = false

    // Remember webcam settings when switching to Vlog and back
    private var savedWebcamResolution: VideoResolution = .p1080
    private var savedWebcamFPS: Int = 30

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        freeStorageGB = VlogRecorder.freeStorageGB()
        updateSystemMetrics()
        wireEngines()
        registerLifecycleObservers()
    }

    deinit {
        if let bgObserver { NotificationCenter.default.removeObserver(bgObserver) }
        if let fgObserver { NotificationCenter.default.removeObserver(fgObserver) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }

    private func registerLifecycleObservers() {
        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Never leave user's phone stuck at 0% brightness when switching to another app
                self?.restoreScreenBrightnessIfNeeded()
            }
        }

        bgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.restoreScreenBrightnessIfNeeded()
                // In Mic-Only mode, keep audio streaming alive cleanly in background/lock-screen
                if self.appMode == .micOnly {
                    self.cameraEngine.stop()
                    self.audioEngine.reassertPreferredMic()
                }
            }
        }

        fgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.audioEngine.reassertPreferredMic()
                if self.blackoutMode && self.appMode == .webcam {
                    self.dimScreenBrightnessForBlackout()
                }
                if self.appMode == .webcam && self.permissionsGranted {
                    if !self.isPiPActive {
                        self.cameraEngine.start(
                            lens: self.selectedLens,
                            resolution: self.resolution,
                            fps: self.targetFPS,
                            orientation: self.orientation,
                            mirrored: self.mirrored,
                            stabilization: .off,
                            videoHDR: false
                        )
                    }
                    self.encoder.requestKeyFrame()
                }
            }
        }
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
        freeStorageGB = VlogRecorder.freeStorageGB()
        encoder.updateParameters(fps: targetFPS, bitrateMbps: bitrateMbps)
        audioEngine.setGainDB(micGainDB)
        audioEngine.setMuted(micMuted)
        audioEngine.setWindFilter(windFilter)
        audioEngine.setAudioPreset(audioPreset)

        // Start audio first, then video-only capture session, then re-verify bottom mic lock
        audioEngine.start()
        cameraEngine.start(
            lens: selectedLens,
            resolution: resolution,
            fps: targetFPS,
            orientation: orientation,
            mirrored: mirrored,
            stabilization: .off,
            videoHDR: false
        )

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.audioEngine.reassertPreferredMic()
        }

        server.start(deviceName: UIDevice.current.name)

        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickHalfSecond()
            }
        }
    }

    private var halfSecondFlip = false

    private func wireEngines() {
        let encoderRef = self.encoder
        let serverRef = self.server
        let recorderRef = self.vlogRecorder
        let pipRef = self.pipManager
        let metricsRef = self.metrics

        cameraEngine.onHardwareStatusChanged = { [weak self] hw in
            Task { @MainActor in
                guard let self else { return }
                self.hasTelephoto = hw.hasTelephoto
                let resTag = hw.activeWidth >= 3800 ? "4K" : (hw.activeWidth >= 1900 ? "1080p" : "720p")
                self.activeHardwareResText = "\(resTag) \(hw.activeFPS)fps"
                self.activeStabilizationText = hw.activeStabilization
                self.activeHDRText = hw.activeVideoHDR ? "HDR" : "SDR"
                self.multitaskingCameraReady = hw.multitaskingCameraSupported
            }
        }

        pipManager.onPiPStateChanged = { [weak self] active, msg in
            Task { @MainActor in
                guard let self else { return }
                self.isPiPActive = active
                if let msg {
                    self.showToast(msg, isError: !active && msg.contains("Không"))
                }
            }
        }

        cameraEngine.onVideoSampleBuffer = { sampleBuffer in
            if recorderRef.isRecording {
                recorderRef.appendVideo(sampleBuffer)
            }
            if pipRef.isPiPActiveThreadSafe {
                pipRef.enqueueSampleBufferIfNeeded(sampleBuffer)
            }
        }

        cameraEngine.onVideoFrame = { pixelBuffer, pts in
            if metricsRef.isVideoStreamingEnabled() {
                encoderRef.encode(pixelBuffer: pixelBuffer, presentationTimeStamp: pts)
            }
        }

        encoder.onEncodedFrame = { annexB, isKeyframe, tsMs in
            metricsRef.addFrame()
            serverRef.sendVideo(annexB: annexB, isKeyframe: isKeyframe, timestampMs: tsMs)
        }

        audioEngine.onAudioPCM = { pcm, tsMs in
            if metricsRef.isAudioStreamingEnabled() {
                serverRef.sendAudio(pcmData: pcm, timestampMs: tsMs)
            }
        }

        audioEngine.onVlogAudioBuffer = { stereoPCM, frameCount, hostPTS in
            if recorderRef.isRecording {
                recorderRef.appendAudio(stereoInt16Data: stereoPCM, frameCount: frameCount, hostPTS: hostPTS)
            }
        }

        audioEngine.onMeterUpdate = { [weak self] rmsDB, peakDB in
            Task { @MainActor in
                guard let self else { return }
                self.micLevelDB = rmsDB
                self.micPeakDB = peakDB
                self.isMicClipping = (peakDB >= -1.0)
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

        vlogRecorder.onRecordingProgress = { [weak self] dur, mb in
            Task { @MainActor in
                guard let self else { return }
                self.recordingDurationSec = dur
                self.recordingSizeMB = mb
            }
        }

        vlogRecorder.onRecordingFinished = { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.isRecordingVlog = false
                self.audioEngine.setVlogRecordingActive(false)
                self.lastRecordedURL = result.localURL
                self.freeStorageGB = VlogRecorder.freeStorageGB()
                self.showToast(result.message, isError: !result.savedToPhotos)
            }
        }

        vlogRecorder.onRecordingError = { [weak self] err in
            Task { @MainActor in
                guard let self else { return }
                self.isRecordingVlog = false
                self.audioEngine.setVlogRecordingActive(false)
                self.showToast(err, isError: true)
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

    // MARK: - Mode Switching (Webcam PC <-> Chỉ Mic <-> Quay Vlog)

    func switchAppMode(_ newMode: AppMode) {
        guard newMode != appMode else { return }
        let previousMode = appMode
        if isRecordingVlog {
            stopVlogRecording()
        }
        cancelCountdown()

        if previousMode == .webcam {
            savedWebcamResolution = resolution
            savedWebcamFPS = targetFPS
        }

        switch newMode {
        case .micOnly:
            appMode = .micOnly
            setBlackout(false)
            pipManager.setAutoStart(false)
            cameraEngine.setMultitaskingCameraEnabled(false)
            horizonMonitor.stop()
            metrics.setStreaming(video: false, audio: true)
            // Completely stop camera sensor & H.264 encoder to save heat/battery & allow screen lock!
            cameraEngine.stop()
            encoder.invalidateSession()
            UIApplication.shared.isIdleTimerDisabled = false
            audioEngine.reassertPreferredMic()
            pushStatusToPC()

        case .vlog:
            appMode = .vlog
            setBlackout(false)
            pipManager.setAutoStart(false)
            cameraEngine.setMultitaskingCameraEnabled(false)
            UIApplication.shared.isIdleTimerDisabled = true
            metrics.setStreaming(video: false, audio: false)
            if showHorizonLevel { horizonMonitor.start() }

            if selectedLens == .front {
                selectedLens = .backWide
                mirrored = false
            }
            if windFilter == .off {
                setWindFilter(.low80)
            }
            resolution = vlogResolution
            targetFPS = vlogFPS
            freeStorageGB = VlogRecorder.freeStorageGB()
            cameraEngine.start(
                lens: selectedLens,
                resolution: vlogResolution,
                fps: vlogFPS,
                orientation: orientation,
                mirrored: mirrored,
                stabilization: vlogStabilization,
                videoHDR: vlogVideoHDR
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.audioEngine.reassertPreferredMic()
            }

        case .webcam:
            appMode = .webcam
            horizonMonitor.stop()
            UIApplication.shared.isIdleTimerDisabled = true
            metrics.setStreaming(video: true, audio: true)
            resolution = savedWebcamResolution
            targetFPS = savedWebcamFPS
            cameraEngine.start(
                lens: selectedLens,
                resolution: resolution,
                fps: targetFPS,
                orientation: orientation,
                mirrored: mirrored,
                stabilization: .off,
                videoHDR: false
            )
            pipManager.setAutoStart(pipAutoEnabled)
            cameraEngine.setMultitaskingCameraEnabled(pipAutoEnabled)
            encoder.updateParameters(fps: targetFPS, bitrateMbps: bitrateMbps)
            encoder.requestKeyFrame()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.audioEngine.reassertPreferredMic()
            }
            pushStatusToPC()
        }
    }

    // MARK: - Vlog Recording Actions

    func toggleVlogRecording() {
        if isRecordingVlog {
            stopVlogRecording()
            return
        }
        if countdownRemaining > 0 {
            cancelCountdown()
            return
        }
        if vlogCountdownSeconds > 0 {
            startCountdownThenRecord(seconds: vlogCountdownSeconds)
        } else {
            beginVlogRecordingNow()
        }
    }

    private func startCountdownThenRecord(seconds: Int) {
        countdownRemaining = seconds
        countdownTimer?.invalidate()
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else {
                    timer.invalidate()
                    return
                }
                self.countdownRemaining -= 1
                if self.countdownRemaining <= 0 {
                    timer.invalidate()
                    self.countdownTimer = nil
                    self.beginVlogRecordingNow()
                }
            }
        }
    }

    private func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownRemaining = 0
    }

    private func beginVlogRecordingNow() {
        recordingDurationSec = 0
        recordingSizeMB = 0
        isRecordingVlog = true
        audioEngine.setVlogRecordingActive(true)
        // Subtle haptic feedback on start
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        vlogRecorder.startRecording(
            resolution: vlogResolution,
            fps: vlogFPS,
            codec: vlogCodec,
            quality: vlogQuality
        )
    }

    func stopVlogRecording() {
        guard isRecordingVlog else { return }
        audioEngine.setVlogRecordingActive(false)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        vlogRecorder.stopRecording()
    }

    func setVlogResolutionAndFPS(resolution newRes: VideoResolution, fps newFPS: Int) {
        guard !isRecordingVlog else { return }
        vlogResolution = newRes
        vlogFPS = newFPS
        resolution = newRes
        targetFPS = newFPS
        cameraEngine.setResolution(newRes, fps: newFPS)
    }

    func setVlogStabilization(_ mode: StabilizationOption) {
        guard !isRecordingVlog else { return }
        vlogStabilization = mode
        if appMode == .vlog {
            cameraEngine.setStabilization(mode)
        }
    }

    func setVlogVideoHDR(_ enabled: Bool) {
        guard !isRecordingVlog else { return }
        vlogVideoHDR = enabled
        if appMode == .vlog {
            cameraEngine.setVideoHDR(enabled)
        }
    }

    func toggleHorizonLevel() {
        showHorizonLevel.toggle()
        if showHorizonLevel && appMode == .vlog {
            horizonMonitor.start()
        } else {
            horizonMonitor.stop()
        }
    }

    func setWhiteBalance(_ preset: WhiteBalancePreset) {
        whiteBalance = preset
        cameraEngine.setWhiteBalance(preset)
    }

    func setWindFilter(_ mode: WindFilterMode) {
        windFilter = mode
        audioEngine.setWindFilter(mode)
    }

    // MARK: - Shared Camera & Mic Actions

    func selectLens(_ lens: CameraLens) {
        guard !isRecordingVlog else { return }
        selectedLens = lens
        zoomFactor = 1.0
        exposureBias = 0.0
        afAeLocked = false
        torchLevel = 0.0
        whiteBalance = .auto
        if lens == .front {
            mirrored = true
            cameraEngine.setMirrored(true)
        } else {
            mirrored = false
            cameraEngine.setMirrored(false)
        }
        cameraEngine.setLens(lens)
        if appMode == .webcam {
            encoder.requestKeyFrame()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.audioEngine.reassertPreferredMic()
        }
        pushStatusToPC()
    }

    func setResolutionAndFPS(resolution newRes: VideoResolution, fps newFPS: Int) {
        if appMode == .vlog {
            setVlogResolutionAndFPS(resolution: newRes, fps: newFPS)
            return
        }
        resolution = newRes
        targetFPS = newFPS
        savedWebcamResolution = newRes
        savedWebcamFPS = newFPS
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
        guard !isRecordingVlog else { return }
        orientation = newOrientation
        cameraEngine.setOrientation(newOrientation)
        pipManager.updateAspect(isPortrait: newOrientation.isPortrait)
        if appMode == .webcam {
            encoder.requestKeyFrame()
        }
        pushStatusToPC()
    }

    func attachPiPSourceView(_ view: UIView) {
        pipSourceView = view
        if pipAutoEnabled && appMode == .webcam {
            pipManager.configure(
                sourceView: view,
                isPortrait: orientation.isPortrait,
                autoStart: true
            )
        }
    }

    func setPiPAutoEnabled(_ enabled: Bool) {
        pipAutoEnabled = enabled
        let activeForWebcam = enabled && appMode == .webcam
        cameraEngine.setMultitaskingCameraEnabled(activeForWebcam)
        if activeForWebcam, let view = pipSourceView {
            pipManager.configure(
                sourceView: view,
                isPortrait: orientation.isPortrait,
                autoStart: true
            )
        } else {
            pipManager.setAutoStart(false)
        }
    }

    func triggerPiPNow() {
        guard appMode == .webcam else { return }
        if !pipAutoEnabled {
            pipAutoEnabled = true
        }
        cameraEngine.setMultitaskingCameraEnabled(true)
        if let view = pipSourceView {
            pipManager.configure(
                sourceView: view,
                isPortrait: orientation.isPortrait,
                autoStart: true
            )
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            if !self.pipManager.startPiP() {
                self.showToast("Bật 'Hình trong hình' trong Cài đặt chung của iPhone rồi thử lại.", isError: true)
            }
        }
    }

    func toggleMirror() {
        guard !isRecordingVlog else { return }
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

    func setZoom(_ factor: Float, smooth: Bool = false) {
        zoomFactor = factor
        cameraEngine.setZoom(factor, smooth: smooth)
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

    func selectBackMic() {
        audioEngine.selectBackMic()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.pushStatusToPC()
        }
    }

    func toggleBlackout() {
        setBlackout(!blackoutMode)
    }

    func setBlackout(_ enabled: Bool) {
        blackoutMode = enabled
        if enabled {
            dimScreenBrightnessForBlackout()
        } else {
            restoreScreenBrightnessIfNeeded()
        }
        pushStatusToPC()
    }

    private func dimScreenBrightnessForBlackout() {
        if savedBrightness == nil {
            savedBrightness = UIScreen.main.brightness
        }
        UIScreen.main.brightness = 0.0
    }

    private func restoreScreenBrightnessIfNeeded() {
        if let prev = savedBrightness {
            UIScreen.main.brightness = prev
            savedBrightness = nil
        }
    }

    private func showToast(_ message: String, isError: Bool) {
        toastMessage = message
        toastIsError = isError
        toastHideTask?.cancel()
        toastHideTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled {
                self.toastMessage = nil
            }
        }
    }

    private func handleRemoteCommand(_ cmd: ControlCommand) {
        guard appMode == .webcam || appMode == .micOnly else { return }
        switch cmd.action {
        case "set_mic_only":
            if let enable = cmd.boolValue {
                switchAppMode(enable ? .micOnly : .webcam)
            }
        case "switch_camera":
            if appMode == .webcam, let raw = cmd.stringValue, let lens = CameraLens(rawValue: raw) {
                selectLens(lens)
            }
        case "set_resolution":
            if appMode == .webcam, let raw = cmd.stringValue, let res = VideoResolution(rawValue: raw) {
                setResolutionAndFPS(resolution: res, fps: cmd.intValue ?? targetFPS)
            }
        case "set_fps":
            if appMode == .webcam, let f = cmd.intValue {
                setResolutionAndFPS(resolution: resolution, fps: f == 60 ? 60 : 30)
            }
        case "set_bitrate":
            if appMode == .webcam, let b = cmd.floatValue {
                setBitrate(Double(b))
            }
        case "set_orientation":
            if appMode == .webcam, let raw = cmd.stringValue, let ori = StreamOrientation(rawValue: raw) {
                setOrientation(ori)
            }
        case "set_mirror":
            if appMode == .webcam, let m = cmd.boolValue {
                mirrored = m
                cameraEngine.setMirrored(m)
                pushStatusToPC()
            }
        case "set_af_ae_lock":
            if appMode == .webcam, let l = cmd.boolValue {
                afAeLocked = l
                cameraEngine.setAFAELock(l)
                pushStatusToPC()
            }
        case "set_exposure":
            if appMode == .webcam, let e = cmd.floatValue { setExposureBias(e) }
        case "set_zoom":
            if appMode == .webcam, let z = cmd.floatValue { setZoom(z) }
        case "set_torch":
            if appMode == .webcam, let t = cmd.floatValue { setTorch(t) }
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
            selectBackMic()
        case "set_blackout":
            if appMode == .webcam, let b = cmd.boolValue {
                setBlackout(b)
            }
        case "request_keyframe":
            if appMode == .webcam {
                encoder.requestKeyFrame()
            }
        default:
            break
        }
    }

    private func tickHalfSecond() {
        if isRecordingVlog {
            vlogRecorder.pollProgress()
        }
        halfSecondFlip.toggle()
        guard halfSecondFlip else { return }

        let (frames, bytes) = metrics.consume()
        actualFPS = Double(frames)
        actualBitrateMbps = (Double(bytes) * 8.0) / 1_000_000.0
        wifiIP = StreamServer.getWiFiIPAddress() ?? "Chỉ USB (Chưa kết nối Wi-Fi)"
        if appMode == .vlog {
            freeStorageGB = VlogRecorder.freeStorageGB()
        }
        updateSystemMetrics()
        pushStatusToPC()
    }

    private func updateSystemMetrics() {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermalLabel = "Mát"
        case .fair: thermalLabel = "Hơi ấm"
        case .serious: thermalLabel = "Nóng"
        case .critical: thermalLabel = "Quá nhiệt!"
        @unknown default: thermalLabel = "Không rõ"
        }

        let level = UIDevice.current.batteryLevel
        batteryPercent = level >= 0 ? Int(round(level * 100)) : 100
        let state = UIDevice.current.batteryState
        batteryCharging = (state == .charging || state == .full)
    }

    private func pushStatusToPC() {
        guard isConnected, (appMode == .webcam || appMode == .micOnly) else { return }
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
            micOnly: appMode == .micOnly,
            connectionKind: connectionKind
        )
        server.sendStatus(payload)
    }
}
