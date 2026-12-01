import Combine
import CoreGraphics
import Foundation
import IdentixiaFaceEngine
import SwiftUI

/// What the subject should change before a capture can be taken.
public enum CaptureHint: Sendable {
    case none
    case noFace
    case multipleFaces
    case tooFar
    case tooClose
    case offCentre
    case lookStraight
    case lowQuality
    case notLive
    /// Everything is right; the hold is counting down.
    case holdStill

    public var message: String {
        switch self {
        case .none: return ""
        case .noFace: return "Point at a face"
        case .multipleFaces: return "One person at a time"
        case .tooFar: return "Move a little closer"
        case .tooClose: return "Move back a little"
        case .offCentre: return "Centre your face"
        case .lookStraight: return "Look straight at the camera"
        case .lowQuality: return "Find better light"
        case .notLive: return "Hold up your own face, not a photo"
        case .holdStill: return "Hold it"
        }
    }

    public var isBlocking: Bool { self != .none && self != .holdStill }
}

/// How an auto-capture decides.
public struct CapturePolicy: Sendable, Equatable {
    public var profile: QualityProfile
    /// How long a good face must be held before the shot is taken.
    public var hold: TimeInterval
    /// How long a bad frame is tolerated before the hold resets.
    ///
    /// Without this the counter restarts on every dropped frame and the shot is never taken,
    /// which is the usual reason an auto-capture feels broken rather than patient.
    public var grace: TimeInterval
    public var requireLive: Bool
    public var liveThreshold: Float
    /// When true, framing uses ``FaceOvalGuide`` (face rect vs oval rect).
    public var fitOval: Bool
    /// Used only when `fitOval` is false: smallest face as a fraction of the frame short side.
    public var minFaceFraction: CGFloat
    /// Used only when `fitOval` is false.
    public var maxOffCentre: CGFloat

    public init(
        profile: QualityProfile = .enrollment,
        hold: TimeInterval = 1.4,
        grace: TimeInterval = 0.35,
        requireLive: Bool = false,
        liveThreshold: Float = 0.5,
        fitOval: Bool = true,
        minFaceFraction: CGFloat = 0.30,
        maxOffCentre: CGFloat = 0.20
    ) {
        self.profile = profile
        self.hold = hold
        self.grace = grace
        self.requireLive = requireLive
        self.liveThreshold = liveThreshold
        self.fitOval = fitOval
        self.minFaceFraction = minFaceFraction
        self.maxOffCentre = maxOffCentre
    }

    public static func == (lhs: CapturePolicy, rhs: CapturePolicy) -> Bool {
        lhs.profile.profileId == rhs.profile.profileId
            && lhs.profile.maxYawDegrees == rhs.profile.maxYawDegrees
            && lhs.profile.maxPitchDegrees == rhs.profile.maxPitchDegrees
            && lhs.profile.maxRollDegrees == rhs.profile.maxRollDegrees
            && lhs.hold == rhs.hold
            && lhs.grace == rhs.grace
            && lhs.requireLive == rhs.requireLive
            && lhs.liveThreshold == rhs.liveThreshold
            && lhs.fitOval == rhs.fitOval
    }
}

/// What the coach is seeing right now.
///
/// Observed from SwiftUI; written per frame from the capture queue, so every published
/// change hops to the main thread first.
public final class CaptureCoach: ObservableObject {

    @Published public private(set) var hint: CaptureHint = .noFace
    /// 0...1 towards the shot.
    @Published public private(set) var progress: Double = 0
    @Published public private(set) var facesInFrame: Int = 0
    @Published public private(set) var detectMillis: Double = 0
    @Published public private(set) var lastQuality: Float = .nan
    @Published public private(set) var lastYaw: Float = .nan
    @Published public private(set) var lastPitch: Float = .nan
    @Published public private(set) var lastRoll: Float = .nan
    @Published public private(set) var lastLiveness: Float = .nan

    private var policy: CapturePolicy
    private var goodSince: TimeInterval = 0
    private var lastGoodAt: TimeInterval = 0
    private var armed = true

    public init(policy: CapturePolicy = CapturePolicy()) {
        self.policy = policy
    }

    public func retune(_ next: CapturePolicy) {
        policy = next
    }

    /// Stops it firing again until ``arm()`` is called. Use after a capture.
    public func disarm() {
        armed = false
        goodSince = 0
        set { $0.progress = 0 }
    }

    public func arm() {
        armed = true
        goodSince = 0
        lastGoodAt = 0
        set { $0.progress = 0 }
    }

    /// Resets the hold without changing whether it is armed. For a frame you chose to skip.
    public func interrupt() {
        goodSince = 0
        set { $0.progress = 0 }
    }

    /// Records how long the caller's own detect pass took, for the screen to show.
    public func recordDetect(_ ms: Double) {
        set { $0.detectMillis = ms }
    }

    /// Judges one analysed frame. Returns true exactly once per hold, when the shot is due.
    ///
    /// Call it from the camera handler, not from a view body: it is per-frame work, and the
    /// state it writes is what the view reads.
    @discardableResult
    public func onFrame(_ faces: [FaceObservation], frameSize: CGSize) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let face = faces.first
        let quality = face?.qualityScore ?? .nan
        let yaw = face?.pose.yaw ?? .nan
        let pitch = face?.pose.pitch ?? .nan
        let roll = face?.pose.roll ?? .nan
        let liveness = face?.livenessScore ?? .nan
        let verdict = judge(faces, frameSize: frameSize)
        let count = faces.count

        if verdict.isBlocking {
            // A short grace, so one noisy frame does not throw away a good hold.
            let lost = goodSince > 0 && now - lastGoodAt > policy.grace
            if lost { goodSince = 0 }
            set {
                $0.facesInFrame = count
                $0.hint = verdict
                $0.lastQuality = quality
                $0.lastYaw = yaw
                $0.lastPitch = pitch
                $0.lastRoll = roll
                $0.lastLiveness = liveness
                if lost { $0.progress = 0 }
            }
            return false
        }

        lastGoodAt = now
        if goodSince == 0 { goodSince = now }
        let held = now - goodSince
        let fraction = min(max(held / max(policy.hold, 0.01), 0), 1)
        set {
            $0.facesInFrame = count
            $0.hint = .holdStill
            $0.progress = fraction
            $0.lastQuality = quality
            $0.lastYaw = yaw
            $0.lastPitch = pitch
            $0.lastRoll = roll
            $0.lastLiveness = liveness
        }

        if fraction >= 1, armed {
            armed = false
            return true
        }
        return false
    }

    private func judge(_ faces: [FaceObservation], frameSize: CGSize) -> CaptureHint {
        if faces.isEmpty { return .noFace }
        if faces.count > 1 { return .multipleFaces }
        let face = faces[0]

        if frameSize.width > 0, frameSize.height > 0 {
            if policy.fitOval {
                let oval = FaceOvalGuide.rect(width: frameSize.width, height: frameSize.height)
                switch FaceOvalGuide.judge(face: face.bounds, oval: oval) {
                case .tooClose: return .tooClose
                case .tooFar: return .tooFar
                case .outside: return .offCentre
                case .ok: break
                }
            } else {
                let shortSide = min(frameSize.width, frameSize.height)
                let faceSide = max(face.bounds.width, face.bounds.height)
                if faceSide > shortSide * 0.88 { return .tooClose }
                if faceSide < shortSide * policy.minFaceFraction { return .tooFar }
                let dx = abs(face.bounds.midX - frameSize.width / 2) / frameSize.width
                let dy = abs(face.bounds.midY - frameSize.height / 2) / frameSize.height
                if dx > policy.maxOffCentre || dy > policy.maxOffCentre { return .offCentre }
            }
        }

        let pose = face.pose
        let tilted = exceeds(pose.yaw, policy.profile.maxYawDegrees)
            || exceeds(pose.pitch, policy.profile.maxPitchDegrees)
            || exceeds(pose.roll, policy.profile.maxRollDegrees)
        if tilted { return .lookStraight }

        if !face.qualityScore.isNaN, face.qualityScore < policy.profile.minQualityScore {
            return .lowQuality
        }

        if policy.requireLive, !face.livenessScore.isNaN,
           face.livenessScore < policy.liveThreshold {
            return .notLive
        }

        return .none
    }

    /// A measurement the engine did not produce is not a failure, so `nan` passes.
    private func exceeds(_ value: Float, _ limit: Float) -> Bool {
        !value.isNaN && abs(value) > limit
    }

    private func set(_ apply: @escaping (CaptureCoach) -> Void) {
        if Thread.isMainThread {
            apply(self)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                apply(self)
            }
        }
    }
}

/// The ring that fills while a good face is held.
///
/// Drawn on the oval's edge so the thing filling up and the thing you are aiming at are the
/// same object. A separate progress bar somewhere else on screen asks the user to watch two
/// places at once, at the exact moment they are being told to hold still.
public struct HoldRing: View {
    private let progress: Double
    private let tint: Color

    public init(progress: Double, tint: Color = Brand.green) {
        self.progress = progress
        self.tint = tint
    }

    public var body: some View {
        GeometryReader { geo in
            let oval = faceOvalRect(in: geo.size).insetBy(dx: -10, dy: -10)
            Ellipse()
                .trim(from: 0, to: min(max(progress, 0), 1))
                .stroke(tint, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                .frame(width: oval.width, height: oval.height)
                .position(x: oval.midX, y: oval.midY)
                .rotationEffect(.degrees(-90))
                .animation(.easeInOut(duration: 0.14), value: progress)
        }
        .allowsHitTesting(false)
    }
}
