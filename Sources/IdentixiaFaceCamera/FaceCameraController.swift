import AVFoundation
import CoreMedia
import Foundation
import IdentixiaFaceEngine
import UIKit

public enum CameraLens: Sendable {
    case front
    case back

    public var flipped: CameraLens { self == .front ? .back : .front }

    internal var position: AVCaptureDevice.Position { self == .front ? .front : .back }
}

public struct CameraOptions: Sendable {
    public var lens: CameraLens
    /// The capture preset. `.hd1280x720` is what the engine is tuned for.
    public var sessionPreset: AVCaptureSession.Preset
    /// Long side a captured still is scaled to.
    public var captureMaxSide: CGFloat

    public init(
        lens: CameraLens = .front,
        sessionPreset: AVCaptureSession.Preset = .hd1280x720,
        captureMaxSide: CGFloat = 1280
    ) {
        self.lens = lens
        self.sessionPreset = sessionPreset
        self.captureMaxSide = captureMaxSide
    }
}

/// One analysed camera frame.
///
/// `image` is owned by the controller and is closed as soon as the handler returns — read
/// what you need from it, do not keep it. ``capture()`` decodes this same frame as a still,
/// for a shutter that should hand back exactly the frame the user was looking at.
public final class AnalyzedFrame {

    public let image: FaceImage
    public let uprightSize: CGSize
    public let lens: CameraLens

    private let sampleBuffer: CMSampleBuffer
    private let captureMaxSide: CGFloat

    public var isMirrored: Bool { lens == .front }

    internal init(
        image: FaceImage,
        uprightSize: CGSize,
        lens: CameraLens,
        sampleBuffer: CMSampleBuffer,
        captureMaxSide: CGFloat
    ) {
        self.image = image
        self.uprightSize = uprightSize
        self.lens = lens
        self.sampleBuffer = sampleBuffer
        self.captureMaxSide = captureMaxSide
    }

    /// This frame as an upright `UIImage`, mirrored when it came from the front camera.
    public func capture() -> UIImage? {
        CameraFrames.image(
            from: sampleBuffer,
            maxSide: captureMaxSide,
            mirrored: isMirrored
        )
    }
}

/// Called on the capture queue, one frame at a time.
public typealias FaceFrameHandler = (AnalyzedFrame) -> Void

/// A running `AVCaptureSession` that feeds the engine.
///
/// Frames arrive on one dedicated queue with late frames discarded, so a slow frame is
/// dropped rather than queued. A backlog on a face pipeline is not throughput that clears
/// later — it shows up as a preview running seconds behind the person in front of it, and
/// then as boxes drawn where a face used to be.
///
/// ```swift
/// let camera = FaceCameraController()
/// camera.setHandler { frame in
///     let faces = try? FaceDetector.detectBlocking(frame.image, options: .boxesOnly)
///     DispatchQueue.main.async { self.boxes = faces?.map(\.bounds) ?? [] }
/// }
/// camera.start()
/// ```
///
/// ``stop()`` tears the session down; the controller can be started again.
public final class FaceCameraController: NSObject {

    public let session = AVCaptureSession()

    private var options: CameraOptions
    private let captureQueue = DispatchQueue(label: "com.identixia.facesdk.camera", qos: .userInitiated)
    private let output = AVCaptureVideoDataOutput()

    private var handler: FaceFrameHandler?
    private var pendingCapture: ((UIImage?) -> Void)?
    private let handlerLock = NSLock()
    /// Drop late frames while a previous analysis is still running so `stop()` is not
    /// stuck behind a multi-second liveness detect (iOS terminate-watchdog ~5–9s).
    private var analyzing = false

    public var lens: CameraLens { options.lens }

    public init(options: CameraOptions = CameraOptions()) {
        self.options = options
        super.init()
    }

    /// Asks for camera permission. Returns the answer; does not show anything of its own.
    public static func requestAccess() async -> Bool {
        if AVCaptureDevice.authorizationStatus(for: .video) == .authorized { return true }
        return await AVCaptureDevice.requestAccess(for: .video)
    }

    public static var isAuthorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    }

    public func setHandler(_ handler: FaceFrameHandler?) {
        handlerLock.lock()
        defer { handlerLock.unlock() }
        self.handler = handler
    }

    /// Delivers the next analysed frame as a still, on the main queue.
    ///
    /// Served from the analysis stream rather than a second `AVCapturePhotoOutput`, so the
    /// frame the user gets is the one they were looking at and the session is configured once.
    public func captureNextFrame(_ completion: @escaping (UIImage?) -> Void) {
        handlerLock.lock()
        defer { handlerLock.unlock() }
        pendingCapture = completion
    }

    public func setLens(_ lens: CameraLens) {
        guard lens != options.lens else { return }
        options.lens = lens
        // Rebind on the capture queue even if start() has not finished configuring yet —
        // otherwise a fast tap before the first configure leaves the old lens attached.
        captureQueue.async { [weak self] in
            guard let self else { return }
            if !self.configured {
                self.configureIfNeeded()
                if !self.session.isRunning { self.session.startRunning() }
                return
            }
            let wasRunning = self.session.isRunning
            if wasRunning { self.session.stopRunning() }
            self.session.beginConfiguration()
            self.session.inputs.forEach(self.session.removeInput)
            self.attachInput()
            self.configureVideoConnection()
            self.session.commitConfiguration()
            if wasRunning { self.session.startRunning() }
        }
    }

    public func start() {
        captureQueue.async { [weak self] in
            guard let self, !self.session.isRunning else { return }
            self.configureIfNeeded()
            self.session.startRunning()
        }
    }

    public func stop() {
        captureQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    // MARK: Configuration

    private var configured = false

    private func configureIfNeeded() {
        guard !configured else { return }
        configured = true

        session.beginConfiguration()
        session.sessionPreset = options.sessionPreset

        attachInput()

        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: captureQueue)
        if session.canAddOutput(output) { session.addOutput(output) }
        configureVideoConnection()

        session.commitConfiguration()
    }

    private func attachInput() {
        guard
            let device = AVCaptureDevice.default(
                .builtInWideAngleCamera,
                for: .video,
                position: options.lens.position
            ),
            let input = try? AVCaptureDeviceInput(device: device)
        else { return }
        if session.canAddInput(input) { session.addInput(input) }
    }

    /// Portrait buffers so detection bounds share the preview's upright space.
    /// Front-camera mirroring stays in the overlay — not in the pixels — so boxes and
    /// stills stay in one coordinate system.
    private func configureVideoConnection() {
        guard let connection = output.connection(with: .video) else { return }
        if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
    }

}

extension FaceCameraController: AVCaptureVideoDataOutputSampleBufferDelegate {

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        handlerLock.lock()
        let capture = pendingCapture
        pendingCapture = nil
        let handler = self.handler
        handlerLock.unlock()

        // The shutter is served first: a caller waiting on a still should not wait for
        // another detect pass to finish before getting one.
        if let capture {
            let still = CameraFrames.image(
                from: sampleBuffer,
                maxSide: options.captureMaxSide,
                mirrored: options.lens == .front
            )
            DispatchQueue.main.async { capture(still) }
        }

        guard let handler else { return }
        handlerLock.lock()
        let busy = analyzing
        if !busy { analyzing = true }
        handlerLock.unlock()
        guard !busy else { return }

        guard let image = try? FaceImage(sampleBuffer: sampleBuffer) else {
            handlerLock.lock(); analyzing = false; handlerLock.unlock()
            return
        }
        defer {
            image.close()
            handlerLock.lock(); analyzing = false; handlerLock.unlock()
        }

        handler(
            AnalyzedFrame(
                image: image,
                uprightSize: CGSize(width: image.width, height: image.height),
                lens: options.lens,
                sampleBuffer: sampleBuffer,
                captureMaxSide: options.captureMaxSide
            )
        )
    }
}
