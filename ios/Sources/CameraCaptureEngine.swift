import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

struct CameraHardwareStatus {
    let activeWidth: Int32
    let activeHeight: Int32
    let activeFPS: Int
    let activeStabilization: String
    let activeVideoHDR: Bool
    let hasTelephoto: Bool
    let multitaskingCameraSupported: Bool
    let multitaskingCameraEnabled: Bool
}

/// Video-only AVCaptureSession engine supporting BOTH ultra-low-latency PC Webcam streaming
/// AND maximum-quality iPhone XS Max 4K60 / 4K30 / 4K24 Vlog recording with Cinematic Stabilization,
/// Extended Dynamic Range HDR (<= 30fps), White Balance presets, and Smooth Ramp Zoom.
///
/// Deliberately NEVER attaches any audio input and disables application audio session management
/// so iOS never overrides BottomMicAudioEngine's Bottom/Back microphone routing when switching cameras.
final class CameraCaptureEngine: NSObject {
    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "com.bottommiccam.camera.session", qos: .userInitiated)
    private let videoOutputQueue = DispatchQueue(label: "com.bottommiccam.camera.frames", qos: .userInteractive)
    private let videoOutput = AVCaptureVideoDataOutput()

    private var currentDevice: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?

    private var lens: CameraLens = .backWide
    private var resolution: VideoResolution = .p1080
    private var fps: Int = 30
    private var orientation: StreamOrientation = .landscapePortRight
    private var mirrored: Bool = false
    private var afAeLocked: Bool = false
    private var exposureBias: Float = 0.0
    private var zoomFactor: Float = 1.0
    private var torchLevel: Float = 0.0
    private var stabilization: StabilizationOption = .off
    private var videoHDRRequested: Bool = false
    private var whiteBalancePreset: WhiteBalancePreset = .auto
    private var multitaskingRequested: Bool = false

    var onVideoFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onVideoSampleBuffer: ((CMSampleBuffer) -> Void)?
    var onHardwareStatusChanged: ((CameraHardwareStatus) -> Void)?

    private var interruptionEndedObserver: NSObjectProtocol?

    override init() {
        super.init()
        // CRITICAL: Prevent AVCaptureSession from touching AVAudioSession at all
        session.automaticallyConfiguresApplicationAudioSession = false
        session.usesApplicationAudioSession = false

        interruptionEndedObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionInterruptionEnded,
            object: session,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.async {
                if !self.session.isRunning {
                    self.session.startRunning()
                }
                self.publishHardwareStatusLocked()
            }
        }
    }

    deinit {
        if let interruptionEndedObserver {
            NotificationCenter.default.removeObserver(interruptionEndedObserver)
        }
    }

    func setMultitaskingCameraEnabled(_ enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.multitaskingRequested = enabled
            if #available(iOS 16.0, *) {
                self.session.beginConfiguration()
                if self.session.isMultitaskingCameraAccessSupported {
                    self.session.isMultitaskingCameraAccessEnabled = enabled
                }
                self.session.commitConfiguration()
            }
            self.publishHardwareStatusLocked()
        }
    }

    func start(
        lens: CameraLens,
        resolution: VideoResolution,
        fps: Int,
        orientation: StreamOrientation,
        mirrored: Bool,
        stabilization: StabilizationOption,
        videoHDR: Bool
    ) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.lens = lens
            self.resolution = resolution
            self.fps = fps
            self.orientation = orientation
            self.mirrored = mirrored
            self.stabilization = stabilization
            self.videoHDRRequested = videoHDR

            self.configureSessionLocked()
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func reconfigurePipeline(
        lens: CameraLens,
        resolution: VideoResolution,
        fps: Int,
        orientation: StreamOrientation,
        mirrored: Bool,
        stabilization: StabilizationOption,
        videoHDR: Bool
    ) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let lensChanged = (self.lens != lens)
            self.lens = lens
            self.resolution = resolution
            self.fps = fps
            self.orientation = orientation
            self.mirrored = mirrored
            self.stabilization = stabilization
            self.videoHDRRequested = videoHDR
            if lensChanged {
                self.zoomFactor = 1.0
                self.exposureBias = 0.0
                self.afAeLocked = false
                self.torchLevel = 0.0
                self.whiteBalancePreset = .auto
            }
            self.configureSessionLocked()
        }
    }

    func setLens(_ newLens: CameraLens) {
        sessionQueue.async { [weak self] in
            guard let self, self.lens != newLens else { return }
            self.lens = newLens
            self.zoomFactor = 1.0
            self.exposureBias = 0.0
            self.afAeLocked = false
            self.torchLevel = 0.0
            self.whiteBalancePreset = .auto
            self.configureSessionLocked()
        }
    }

    func setResolution(_ newRes: VideoResolution, fps newFPS: Int) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.resolution = newRes
            self.fps = newFPS
            self.configureSessionLocked()
        }
    }

    func setStabilization(_ mode: StabilizationOption) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.stabilization = mode
            self.applyConnectionSettingsLocked()
            self.publishHardwareStatusLocked()
        }
    }

    func setVideoHDR(_ enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.videoHDRRequested = enabled
            self.configureSessionLocked()
        }
    }

    func setOrientation(_ newOrientation: StreamOrientation) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.orientation = newOrientation
            self.applyConnectionSettingsLocked()
        }
    }

    func setMirrored(_ newMirrored: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.mirrored = newMirrored
            self.applyConnectionSettingsLocked()
        }
    }

    func setAFAELock(_ locked: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            self.afAeLocked = locked
            do {
                try device.lockForConfiguration()
                if locked {
                    if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
                    if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                    if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
                } else {
                    if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                    if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                    self.applyWhiteBalanceLocked(device: device)
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func setWhiteBalance(_ preset: WhiteBalancePreset) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            self.whiteBalancePreset = preset
            do {
                try device.lockForConfiguration()
                self.applyWhiteBalanceLocked(device: device)
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func focusAndExpose(at normalizedPoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = normalizedPoint
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.autoExpose) {
                    device.exposurePointOfInterest = normalizedPoint
                    device.exposureMode = .autoExpose
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func setExposureBias(_ bias: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            let clamped = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, bias))
            self.exposureBias = clamped
            do {
                try device.lockForConfiguration()
                device.setExposureTargetBias(clamped, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func setZoom(_ factor: Float, smooth: Bool = false) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            let maxZoom = min(Float(device.activeFormat.videoMaxZoomFactor), 6.0)
            let clamped = max(1.0, min(maxZoom, factor))
            self.zoomFactor = clamped
            do {
                try device.lockForConfiguration()
                if smooth {
                    device.ramp(toVideoZoomFactor: CGFloat(clamped), withRate: 3.0)
                } else {
                    if device.isRampingVideoZoom {
                        device.cancelVideoZoomRamp()
                    }
                    device.videoZoomFactor = CGFloat(clamped)
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func setTorchLevel(_ level: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice, device.hasTorch else { return }
            let clamped = max(0.0, min(1.0, level))
            self.torchLevel = clamped
            do {
                try device.lockForConfiguration()
                if clamped <= 0.01 {
                    device.torchMode = .off
                } else {
                    try device.setTorchModeOn(level: clamped)
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    private func selectCameraDevice(for lens: CameraLens) -> AVCaptureDevice? {
        switch lens {
        case .front:
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        case .backWide:
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .backTele:
            return AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        }
    }

    private func configureSessionLocked() {
        guard let device = selectCameraDevice(for: lens) else { return }

        session.beginConfiguration()
        session.sessionPreset = .inputPriority

        if currentDevice !== device || currentInput == nil {
            if let existingInput = currentInput {
                session.removeInput(existingInput)
                currentInput = nil
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                if session.canAddInput(input) {
                    session.addInput(input)
                    currentInput = input
                    currentDevice = device
                }
            } catch {
                session.commitConfiguration()
                return
            }
        }

        if !session.outputs.contains(videoOutput) {
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            ]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoOutputQueue)
            if session.canAddOutput(videoOutput) {
                session.addOutput(videoOutput)
            }
        }

        if #available(iOS 16.0, *) {
            if session.isMultitaskingCameraAccessSupported {
                session.isMultitaskingCameraAccessEnabled = multitaskingRequested
            }
        }

        configureFormatAndFrameRateLocked(device: device)
        applyConnectionSettingsLocked()
        session.commitConfiguration()
        publishHardwareStatusLocked()
    }

    private func configureFormatAndFrameRateLocked(device: AVCaptureDevice) {
        let targetW = resolution.landscapeWidth
        let targetH = resolution.landscapeHeight
        let targetFPS = Double(fps)
        let wantHDR = videoHDRRequested && (fps <= 30)

        let matchingFormats = device.formats.filter { fmt in
            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            let supportsFPS = fmt.videoSupportedFrameRateRanges.contains { range in
                range.minFrameRate <= targetFPS && range.maxFrameRate >= targetFPS
            }
            return dims.width == targetW && dims.height == targetH && supportsFPS
        }

        // Rank matching formats: prefer HDR (when <=30fps & requested) + 420f full range + cinematic stabilization support
        let ranked = matchingFormats.sorted { a, b in
            let aScore = formatScore(a, wantHDR: wantHDR)
            let bScore = formatScore(b, wantHDR: wantHDR)
            return aScore > bScore
        }

        // Graceful fallback (e.g., front camera on XS Max tops out at 1080p60 instead of 4K)
        let chosenFormat = ranked.first ?? device.formats
            .filter { fmt in
                let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                return dims.width <= targetW && dims.height <= targetH &&
                    fmt.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= targetFPS })
            }
            .sorted { a, b in
                let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
                let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
                if da.width != db.width { return da.width > db.width }
                return formatScore(a, wantHDR: wantHDR) > formatScore(b, wantHDR: wantHDR)
            }
            .first

        do {
            try device.lockForConfiguration()
            if let fmt = chosenFormat {
                device.activeFormat = fmt

                // Pick a valid frame duration strictly inside the active format's supported range
                if let bestRange = fmt.videoSupportedFrameRateRanges
                    .sorted(by: { $0.maxFrameRate > $1.maxFrameRate })
                    .first {
                    let frameDuration: CMTime
                    if targetFPS >= bestRange.maxFrameRate - 0.1 {
                        frameDuration = bestRange.minFrameDuration
                    } else if targetFPS <= bestRange.minFrameRate + 0.1 {
                        frameDuration = bestRange.maxFrameDuration
                    } else {
                        let desired = CMTime(value: 1, timescale: CMTimeScale(round(targetFPS)))
                        if desired < bestRange.minFrameDuration {
                            frameDuration = bestRange.minFrameDuration
                        } else if desired > bestRange.maxFrameDuration {
                            frameDuration = bestRange.maxFrameDuration
                        } else {
                            frameDuration = desired
                        }
                    }
                    device.activeVideoMinFrameDuration = frameDuration
                    device.activeVideoMaxFrameDuration = frameDuration
                }

                // CRITICAL: On iOS, setting isVideoHDREnabled (even to `false`) when
                // fmt.isVideoHDRSupported == false (such as 60fps formats on iPhone XS Max)
                // throws NSInvalidArgumentException and crashes the app!
                if fmt.isVideoHDRSupported {
                    device.automaticallyAdjustsVideoHDREnabled = false
                    device.isVideoHDREnabled = wantHDR
                } else {
                    device.automaticallyAdjustsVideoHDREnabled = true
                }
            }
            if device.isLowLightBoostSupported {
                device.automaticallyEnablesLowLightBoostWhenAvailable = true
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = afAeLocked ? .locked : .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = afAeLocked ? .locked : .continuousAutoExposure
            }
            applyWhiteBalanceLocked(device: device)
            device.unlockForConfiguration()
        } catch {}
    }

    private func formatScore(_ fmt: AVCaptureDevice.Format, wantHDR: Bool) -> Int {
        var score = 0
        if CMFormatDescriptionGetMediaSubType(fmt.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            score += 10
        }
        if wantHDR && fmt.isVideoHDRSupported {
            score += 20
        }
        if stabilization != .off {
            if fmt.isVideoStabilizationModeSupported(.cinematicExtended) {
                score += 8
            } else if fmt.isVideoStabilizationModeSupported(.cinematic) {
                score += 5
            } else if fmt.isVideoStabilizationModeSupported(.standard) {
                score += 2
            }
        }
        return score
    }

    private func applyWhiteBalanceLocked(device: AVCaptureDevice) {
        switch whiteBalancePreset {
        case .auto:
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        case .locked:
            if device.isWhiteBalanceModeSupported(.locked) {
                device.whiteBalanceMode = .locked
            }
        case .daylight, .cloudy, .tungsten:
            guard let kelvin = whiteBalancePreset.kelvin,
                  device.isWhiteBalanceModeSupported(.locked) else { return }
            let tempTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: kelvin, tint: 0)
            let rawGains = device.deviceWhiteBalanceGains(for: tempTint)
            let maxG = max(1.0, device.maxWhiteBalanceGain)
            let clamped = AVCaptureDevice.WhiteBalanceGains(
                redGain: min(max(rawGains.redGain, 1.0), maxG),
                greenGain: min(max(rawGains.greenGain, 1.0), maxG),
                blueGain: min(max(rawGains.blueGain, 1.0), maxG)
            )
            device.setWhiteBalanceModeLocked(with: clamped, completionHandler: nil)
        }
    }

    private func applyConnectionSettingsLocked() {
        guard let connection = videoOutput.connection(with: .video) else { return }

        if #available(iOS 17.0, *) {
            let angle = orientation.rotationAngle
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        } else if connection.isVideoOrientationSupported {
            switch orientation {
            case .landscapePortRight: connection.videoOrientation = .landscapeLeft
            case .landscapePortLeft: connection.videoOrientation = .landscapeRight
            case .portrait: connection.videoOrientation = .portrait
            }
        }

        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }

        if connection.isVideoStabilizationSupported, let device = currentDevice {
            let desiredMode = resolveBestSupportedStabilization(requested: stabilization, format: device.activeFormat)
            connection.preferredVideoStabilizationMode = desiredMode
        }
    }

    private func resolveBestSupportedStabilization(
        requested: StabilizationOption,
        format: AVCaptureDevice.Format
    ) -> AVCaptureVideoStabilizationMode {
        switch requested {
        case .off:
            return .off
        case .standard:
            return format.isVideoStabilizationModeSupported(.standard) ? .standard : .off
        case .cinematic:
            if format.isVideoStabilizationModeSupported(.cinematic) { return .cinematic }
            if format.isVideoStabilizationModeSupported(.standard) { return .standard }
            return .off
        case .cinematicExtended:
            if format.isVideoStabilizationModeSupported(.cinematicExtended) { return .cinematicExtended }
            if format.isVideoStabilizationModeSupported(.cinematic) { return .cinematic }
            if format.isVideoStabilizationModeSupported(.standard) { return .standard }
            return .off
        }
    }

    private func publishHardwareStatusLocked() {
        let hasTele = AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back) != nil
        guard let device = currentDevice else { return }
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let dur = device.activeVideoMinFrameDuration
        let actualFPS = (dur.seconds > 0) ? Int(round(1.0 / dur.seconds)) : fps
        let activeStabMode = videoOutput.connection(with: .video)?.activeVideoStabilizationMode ?? .off
        let stabLabel: String
        switch activeStabMode {
        case .cinematicExtended: stabLabel = "Siêu mượt"
        case .cinematic: stabLabel = "Điện ảnh"
        case .standard: stabLabel = "Chuẩn (OIS)"
        case .auto: stabLabel = "Tự động"
        default: stabLabel = "Tắt (OIS quang)"
        }

        var multiSupported = false
        var multiEnabled = false
        if #available(iOS 16.0, *) {
            multiSupported = session.isMultitaskingCameraAccessSupported
            multiEnabled = session.isMultitaskingCameraAccessEnabled
        }

        let status = CameraHardwareStatus(
            activeWidth: dims.width,
            activeHeight: dims.height,
            activeFPS: actualFPS,
            activeStabilization: stabLabel,
            activeVideoHDR: device.isVideoHDREnabled,
            hasTelephoto: hasTele,
            multitaskingCameraSupported: multiSupported,
            multitaskingCameraEnabled: multiEnabled
        )
        DispatchQueue.main.async { [weak self] in
            self?.onHardwareStatusChanged?(status)
        }
    }
}

extension CameraCaptureEngine: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        onVideoSampleBuffer?(sampleBuffer)
        if let onVideoFrame, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            onVideoFrame(pixelBuffer, pts)
        }
    }
}
