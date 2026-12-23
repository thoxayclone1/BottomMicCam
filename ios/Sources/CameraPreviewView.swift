import AVFoundation
import SwiftUI
import UIKit

final class PreviewContainerView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }

    var onTapFocus: ((CGPoint, CGPoint) -> Void)? // (normalizedDevicePoint, viewLocalPoint)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        let viewPt = recognizer.location(in: self)
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: viewPt)
        onTapFocus?(devicePoint, viewPt)
    }
}

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let hidePreviewLayer: Bool
    let onViewReady: (UIView) -> Void
    let onTapFocus: (CGPoint, CGPoint) -> Void

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.isHidden = hidePreviewLayer
        view.onTapFocus = onTapFocus
        DispatchQueue.main.async {
            onViewReady(view)
        }
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        // CRITICAL: Never re-assign session repeatedly on every SwiftUI VU-meter tick (causes AVCaptureSession lock stalls)
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        if uiView.previewLayer.isHidden != hidePreviewLayer {
            uiView.previewLayer.isHidden = hidePreviewLayer
        }
        uiView.onTapFocus = onTapFocus
        if let connection = uiView.previewLayer.connection {
            let interfaceOrientation = uiView.window?.windowScene?.interfaceOrientation ?? .portrait
            if #available(iOS 17.0, *) {
                let angle: CGFloat
                switch interfaceOrientation {
                case .landscapeLeft: angle = 180
                case .landscapeRight: angle = 0
                case .portraitUpsideDown: angle = 270
                default: angle = 90
                }
                if connection.isVideoRotationAngleSupported(angle), connection.videoRotationAngle != angle {
                    connection.videoRotationAngle = angle
                }
            } else if connection.isVideoOrientationSupported {
                let targetOri: AVCaptureVideoOrientation
                switch interfaceOrientation {
                case .landscapeLeft: targetOri = .landscapeLeft
                case .landscapeRight: targetOri = .landscapeRight
                case .portraitUpsideDown: targetOri = .portraitUpsideDown
                default: targetOri = .portrait
                }
                if connection.videoOrientation != targetOri {
                    connection.videoOrientation = targetOri
                }
            }
        }
    }
}
