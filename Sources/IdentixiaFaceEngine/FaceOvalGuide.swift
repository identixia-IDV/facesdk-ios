import CoreGraphics
import Foundation

/// Framing result from ``FaceOvalGuide.judge``.
public enum OvalFrameHint: Sendable {
    case ok
    case tooFar
    case tooClose
    case outside
}

/// Guide oval geometry and framing rules.
///
/// The drawn oval is ``rect(width:height:)`` of the **preview** size (unchanged fractions).
/// Framing compares the face box to that oval box after the face is mapped into the same space.
///
/// Rules (face rect vs oval rect):
/// 1. Face size is between 40% and 110% of the oval rect size.
/// 2. Face rect lies inside the oval rect enlarged to 110%.
/// 3. Centres are closer than 15% of the oval’s shorter side.
public enum FaceOvalGuide {
    public static let widthFraction: CGFloat = 0.70
    public static let heightFraction: CGFloat = 0.64
    public static let heightToWidth: CGFloat = 1.34
    public static let centerYFraction: CGFloat = 0.44

    public static let minSizeRatio: CGFloat = 0.40
    public static let maxSizeRatio: CGFloat = 1.10
    public static let containScale: CGFloat = 1.10
    public static let maxCenterDistance: CGFloat = 0.15

    /// Bounding rect of the guide oval inside a `width` × `height` space (usually the preview).
    public static func rect(width: CGFloat, height: CGFloat) -> CGRect {
        let w = max(width, 1)
        let h = max(height, 1)
        let ovalW = w * widthFraction
        let ovalH = min(h * heightFraction, ovalW * heightToWidth)
        let cx = w * 0.5
        let cy = h * centerYFraction
        return CGRect(x: cx - ovalW / 2, y: cy - ovalH / 2, width: ovalW, height: ovalH)
    }

    /// Enlarge `src` about its centre by `scale` (e.g. 1.10 = 110%).
    public static func scaledAboutCenter(_ src: CGRect, scale: CGFloat) -> CGRect {
        let cx = src.midX
        let cy = src.midY
        let hw = src.width * scale * 0.5
        let hh = src.height * scale * 0.5
        return CGRect(x: cx - hw, y: cy - hh, width: hw * 2, height: hh * 2)
    }

    /// Map a rect from upright analysis-frame pixels into preview pixels (aspect-fill).
    public static func mapFrameToView(
        _ frameRect: CGRect,
        frameSize: CGSize,
        viewSize: CGSize
    ) -> CGRect {
        let scale = max(viewSize.width / frameSize.width, viewSize.height / frameSize.height)
        let dx = (viewSize.width - frameSize.width * scale) / 2
        let dy = (viewSize.height - frameSize.height * scale) / 2
        return CGRect(
            x: frameRect.minX * scale + dx,
            y: frameRect.minY * scale + dy,
            width: frameRect.width * scale,
            height: frameRect.height * scale
        )
    }

    /// Face box vs oval box — both must be in the same coordinate space.
    public static func judge(face: CGRect, oval: CGRect) -> OvalFrameHint {
        guard face.width > 0, face.height > 0, oval.width > 0, oval.height > 0 else {
            return .outside
        }

        let faceSize = max(face.width, face.height)
        let ovalSize = max(oval.width, oval.height)
        let sizeRatio = faceSize / ovalSize
        if sizeRatio < minSizeRatio { return .tooFar }
        if sizeRatio > maxSizeRatio { return .tooClose }

        let room = scaledAboutCenter(oval, scale: containScale)
        if face.minX < room.minX || face.minY < room.minY
            || face.maxX > room.maxX || face.maxY > room.maxY {
            return .outside
        }

        let centerLimit = maxCenterDistance * min(oval.width, oval.height)
        let dx = face.midX - oval.midX
        let dy = face.midY - oval.midY
        if hypot(dx, dy) > centerLimit { return .outside }

        return .ok
    }
}
