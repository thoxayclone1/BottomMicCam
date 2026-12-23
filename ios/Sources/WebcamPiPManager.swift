import AVFoundation
import AVKit
import CoreMedia
import UIKit

/// Hardware-accelerated display view backed by AVSampleBufferDisplayLayer.
/// Unlike a second AVCaptureVideoPreviewLayer, this NEVER touches AVCaptureSession
/// and therefore CANNOT deadlock the Main Thread or black out the main camera preview.
private final class PiPSampleBufferView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspectFill
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Manages Video-Call Picture-in-Picture (PiP) safely using AVSampleBufferDisplayLayer.
@MainActor
final class WebcamPiPManager: NSObject {
    private var pipController: AVPictureInPictureController?
    private var videoCallVC: AVPictureInPictureVideoCallViewController?
    private var sampleBufferView: PiPSampleBufferView?
    private weak var attachedSourceView: UIView?

    private let activeLock = NSLock()
    private var _isActive = false
    private weak var _displayLayerRef: AVSampleBufferDisplayLayer?

    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    nonisolated var isPiPActiveThreadSafe: Bool {
        activeLock.lock()
        defer { activeLock.unlock() }
        return _isActive
    }

    var onPiPStateChanged: ((Bool, String?) -> Void)?

    func configure(sourceView: UIView, isPortrait: Bool, autoStart: Bool) {
        guard isSupported else { return }

        if attachedSourceView === sourceView, let existing = pipController {
            existing.canStartPictureInPictureAutomaticallyFromInline = autoStart
            updateAspect(isPortrait: isPortrait)
            return
        }

        attachedSourceView = sourceView

        let callVC = AVPictureInPictureVideoCallViewController()
        callVC.preferredContentSize = isPortrait ? CGSize(width: 180, height: 320) : CGSize(width: 320, height: 180)

        let sbView = PiPSampleBufferView()
        sbView.translatesAutoresizingMaskIntoConstraints = false
        callVC.view.addSubview(sbView)
        NSLayoutConstraint.activate([
            sbView.leadingAnchor.constraint(equalTo: callVC.view.leadingAnchor),
            sbView.trailingAnchor.constraint(equalTo: callVC.view.trailingAnchor),
            sbView.topAnchor.constraint(equalTo: callVC.view.topAnchor),
            sbView.bottomAnchor.constraint(equalTo: callVC.view.bottomAnchor)
        ])

        let contentSource = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: sourceView,
            contentViewController: callVC
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = autoStart

        self.videoCallVC = callVC
        self.sampleBufferView = sbView
        self.pipController = controller

        activeLock.lock()
        self._displayLayerRef = sbView.displayLayer
        activeLock.unlock()
    }

    func setAutoStart(_ enabled: Bool) {
        pipController?.canStartPictureInPictureAutomaticallyFromInline = enabled
        if !enabled && (pipController?.isPictureInPictureActive == true) {
            pipController?.stopPictureInPicture()
        }
    }

    func updateAspect(isPortrait: Bool) {
        videoCallVC?.preferredContentSize = isPortrait ? CGSize(width: 180, height: 320) : CGSize(width: 320, height: 180)
    }

    func startPiP() -> Bool {
        guard let controller = pipController, controller.isPictureInPicturePossible else {
            return false
        }
        controller.startPictureInPicture()
        return true
    }

    func stopPiP() {
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
    }

    /// Called from videoOutputQueue only when PiP window is visible; renders frames with zero main-thread lock.
    nonisolated func enqueueSampleBufferIfNeeded(_ sampleBuffer: CMSampleBuffer) {
        activeLock.lock()
        let active = _isActive
        let layer = _displayLayerRef
        activeLock.unlock()

        guard active, let displayLayer = layer else { return }

        // Display immediately in PiP window
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        if displayLayer.isReadyForMoreMediaData {
            displayLayer.enqueue(sampleBuffer)
        }
    }

    private func setActiveFlag(_ active: Bool) {
        activeLock.lock()
        _isActive = active
        activeLock.unlock()
    }
}

extension WebcamPiPManager: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.setActiveFlag(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.setActiveFlag(true)
            self.onPiPStateChanged?(true, "Đang chạy Webcam PiP (có thể mở app khác)")
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.setActiveFlag(false)
            self.sampleBufferView?.displayLayer.flushAndRemoveImage()
            self.onPiPStateChanged?(false, nil)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor in
            self.setActiveFlag(false)
            self.onPiPStateChanged?(false, "Không bật được PiP: \(error.localizedDescription)")
        }
    }
}
