import CoreGraphics
import Foundation
import facefullsdk

/// Geometry on a decoded image, done in the engine rather than on a `UIImage`.
///
/// Worth using when an image is already inside the engine: rotating a 12-megapixel photo by
/// pulling it back out, turning it and uploading it again costs two full copies and the
/// decode. These operate on the engine's own buffer.
///
/// ``rotated(quarters:)`` and ``cropped(to:)`` return a **new** image that the caller owns
/// and must close; ``mirror(vertical:)`` changes this one in place.
public extension FaceImage {

    /// A copy rotated by `quarters` × 90° clockwise. The caller owns the result.
    func rotated(quarters: Int) throws -> FaceImage? {
        let frame = try requireOpen()
        guard let turned = frame.rotate90(Int32(quarters)) else { return nil }
        return FaceImage(frame: turned, uiImage: nil)
    }

    /// Flips this image in place — `vertical: false` mirrors left-to-right.
    func mirror(vertical: Bool) throws {
        try requireOpen().mirrorVertical(vertical)
    }

    /// A copy of `rect`. The caller owns the result. Nil when the rectangle is unusable.
    func cropped(to rect: CGRect) throws -> FaceImage? {
        let frame = try requireOpen()
        guard let piece = frame.crop(rect) else { return nil }
        return FaceImage(frame: piece, uiImage: nil)
    }

    /// This image encoded as JPEG at `quality` (1...100).
    func jpegData(quality: Int = 90) throws -> Data? {
        try requireOpen().toJpeg(Int32(quality))
    }
}

/// A network camera the engine reads directly.
///
/// `openIpCamera` speaks MJPEG over HTTP, which is what most access-control and doorway
/// cameras expose. Frames arrive as ``FaceImage``s, so everything else in this SDK works on
/// them unchanged.
///
/// ```swift
/// guard let camera = IpCameraSource.open(url: url) else { return }
/// defer { camera.close() }
/// if let frame = camera.grab() {
///     defer { frame.close() }
///     let faces = try await FaceDetector.detect(frame)
/// }
/// ```
///
/// The session holds a socket; close it. A camera session left open across a screen rotation
/// is a file descriptor nobody owns.
public final class IpCameraSource {

    private let session: FaceFullCameraSession
    private var closed = false

    private init(session: FaceFullCameraSession) {
        self.session = session
    }

    /// Nil when the stream could not be opened. `user` and `password` may be empty.
    public static func open(url: String, user: String = "", password: String = "") -> IpCameraSource? {
        IdentixiaFaceSdk.engineBlocking {
            guard IdentixiaFaceSdk.isReady else { return nil }
            let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let session = FaceFullSDK.openIpCamera(
                trimmed,
                user: user.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password
            ) else { return nil }
            return IpCameraSource(session: session)
        }
    }

    /// The next frame, or nil when the stream stalled. The caller owns and closes it.
    public func grab() -> FaceImage? {
        IdentixiaFaceSdk.engineBlocking {
            guard !closed, let frame = session.grab() else { return nil }
            return FaceImage(frame: frame, uiImage: nil)
        }
    }

    public func close() {
        IdentixiaFaceSdk.engineBlocking {
            guard !closed else { return }
            closed = true
            session.close()
        }
    }

    deinit {
        if !closed { session.close() }
    }
}
