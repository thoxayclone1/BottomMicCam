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

/// Thread-safe non-isolated frame sink for feeding CMSampleBuffers into PiP's AVSampleBufferDisplayLayer.
private final class PiPFrameSink {
    private let lock = NSLock()
    private var active: Bool = false
    private weak var displayLayer: AVSampleBufferDisplayLayer?

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    func setDisplayLayer(_ layer: AVSampleBufferDisplayLayer?) {
        lock.lock()
        displayLayer = layer
        lock.unlock()
    }

    func setActive(_ isActive: Bool) {
        lock.lock()
        active = isActive
        lock.unlock()
    }

    func enqueueIfNeeded(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let running = active
        let layer = displayLayer
        lock.unlock()

        guard running, let layer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        if layer.status == .failed {
            layer.flush()
        }
        if layer.isReadyForMoreMediaData {
            layer.enqueue(sampleBuffer)
        }
    }
}

/// Manages Video-Call Picture-in-Picture (PiP) safely using AVSampleBufferDisplayLayer.
@MainActor
final class WebcamPiPManager: NSObject {
    private var pipController: AVPictureInPictureController?
    private var videoCallVC: AVPictureInPictureVideoCallViewController?
    private var sampleBufferView: PiPSampleBufferView?
    private weak var attachedSourceView: UIView?
    private let frameSink = PiPFrameSink()

    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    nonisolated var isPiPActiveThreadSafe: Bool {
        frameSink.isActive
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
        self.frameSink.setDisplayLayer(sbView.displayLayer)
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
        frameSink.enqueueIfNeeded(sampleBuffer)
    }
}

extension WebcamPiPManager: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        frameSink.setActive(true)
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        frameSink.setActive(true)
        Task { @MainActor in
            self.onPiPStateChanged?(true, "Đang chạy Webcam PiP (có thể mở app khác)")
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        frameSink.setActive(false)
        Task { @MainActor in
            self.sampleBufferView?.displayLayer.flushAndRemoveImage()
            self.onPiPStateChanged?(false, nil)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        frameSink.setActive(false)
        Task { @MainActor in
            self.onPiPStateChanged?(false, "Không bật được PiP: \(error.localizedDescription)")
        }
    }
}
