import AVFoundation
import AVKit
import UIKit

private final class PiPPreviewHostView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        previewLayer.videoGravity = .resizeAspectFill
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Manages Video-Call Picture-in-Picture (PiP) so Webcam mode keeps capturing camera + mic
/// when switching to another app on iPhone XS Max (requires multitasking-camera-access entitlement).
@MainActor
final class WebcamPiPManager: NSObject {
    private var pipController: AVPictureInPictureController?
    private var videoCallVC: AVPictureInPictureVideoCallViewController?
    private var pipPreviewView: PiPPreviewHostView?
    private weak var attachedSourceView: UIView?

    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    var isPiPActive: Bool {
        pipController?.isPictureInPictureActive ?? false
    }

    var onPiPStateChanged: ((Bool, String?) -> Void)? // (active, optionalStatusMessage)

    func configure(
        sourceView: UIView,
        captureSession: AVCaptureSession,
        isPortrait: Bool,
        autoStart: Bool
    ) {
        guard isSupported else { return }

        if attachedSourceView === sourceView, let existing = pipController {
            existing.canStartPictureInPictureAutomaticallyFromInline = autoStart
            updateAspect(isPortrait: isPortrait)
            pipPreviewView?.previewLayer.session = captureSession
            return
        }

        attachedSourceView = sourceView

        let callVC = AVPictureInPictureVideoCallViewController()
        callVC.preferredContentSize = isPortrait ? CGSize(width: 180, height: 320) : CGSize(width: 320, height: 180)

        let preview = PiPPreviewHostView()
        preview.previewLayer.session = captureSession
        preview.translatesAutoresizingMaskIntoConstraints = false
        callVC.view.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: callVC.view.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: callVC.view.trailingAnchor),
            preview.topAnchor.constraint(equalTo: callVC.view.topAnchor),
            preview.bottomAnchor.constraint(equalTo: callVC.view.bottomAnchor)
        ])

        let contentSource = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: sourceView,
            contentViewController: callVC
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = autoStart

        self.videoCallVC = callVC
        self.pipPreviewView = preview
        self.pipController = controller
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
}

extension WebcamPiPManager: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.onPiPStateChanged?(true, "Đang chạy Webcam PiP (có thể mở app khác)")
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.onPiPStateChanged?(false, nil)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor in
            self.onPiPStateChanged?(false, "Không bật được PiP: \(error.localizedDescription)")
        }
    }
}
