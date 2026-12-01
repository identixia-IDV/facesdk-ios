import AVFoundation
import Combine
import IdentixiaFaceCamera
import IdentixiaFaceEngine
import SwiftUI
import UIKit

/// How a ready-made flow ends.
///
/// Cancellation is an outcome, not a failure: a user who changes their mind has not
/// encountered an error, and an integration that reports one will show them an alarming
/// message for an ordinary action.
public enum FaceFlowOutcome<Value> {
    case success(Value)
    case cancelled
    case failure(FaceSdkError, String)
}

/// Camera permission as one value plus a request function.
public final class CameraPermission: ObservableObject {
    @Published public private(set) var granted: Bool

    public init() {
        granted = FaceCameraController.isAuthorized
    }

    public func refresh() {
        granted = FaceCameraController.isAuthorized
    }

    public func request() {
        Task { @MainActor in
            granted = await FaceCameraController.requestAccess()
        }
    }
}

/// An ``ActiveLivenessSession`` plus the camera that feeds it, tied to one view's lifetime.
///
/// It exists because wiring those two together correctly is four things that are each easy
/// to get wrong: start the session only once the engine is ready, feed every frame to it and
/// nothing else, stop the camera when the view goes away, and cancel the attempt so a
/// session is not left running against a camera that has gone.
public final class ActiveLivenessController: ObservableObject {

    @Published public private(set) var state = ActiveLivenessState()
    @Published public private(set) var lens: CameraLens

    /// The same value as a publisher, for a view that holds this in `@State` rather than
    /// `@StateObject`. `@Published private(set)` puts `$state` out of reach from another
    /// module — the projected value takes the setter's visibility.
    public var statePublisher: AnyPublisher<ActiveLivenessState, Never> {
        $state.eraseToAnyPublisher()
    }

    public let camera: FaceCameraController
    private var session: ActiveLivenessSession
    private var policy: ActiveLivenessPolicy
    private var bag = Set<AnyCancellable>()

    public init(policy: ActiveLivenessPolicy = .default, lens: CameraLens = .front) {
        self.policy = policy
        self.lens = lens
        camera = FaceCameraController(options: CameraOptions(lens: lens))
        session = ActiveLivenessSession(policy: policy)
        observe()
    }

    private func observe() {
        bag.removeAll()
        session.statePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.state = $0 }
            .store(in: &bag)
    }

    public func begin() {
        let session = session
        camera.setHandler { frame in session.submit(frame.image) }
        camera.start()
        if state.phase == .idle { session.start() }
    }

    public func end() {
        // Cancel first so an in-flight submit exits without another full detect, then
        // drop the handler so stop() is not queued behind more analysis.
        session.cancel()
        camera.setHandler(nil)
        camera.stop()
    }

    /// Switches policy without tearing down the camera.
    ///
    /// Recreating ``FaceCameraController`` while ``CameraPreview`` is still attached races
    /// `AVCaptureVideoPreviewLayer` against FigCapture and aborts (seen when the sample
    /// changes Quick / Default / Strict). Android keeps one camera and only rebuilds the
    /// session — do the same here.
    public func applyPolicy(_ policy: ActiveLivenessPolicy) {
        camera.setHandler(nil)
        session.cancel()
        self.policy = policy
        session = ActiveLivenessSession(policy: policy)
        observe()
        let session = session
        camera.setHandler { frame in session.submit(frame.image) }
        camera.start()
        session.start()
    }

    public func restart() {
        session.start()
    }

    public func cancel() {
        session.cancel()
    }

    public func setLens(_ lens: CameraLens) {
        guard lens != self.lens else { return }
        self.lens = lens
        camera.setLens(lens)
        session.start()
    }

    public func flipLens() {
        setLens(lens.flipped)
    }

    public func result() -> ActiveLivenessResult { session.result() }

    /// Preview size in points so framing uses the same oval the overlay draws.
    public func setPreviewSize(_ size: CGSize) {
        session.setPreviewSize(width: Int(size.width.rounded()), height: Int(size.height.rounded()))
    }
}

/// The whole active-liveness flow, as one full-bleed camera screen.
///
/// There is no shutter. The attempt runs on the live stream and ends itself — asking a user
/// to press a button at the end of a sequence of movements is asking them to stop doing the
/// thing being measured.
///
/// ```swift
/// ActiveLivenessFlow(policy: .default) { outcome in
///     if case .success(let result) = outcome, result.passed { proceed() }
/// }
/// ```
///
/// `onOutcome` fires once per attempt. `autoRestart` re-arms after a failure so a kiosk does
/// not strand someone on a dead screen; leave it off where a failure should be handled by
/// the host, which is the usual case for anything that gates access.
///
/// Give it the whole screen. A face flow squeezed into a card is one a user cannot aim.
public struct ActiveLivenessFlow: View {

    @StateObject private var controller: ActiveLivenessController
    @StateObject private var permission = CameraPermission()
    @State private var sdkStatus: SdkStatus = IdentixiaFaceSdk.status
    @State private var delivered = false

    private let autoRestart: Bool
    private let allowLensSwitch: Bool
    private let onOutcome: (FaceFlowOutcome<ActiveLivenessResult>) -> Void

    public init(
        policy: ActiveLivenessPolicy = .default,
        lens: CameraLens = .front,
        autoRestart: Bool = false,
        allowLensSwitch: Bool = true,
        onOutcome: @escaping (FaceFlowOutcome<ActiveLivenessResult>) -> Void
    ) {
        _controller = StateObject(
            wrappedValue: ActiveLivenessController(policy: policy, lens: lens)
        )
        self.autoRestart = autoRestart
        self.allowLensSwitch = allowLensSwitch
        self.onOutcome = onOutcome
    }

    private var ready: Bool { sdkStatus == .ready }

    public var body: some View {
        // Live state stays inside ObservedObject children so CameraSurface is not
        // rebuilt on every progress tick (SE-class scene-update watchdog).
        ActiveLivenessFlowSurface(
            controller: controller,
            permission: permission,
            ready: ready,
            sdkStatus: sdkStatus,
            allowLensSwitch: allowLensSwitch,
            onRestart: {
                delivered = false
                controller.restart()
            },
            onFlip: {
                delivered = false
                controller.flipLens()
            }
        )
        .ignoresSafeArea()
        .onReceive(IdentixiaFaceSdk.statusPublisher) { sdkStatus = $0 }
        .onChange(of: permission.granted) { _ in startIfPossible() }
        .onChange(of: sdkStatus) { _ in startIfPossible() }
        .onAppear { startIfPossible() }
        .onDisappear { controller.end() }
        .onReceive(controller.statePublisher.map(\.phase).removeDuplicates()) { phase in
            deliver(phase)
        }
    }

    private func startIfPossible() {
        guard permission.granted, ready else { return }
        delivered = false
        controller.begin()
    }

    private func deliver(_ phase: ActivePhase) {
        guard phase == .passed || phase == .failed, !delivered else { return }
        delivered = true
        let result = controller.result()
        if result.failure == .cancelled {
            onOutcome(.cancelled)
        } else {
            onOutcome(.success(result))
            if autoRestart, !result.passed {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    delivered = false
                    controller.restart()
                }
            }
        }
    }
}

/// Camera + chrome that observe ``ActiveLivenessController`` without invalidating the host.
private struct ActiveLivenessFlowSurface: View {
    @ObservedObject var controller: ActiveLivenessController
    @ObservedObject var permission: CameraPermission
    let ready: Bool
    let sdkStatus: SdkStatus
    let allowLensSwitch: Bool
    let onRestart: () -> Void
    let onFlip: () -> Void

    private var state: ActiveLivenessState { controller.state }

    var body: some View {
        CameraSurface(
            controller: controller.camera,
            reticle: .none,
            mirrored: controller.lens == .front
        ) {
            if permission.granted {
                ActiveLivenessOverlay(
                    state: state,
                    mirrored: controller.lens == .front,
                    onPreviewSize: { controller.setPreviewSize($0) }
                )
                chrome
            } else {
                CameraBlockedPanel(onRequest: permission.request)
            }
        }
    }

    @ViewBuilder
    private var chrome: some View {
        VStack {
            VStack(spacing: 14) {
                HStack {
                    LiveBadge(active: state.isRunning)
                    Spacer()
                    if !ready {
                        Text(IdentixiaFaceSdk.describe(sdkStatus))
                            .font(.caption)
                            .padding(.horizontal, 11).padding(.vertical, 6)
                            .background(.black.opacity(0.45), in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
                ChallengeTrack(state: state)
            }
            .padding(16)

            Spacer()

            VStack(spacing: 18) {
                ActiveLivenessCallout(state: state, mirrored: controller.lens == .front)
                HStack(spacing: 14) {
                    if state.isFinished {
                        Button(action: onRestart) {
                            Label("Try again", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        GlassIconButton(
                            systemImage: "xmark",
                            label: "Cancel",
                            enabled: state.isRunning,
                            action: controller.cancel
                        )
                    }
                    if allowLensSwitch, !state.isFinished {
                        GlassIconButton(
                            systemImage: "arrow.triangle.2.circlepath.camera",
                            label: "Switch camera",
                            action: onFlip
                        )
                    }
                }
            }
            .padding(.bottom, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Capture / liveness / verification flows

/// A face the user captured, with the observation that was found in it.
public struct CapturedFace {
    public let image: UIImage
    public let observation: FaceObservation?

    public init(image: UIImage, observation: FaceObservation?) {
        self.image = image
        self.observation = observation
    }
}

/// Live preview face count / timing for shutter-gated capture flows.
final class FacePreviewScanner: ObservableObject {
    @Published var faces: [FaceObservation] = []
    @Published var frameSize: CGSize = .zero
    @Published var detectMillis: Double = 0

    private var options: DetectOptions

    init(options: DetectOptions = .boxesOnly) {
        self.options = options
    }

    func retune(_ options: DetectOptions) {
        self.options = options
    }

    func onFrame(_ frame: AnalyzedFrame) {
        let started = DispatchTime.now().uptimeNanoseconds
        let detected = (try? IdentixiaFaceSdk.engineBlocking {
            try FaceDetector.detectBlocking(frame.image, options: options)
        }) ?? []
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        let size = frame.uprightSize
        DispatchQueue.main.async {
            self.faces = detected
            self.frameSize = size
            self.detectMillis = ms
        }
    }
}

/// Capture one face.
///
/// The shutter stays disabled until the engine actually sees a single face, so the common
/// failure — a capture with nobody in it, or with two people — is prevented rather than
/// reported afterwards.
public struct FaceCaptureFlow: View {

    private let guidance: String
    private let allowLensSwitch: Bool
    private let onOutcome: (FaceFlowOutcome<CapturedFace>) -> Void

    @StateObject private var permission = CameraPermission()
    @StateObject private var scanner = FacePreviewScanner(options: .boxesOnly)
    @State private var camera: FaceCameraController
    @State private var lens: CameraLens
    @State private var busy = false
    @State private var sdkStatus: SdkStatus = IdentixiaFaceSdk.status

    public init(
        lens: CameraLens = .front,
        guidance: String = "Centre your face in the frame",
        allowLensSwitch: Bool = true,
        onOutcome: @escaping (FaceFlowOutcome<CapturedFace>) -> Void
    ) {
        self.guidance = guidance
        self.allowLensSwitch = allowLensSwitch
        self.onOutcome = onOutcome
        _lens = State(initialValue: lens)
        _camera = State(initialValue: FaceCameraController(options: CameraOptions(lens: lens)))
    }

    public var body: some View {
        captureShell(
            permission: permission,
            camera: camera,
            lens: lens,
            scanner: scanner,
            busy: busy,
            badge: {
                switch scanner.faces.count {
                case 0: return (guidance, nil as Verdict?)
                case 1: return ("Ready · \(Int(scanner.detectMillis)) ms", .pass)
                default: return ("\(scanner.faces.count) faces · one person please", .caution)
                }
            }(),
            captureEnabled: permission.granted && !busy && scanner.faces.count == 1,
            allowLensSwitch: allowLensSwitch,
            onCapture: capture,
            onFlip: flip
        )
        .ignoresSafeArea()
        .onReceive(IdentixiaFaceSdk.statusPublisher) { sdkStatus = $0 }
        .onChange(of: permission.granted) { _ in startIfPossible() }
        .onChange(of: sdkStatus) { _ in startIfPossible() }
        .onAppear { startIfPossible() }
        .onDisappear { stop() }
    }

    private func startIfPossible() {
        guard permission.granted, sdkStatus == .ready else { return }
        let scanner = scanner
        camera.setHandler { scanner.onFrame($0) }
        camera.start()
    }

    private func stop() {
        camera.setHandler(nil)
        camera.stop()
    }

    private func flip() {
        lens = lens.flipped
        camera.setLens(lens)
    }

    private func capture() {
        guard !busy else { return }
        busy = true
        camera.captureNextFrame { bitmap in
            Task { @MainActor in
                defer { busy = false }
                guard let bitmap else {
                    onOutcome(.failure(
                        FaceSdkError(.cameraUnavailable, "The camera returned no frame"),
                        "The camera returned no frame"
                    ))
                    return
                }
                let observation = try? await withFaceImage(bitmap) {
                    try await FaceDetector.detectLargest($0, options: .full)
                }
                onOutcome(.success(CapturedFace(image: bitmap, observation: observation)))
            }
        }
    }
}

/// Capture a face and score its liveness.
///
/// The preview scores continuously so the difference between a face and a photo of that face
/// is visible while you hold one up; the shutter then runs the full check.
public struct FaceLivenessFlow: View {

    private let policy: LivenessPolicy
    private let allowLensSwitch: Bool
    private let onOutcome: (FaceFlowOutcome<LivenessResult>) -> Void

    @StateObject private var permission = CameraPermission()
    @StateObject private var scanner = FacePreviewScanner(options: .boxesOnly)
    @State private var camera: FaceCameraController
    @State private var lens: CameraLens
    @State private var busy = false
    @State private var sdkStatus: SdkStatus = IdentixiaFaceSdk.status

    public init(
        policy: LivenessPolicy = .default,
        lens: CameraLens = .front,
        allowLensSwitch: Bool = true,
        onOutcome: @escaping (FaceFlowOutcome<LivenessResult>) -> Void
    ) {
        self.policy = policy
        self.allowLensSwitch = allowLensSwitch
        self.onOutcome = onOutcome
        _lens = State(initialValue: lens)
        _camera = State(initialValue: FaceCameraController(options: CameraOptions(lens: lens)))
    }

    public var body: some View {
        let live = scanner.faces.first
        captureShell(
            permission: permission,
            camera: camera,
            lens: lens,
            scanner: scanner,
            busy: busy,
            badge: {
                if sdkStatus != .ready {
                    return (IdentixiaFaceSdk.describe(sdkStatus), nil as Verdict?)
                }
                if live == nil {
                    return ("Looking for a face", nil)
                }
                return ("1 face · \(Int(scanner.detectMillis)) ms", .pass)
            }(),
            captureEnabled: permission.granted && !busy && sdkStatus == .ready,
            allowLensSwitch: allowLensSwitch,
            onCapture: capture,
            onFlip: flip
        )
        .ignoresSafeArea()
        .onReceive(IdentixiaFaceSdk.statusPublisher) { sdkStatus = $0 }
        .onChange(of: permission.granted) { _ in startIfPossible() }
        .onChange(of: sdkStatus) { _ in startIfPossible() }
        .onAppear { startIfPossible() }
        .onDisappear { stop() }
    }

    private func startIfPossible() {
        guard permission.granted, sdkStatus == .ready else { return }
        let scanner = scanner
        camera.setHandler { scanner.onFrame($0) }
        camera.start()
    }

    private func stop() {
        camera.setHandler(nil)
        camera.stop()
    }

    private func flip() {
        lens = lens.flipped
        camera.setLens(lens)
    }

    private func capture() {
        guard !busy else { return }
        busy = true
        camera.captureNextFrame { bitmap in
            Task { @MainActor in
                defer { busy = false }
                guard let bitmap else {
                    onOutcome(.failure(
                        FaceSdkError(.cameraUnavailable, "The camera returned no frame"),
                        "The camera returned no frame"
                    ))
                    return
                }
                do {
                    let result = try await withFaceImage(bitmap) {
                        try await PassiveLivenessEvaluator.evaluate($0, policy: policy)
                    }
                    onOutcome(.success(result))
                } catch {
                    onOutcome(error.asFaceFlowFailure())
                }
            }
        }
    }
}

/// Capture a face and verify it against one stored template.
///
/// With `requireLiveness` on, a probe that fails the liveness check never reaches the
/// comparison — a presentation attack that matches is still an attack.
public struct FaceVerificationFlow: View {

    private let reference: FaceTemplate
    private let policy: VerificationPolicy
    private let livenessPolicy: LivenessPolicy
    private let requireLiveness: Bool
    private let profile: QualityProfile
    private let allowLensSwitch: Bool
    private let onOutcome: (FaceFlowOutcome<VerificationResult>) -> Void

    @StateObject private var permission = CameraPermission()
    @StateObject private var scanner: FacePreviewScanner
    @State private var camera: FaceCameraController
    @State private var lens: CameraLens
    @State private var busy = false
    @State private var sdkStatus: SdkStatus = IdentixiaFaceSdk.status

    public init(
        reference: FaceTemplate,
        policy: VerificationPolicy = .default,
        livenessPolicy: LivenessPolicy = .default,
        requireLiveness: Bool = true,
        profile: QualityProfile = .verification,
        lens: CameraLens = .front,
        allowLensSwitch: Bool = true,
        onOutcome: @escaping (FaceFlowOutcome<VerificationResult>) -> Void
    ) {
        self.reference = reference
        self.policy = policy
        self.livenessPolicy = livenessPolicy
        self.requireLiveness = requireLiveness
        self.profile = profile
        self.allowLensSwitch = allowLensSwitch
        self.onOutcome = onOutcome
        _lens = State(initialValue: lens)
        _camera = State(initialValue: FaceCameraController(options: CameraOptions(lens: lens)))
        _scanner = StateObject(wrappedValue: FacePreviewScanner(
            options: DetectOptions(wantLiveness: requireLiveness, wantQuality: true)
        ))
    }

    public var body: some View {
        captureShell(
            permission: permission,
            camera: camera,
            lens: lens,
            scanner: scanner,
            busy: busy,
            badge: {
                if scanner.faces.isEmpty {
                    return ("Centre your face in the frame", nil as Verdict?)
                }
                return ("Hold still · \(Int(scanner.detectMillis)) ms", .pass)
            }(),
            boxes: scanner.faces.map { face in
                PreviewBox(bounds: face.bounds, verdict: verdict(for: face))
            },
            captureEnabled: permission.granted && !busy && sdkStatus == .ready,
            allowLensSwitch: allowLensSwitch,
            onCapture: capture,
            onFlip: flip
        )
        .ignoresSafeArea()
        .onReceive(IdentixiaFaceSdk.statusPublisher) { sdkStatus = $0 }
        .onChange(of: permission.granted) { _ in startIfPossible() }
        .onChange(of: sdkStatus) { _ in startIfPossible() }
        .onAppear { startIfPossible() }
        .onDisappear { stop() }
    }

    private func verdict(for face: FaceObservation) -> Verdict {
        guard requireLiveness else { return .pass }
        if face.livenessScore.isNaN { return .unknown }
        return face.livenessScore >= livenessPolicy.liveThreshold ? .pass : .fail
    }

    private func startIfPossible() {
        guard permission.granted, sdkStatus == .ready else { return }
        let scanner = scanner
        camera.setHandler { scanner.onFrame($0) }
        camera.start()
    }

    private func stop() {
        camera.setHandler(nil)
        camera.stop()
    }

    private func flip() {
        lens = lens.flipped
        camera.setLens(lens)
    }

    private func capture() {
        guard !busy else { return }
        busy = true
        camera.captureNextFrame { bitmap in
            Task { @MainActor in
                defer { busy = false }
                guard let bitmap else {
                    onOutcome(.failure(
                        FaceSdkError(.cameraUnavailable, "The camera returned no frame"),
                        "The camera returned no frame"
                    ))
                    return
                }
                do {
                    let result = try await withFaceImage(bitmap) { image -> VerificationResult in
                        if requireLiveness {
                            let liveness = try await PassiveLivenessEvaluator.evaluate(
                                image,
                                policy: livenessPolicy
                            )
                            if !liveness.isLive {
                                return VerificationResult(
                                    decision: .inconclusive,
                                    similarityScore: -1,
                                    appliedThreshold: policy.matchThreshold,
                                    policyId: policy.policyId,
                                    report: liveness.report
                                )
                            }
                        }
                        return try await FaceRecognizer.verify(
                            image,
                            against: reference,
                            policy: policy,
                            profile: profile
                        )
                    }
                    onOutcome(.success(result))
                } catch {
                    onOutcome(error.asFaceFlowFailure())
                }
            }
        }
    }
}

// MARK: - Shared capture chrome

private func captureShell(
    permission: CameraPermission,
    camera: FaceCameraController,
    lens: CameraLens,
    scanner: FacePreviewScanner,
    busy: Bool,
    badge: (text: String, verdict: Verdict?),
    boxes: [PreviewBox] = [],
    captureEnabled: Bool,
    allowLensSwitch: Bool,
    onCapture: @escaping () -> Void,
    onFlip: @escaping () -> Void
) -> some View {
    VStack(spacing: 0) {
        CameraSurface(
            controller: camera,
            reticle: .oval,
            boxes: boxes.isEmpty
                ? scanner.faces.map { PreviewBox(bounds: $0.bounds, verdict: .pass) }
                : boxes,
            frameSize: scanner.frameSize,
            mirrored: lens == .front
        ) {
            if permission.granted {
                VStack {
                    HStack {
                        if let verdict = badge.verdict {
                            StatusPill(badge.text, verdict: verdict)
                        } else {
                            Text(badge.text)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(.black.opacity(0.45), in: Capsule())
                                .foregroundStyle(.white)
                        }
                        Spacer()
                    }
                    .padding(16)
                    Spacer()
                    if busy {
                        ProgressView()
                            .tint(.white)
                            .padding(.bottom, 12)
                    }
                }
            } else {
                CameraBlockedPanel(onRequest: permission.request)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)

        CameraDock(
            onCapture: onCapture,
            captureEnabled: captureEnabled,
            busy: busy,
            onSwitchCamera: allowLensSwitch ? onFlip : nil
        )
        .background(Brand.cameraBackdrop)
    }
}

private func withFaceImage<T>(
    _ bitmap: UIImage,
    _ body: (FaceImage) async throws -> T
) async throws -> T {
    let image = try FaceImage(uiImage: bitmap)
    defer { image.close() }
    return try await body(image)
}

private extension Error {
    func asFaceFlowFailure<T>() -> FaceFlowOutcome<T> {
        if let error = self as? FaceSdkError {
            return .failure(error, error.message)
        }
        return .failure(
            FaceSdkError(.internalError, localizedDescription),
            localizedDescription
        )
    }
}

