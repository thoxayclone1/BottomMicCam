import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Video-only AVCaptureSession engine.
/// Deliberately NEVER attaches any audio input and disables application audio session management
/// so iOS never overrides BottomMicAudioEngine's bottom microphone routing when switching cameras.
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

    var onVideoFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onLensAvailability: ((Bool) -> Void)? // hasTelephoto

    override init() {
        super.init()
        // CRITICAL: Prevent AVCaptureSession from touching AVAudioSession at all
        session.automaticallyConfiguresApplicationAudioSession = false
        session.usesApplicationAudioSession = false
    }

    func start(
        lens: CameraLens,
        resolution: VideoResolution,
        fps: Int,
        orientation: StreamOrientation,
        mirrored: Bool
    ) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.lens = lens
            self.resolution = resolution
            self.fps = fps
            self.orientation = orientation
            self.mirrored = mirrored

            let hasTele = AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back) != nil
            DispatchQueue.main.async {
                self.onLensAvailability?(hasTele)
            }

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

    func setLens(_ newLens: CameraLens) {
        sessionQueue.async { [weak self] in
            guard let self, self.lens != newLens else { return }
            self.lens = newLens
            self.zoomFactor = 1.0
            self.exposureBias = 0.0
            self.afAeLocked = false
            self.torchLevel = 0.0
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
                    if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
                }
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

    func setZoom(_ factor: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            let maxZoom = min(Float(device.activeFormat.videoMaxZoomFactor), 5.0)
            let clamped = max(1.0, min(maxZoom, factor))
            self.zoomFactor = clamped
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = CGFloat(clamped)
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

        configureFormatAndFrameRateLocked(device: device)
        applyConnectionSettingsLocked()
        session.commitConfiguration()
    }

    private func configureFormatAndFrameRateLocked(device: AVCaptureDevice) {
        let targetW = resolution.landscapeWidth
        let targetH = resolution.landscapeHeight
        let targetFPS = Double(fps)

        // Pick best matching native format supporting requested resolution and FPS
        let matchingFormats = device.formats.filter { fmt in
            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            let supportsFPS = fmt.videoSupportedFrameRateRanges.contains { range in
                range.minFrameRate <= targetFPS && range.maxFrameRate >= targetFPS
            }
            return dims.width == targetW && dims.height == targetH && supportsFPS
        }

        // Prefer 420f (Full Range YUV) for crisp colors and fast VideoToolbox encoding
        let chosenFormat = matchingFormats.first { fmt in
            CMFormatDescriptionGetMediaSubType(fmt.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        } ?? matchingFormats.first ?? device.formats.first { fmt in
            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            return dims.width == targetW && dims.height == targetH
        }

        do {
            try device.lockForConfiguration()
            if let fmt = chosenFormat {
                device.activeFormat = fmt
                let maxSupported = fmt.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30.0
                let effectiveFPS = min(targetFPS, maxSupported)
                let frameDuration = CMTime(value: 1, timescale: CMTimeScale(effectiveFPS))
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration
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
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = afAeLocked ? .locked : .continuousAutoWhiteBalance
            }
            device.unlockForConfiguration()
        } catch {}
    }

    private func applyConnectionSettingsLocked() {
        guard let connection = videoOutput.connection(with: .video) else { return }

        if #available(iOS 17.0, *) {
            let angle = orientation.rotationAngle
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        } else {
            if connection.isVideoOrientationSupported {
                switch orientation {
                case .landscapePortRight: connection.videoOrientation = .landscapeLeft
                case .landscapePortLeft: connection.videoOrientation = .landscapeRight
                case .portrait: connection.videoOrientation = .portrait
                }
            }
        }

        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }

        if connection.isVideoStabilizationSupported {
            // Keep stabilization off for zero extra frame latency
            connection.preferredVideoStabilizationMode = .off
        }
    }
}

extension CameraCaptureEngine: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onVideoFrame?(pixelBuffer, pts)
    }
}
