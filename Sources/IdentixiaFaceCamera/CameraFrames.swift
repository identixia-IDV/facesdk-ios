import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import IdentixiaFaceEngine
import UIKit

/// Turning a capture buffer into something the engine or the UI can use.
///
/// Two paths, because they cost very different amounts:
///
/// - ``IdentixiaFaceEngine/FaceImage/init(sampleBuffer:)`` hands the buffer straight to the
///   engine. Nothing is drawn into a `UIImage`, so this is the one a live analyser uses on
///   every frame.
/// - ``image(from:maxSide:mirrored:)`` produces a `UIImage`, for the one frame a user
///   actually captures.
///
/// Building a `UIImage` per frame is the single most common reason a face preview is slow.
public enum CameraFrames {

    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    /// An upright `UIImage` for this buffer, long side at most `maxSide`.
    ///
    /// Set `mirrored` for a front-camera capture, so the saved picture matches what the user
    /// was looking at. Note that this makes the still a mirror of the analysis frame, so face
    /// coordinates from that frame do **not** apply to it — re-detect on the still.
    public static func image(
        from sampleBuffer: CMSampleBuffer,
        maxSide: CGFloat = 1280,
        mirrored: Bool = false
    ) -> UIImage? {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return nil }

        var ci = CIImage(cvPixelBuffer: pixels)
        if mirrored {
            ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1)
                .translatedBy(x: -ci.extent.width, y: 0))
        }
        guard let cg = context.createCGImage(ci, from: ci.extent) else { return nil }

        // Capture is configured portrait, so pixels are already upright.
        let upright = UIImage(cgImage: cg, scale: 1, orientation: .up)
        return scaled(upright, maxSide: maxSide)
    }

    /// The upright size of this buffer — the coordinate space every `FaceObservation.bounds`
    /// from it is expressed in. Matches ``FaceCameraController``'s portrait capture.
    public static func uprightSize(of sampleBuffer: CMSampleBuffer) -> CGSize {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return .zero }
        return CGSize(
            width: CVPixelBufferGetWidth(pixels),
            height: CVPixelBufferGetHeight(pixels)
        )
    }

    public static func scaled(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let longSide = max(image.size.width, image.size.height)
        guard longSide > maxSide, longSide > 0 else { return image }
        let factor = maxSide / longSide
        let size = CGSize(width: image.size.width * factor, height: image.size.height * factor)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// The face box plus `padding` of its shorter side, clamped to the image.
    public static func cropFace(_ image: UIImage, bounds: CGRect, padding: CGFloat = 0.18) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let pad = max(4, min(bounds.width, bounds.height) * padding)
        let rect = bounds.insetBy(dx: -pad, dy: -pad)
            .intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard rect.width > 1, rect.height > 1, let piece = cg.cropping(to: rect) else { return nil }
        return UIImage(cgImage: piece, scale: image.scale, orientation: image.imageOrientation)
    }
}

/// A live preview layer you can drop into SwiftUI or UIKit.
public final class CameraPreviewView: UIView {

    public override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    public var previewLayer: AVCaptureVideoPreviewLayer {
        // swiftlint:disable:next force_cast
        layer as! AVCaptureVideoPreviewLayer
    }

    /// Front camera previews are mirrored so the overlay's `mirrored` flip matches what the
    /// user sees. Back camera stays unmirrored so detect boxes land on the face.
    public var mirrored: Bool = true {
        didSet { applyConnection() }
    }

    public init(session: AVCaptureSession, mirrored: Bool = true) {
        self.mirrored = mirrored
        super.init(frame: .zero)
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspectFill
        applyConnection()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        applyConnection()
    }

    private func applyConnection() {
        guard let connection = previewLayer.connection else { return }
        if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }
}
