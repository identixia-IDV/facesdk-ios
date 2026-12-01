import CoreGraphics
import Foundation

/// Active liveness: the subject is asked to do something, and the SDK watches whether they do.
///
/// Passive liveness (``PassiveLivenessEvaluator``) asks whether the thing in front of the
/// camera is a real face. Active liveness asks "is there a person there, responding, right
/// now". They answer different questions, and the second does not replace the first — a video
/// replay of someone turning their head completes a turn challenge perfectly.
///
/// So an attempt runs in three stages: get the face framed, clear the **passive gate**, then
/// ask the challenges. Nothing performs an action until the anti-spoofing score has been
/// cleared, which is the part that keeps a printed photo out.
///
/// See ``ActiveLivenessSession``.

/// One thing the subject is asked to do.
public enum ActiveChallenge: String, CaseIterable, Sendable {
    /// Close and reopen the eyes, ``ActiveLivenessPolicy/blinkCount`` times.
    case blink = "blink"
    case smile = "smile"
    /// Turn the head to the subject's left. Mirroring is handled by the UI, not here.
    case turnLeft = "turn_left"
    case turnRight = "turn_right"
    case tiltUp = "tilt_up"
    case tiltDown = "tilt_down"
    /// Move the face closer to the camera. Not every mounting allows it — off by default.
    case moveCloser = "move_closer"
    /// Turn the head towards a bearing the UI draws, picked at random for each step.
    ///
    /// The other turn challenges name one of four directions, which means a recording only
    /// has to cover four cases and a determined attacker can hold all four ready. A bearing
    /// drawn from a continuous circle cannot be enumerated, so the recording has to be made
    /// after the prompt is shown rather than before — which is the whole point of asking.
    ///
    /// The bearing lives on ``ActiveStep``, not here: the challenge is the kind of thing,
    /// the step is the instance of it with its own angle.
    case turnTowards = "turn_towards"

    /// The stable identifier. Translate your own prompts against this, not against the text.
    public var key: String { rawValue }

    /// True where turning the other way is a recoverable mistake rather than a failure.
    public var isDirectional: Bool {
        self == .turnLeft || self == .turnRight || self == .tiltUp || self == .tiltDown
            || self == .turnTowards
    }

    /// True where the step carries its own bearing and the UI has to draw it.
    public var needsBearing: Bool { self == .turnTowards }

    /// What to put on screen. The UI may translate it; this is the fallback.
    public var instruction: String {
        switch self {
        case .blink: return "Blink twice"
        case .smile: return "Smile"
        case .turnLeft: return "Turn your head left"
        case .turnRight: return "Turn your head right"
        case .tiltUp: return "Tilt your head up"
        case .tiltDown: return "Tilt your head down"
        case .moveCloser: return "Move a little closer"
        // Deliberately does not name a direction. The arrow says which way, and a sentence
        // that tried would be wrong for every bearing except four of them.
        case .turnTowards: return "Turn your head this way"
        }
    }

    /// A shorter form, for a chip or a step list.
    public var shortLabel: String {
        switch self {
        case .blink: return "Blink"
        case .smile: return "Smile"
        case .turnLeft: return "Left"
        case .turnRight: return "Right"
        case .tiltUp: return "Up"
        case .tiltDown: return "Down"
        case .moveCloser: return "Closer"
        case .turnTowards: return "Turn"
        }
    }

    public static func from(key: String?) -> ActiveChallenge? {
        guard let key else { return nil }
        return allCases.first { $0.rawValue.caseInsensitiveCompare(key) == .orderedSame }
    }

    /// Everything except ``moveCloser``, which a fixed mounting may make impossible, and
    /// ``turnTowards``, which is a mode of its own rather than one challenge among others.
    public static let defaultPool: [ActiveChallenge] =
        [.blink, .smile, .turnLeft, .turnRight, .tiltUp, .tiltDown]
}

/// One challenge as it was actually asked.
///
/// A plan is a list of these rather than of ``ActiveChallenge`` because
/// ``ActiveChallenge/turnTowards`` carries a bearing, and the bearing is the part that
/// cannot be known in advance. Everything else leaves it `nan`.
public struct ActiveStep: Sendable, Equatable {
    public let challenge: ActiveChallenge
    /// Clockwise from straight up **as the subject sees it**: 0 is up, 90 is their right,
    /// 180 is down, 270 is their left. The UI mirrors it for a front camera; the engine
    /// does not.
    public let bearingDegrees: Float

    public init(challenge: ActiveChallenge, bearingDegrees: Float = .nan) {
        self.challenge = challenge
        self.bearingDegrees = bearingDegrees
    }

    public var hasBearing: Bool { !bearingDegrees.isNaN }

    public var key: String {
        hasBearing ? "\(challenge.key)@\(Int(bearingDegrees))" : challenge.key
    }

    public var instruction: String { challenge.instruction }

    public var shortLabel: String {
        hasBearing ? "\(challenge.shortLabel) \(Int(bearingDegrees))°" : challenge.shortLabel
    }
}

/// How one active-liveness attempt is run and judged.
///
/// The defaults are the operating point this engine is tuned for. They are deliberately
/// **tolerant of the user and strict about spoofing**, which is the right way round: a user
/// who is sent round the loop twice gives up, and every retry is another chance for an
/// attacker anyway. The anti-spoofing work is done once, properly, by the passive gate
/// before any challenge is asked.
///
/// Three fields tighten it further and all are **off by default**, because each one trades
/// false rejections for a narrower attack surface. Turn them on only where you have measured
/// the cost:
///
/// - ``minReactionMillis`` — fail a challenge satisfied too quickly to be a response to it.
///   Catches a replay, and also catches a user who was already smiling.
/// - ``passiveFloor`` — keep scoring passively during the challenges and fail on any sample
///   below this. Catches a screen that dips as the head turns, and also catches a real face
///   in changing light. Costs a liveness pass on every frame.
/// - ``requireFaceContinuity`` — fail if the tracked face jumps between frames. Catches a
///   subject being swapped, and also catches a fast head turn on a low frame rate.
public struct ActiveLivenessPolicy: Sendable, Equatable {

    public var pool: [ActiveChallenge]
    /// How many challenges one attempt asks for.
    public var challengeCount: Int
    /// Shuffle per attempt, so a recording of one order cannot be replayed against another.
    public var randomize: Bool

    // MARK: The passive gate, run once before any challenge

    /// Mean passive score the gate must reach.
    public var liveThreshold: Float
    /// Well-framed, scorable frames averaged before the gate decides.
    public var passiveSamples: Int

    // MARK: What counts as each challenge being done

    public var yawDegrees: Float
    public var pitchDegrees: Float
    public var smileScore: Float
    /// Eyes count as closed at or below this.
    public var eyesClosedScore: Float
    public var blinkCount: Int
    /// Face width must grow by this fraction for ``ActiveChallenge/moveCloser``.
    public var closerFraction: CGFloat
    /// Frames the condition must hold before a challenge is accepted.
    public var holdFrames: Int

    // MARK: turnTowards

    /// How far off the asked-for bearing a turn may be and still count.
    ///
    /// Generous on purpose. Nobody turns their head along an exact compass bearing, and the
    /// security here comes from the bearing being unguessable rather than from the user
    /// hitting it precisely: a tolerance tight enough to be impressive is one that fails
    /// honest people.
    public var directionToleranceDegrees: Float
    /// Smallest angle between one bearing and the next.
    ///
    /// Without it two consecutive bearings can land a few degrees apart, and the second
    /// passes the moment it is asked because the head is already there.
    public var minBearingSeparationDegrees: Float
    /// Whether the head must come back near centre between directed turns.
    ///
    /// On by default. A sequence of turns with no return is one continuous movement, and a
    /// recording of one long sweep satisfies several bearings on the way past.
    public var returnToCentreBetweenTurns: Bool

    // MARK: Framing, checked while aligning and gating only

    /// Head must be within this of facing the camera before the attempt starts.
    public var alignDegrees: Float
    /// Smallest face, as a fraction of the frame's short side, worth scoring.
    public var minFaceFraction: CGFloat
    /// Lowest image quality worth judging.
    public var minQuality: Float

    // MARK: Budgets

    /// Frames one stage gets before it gives up — the gate, and each challenge separately.
    ///
    /// Counted in frames rather than seconds on purpose: a slow device analyses fewer frames
    /// per second, and a wall clock would quietly give it fewer chances to succeed at exactly
    /// the same task. About ten seconds at fifteen analysed frames a second.
    public var framesPerStage: Int
    /// Wall-clock budget for getting a face framed, reset by a restart.
    public var alignTimeout: TimeInterval
    /// Overall guard on the whole attempt.
    public var sessionTimeout: TimeInterval
    /// Longest the face may be absent before the attempt restarts from the beginning.
    public var maxFaceGap: TimeInterval

    // MARK: Optional strictness, all off by default

    /// Below this, a satisfied challenge fails as a replay. `0` disables the check.
    public var minReaction: TimeInterval
    /// Keep scoring passively during the challenges and fail below this. `0` disables it.
    ///
    /// Enabling it also makes every challenge frame pay for a liveness pass, which lowers the
    /// frame rate and so makes the challenges themselves harder to complete.
    public var passiveFloor: Float
    /// Require the tracked face to overlap frame to frame, so it cannot be swapped mid-attempt.
    ///
    /// It detects a discontinuity, not an identity: it does not prove the person who finished
    /// is the person who started. Pair with recognition for that.
    public var requireFaceContinuity: Bool
    public var minBoxOverlap: CGFloat

    public var policyId: String

    public init(
        pool: [ActiveChallenge] = ActiveChallenge.defaultPool,
        challengeCount: Int = 3,
        randomize: Bool = true,
        liveThreshold: Float = 0.5,
        passiveSamples: Int = 3,
        yawDegrees: Float = 25,
        pitchDegrees: Float = 15,
        smileScore: Float = 0.5,
        eyesClosedScore: Float = 0.3,
        blinkCount: Int = 2,
        closerFraction: CGFloat = 0.15,
        holdFrames: Int = 2,
        directionToleranceDegrees: Float = 42,
        minBearingSeparationDegrees: Float = 80,
        returnToCentreBetweenTurns: Bool = true,
        alignDegrees: Float = 15,
        minFaceFraction: CGFloat = 0.26,
        minQuality: Float = 0.3,
        framesPerStage: Int = 150,
        alignTimeout: TimeInterval = 20,
        sessionTimeout: TimeInterval = 90,
        maxFaceGap: TimeInterval = 1,
        minReaction: TimeInterval = 0,
        passiveFloor: Float = 0,
        requireFaceContinuity: Bool = false,
        minBoxOverlap: CGFloat = 0.25,
        policyId: String = "default"
    ) {
        self.pool = pool
        self.challengeCount = challengeCount
        self.randomize = randomize
        self.liveThreshold = liveThreshold
        self.passiveSamples = passiveSamples
        self.yawDegrees = yawDegrees
        self.pitchDegrees = pitchDegrees
        self.smileScore = smileScore
        self.eyesClosedScore = eyesClosedScore
        self.blinkCount = blinkCount
        self.closerFraction = closerFraction
        self.holdFrames = holdFrames
        self.directionToleranceDegrees = directionToleranceDegrees
        self.minBearingSeparationDegrees = minBearingSeparationDegrees
        self.returnToCentreBetweenTurns = returnToCentreBetweenTurns
        self.alignDegrees = alignDegrees
        self.minFaceFraction = minFaceFraction
        self.minQuality = minQuality
        self.framesPerStage = framesPerStage
        self.alignTimeout = alignTimeout
        self.sessionTimeout = sessionTimeout
        self.maxFaceGap = maxFaceGap
        self.minReaction = minReaction
        self.passiveFloor = passiveFloor
        self.requireFaceContinuity = requireFaceContinuity
        self.minBoxOverlap = minBoxOverlap
        self.policyId = policyId
    }

    public static let maxChallenges = 6

    public static let `default` = ActiveLivenessPolicy()

    /// Two challenges on a shorter budget, for a flow a user repeats often.
    public static let quick = ActiveLivenessPolicy(
        challengeCount: 2,
        framesPerStage: 110,
        policyId: "quick"
    )

    /// For a decision that is expensive to get wrong.
    ///
    /// This is where the optional checks earn their place: four challenges, a higher gate,
    /// continuous passive scoring with a floor, and face continuity. Expect more retries.
    public static let strict = ActiveLivenessPolicy(
        challengeCount: 4,
        liveThreshold: 0.6,
        passiveSamples: 5,
        minReaction: 0.4,
        passiveFloor: 0.25,
        requireFaceContinuity: true,
        policyId: "strict"
    )

    /// Turn towards a bearing the screen draws, three times, each one somewhere new.
    ///
    /// The difference from ``default`` is what an attacker has to prepare in advance. Four
    /// named directions is four recordings; a bearing drawn from a continuous circle is not
    /// a finite set, so the footage has to be produced *after* the prompt appears.
    ///
    /// It also asks less of the user than it looks: one gesture, repeated, with an arrow
    /// saying where. No reading, and nothing that depends on understanding English.
    public static let directed = ActiveLivenessPolicy(
        pool: [.turnTowards],
        challengeCount: 3,
        randomize: false,
        returnToCentreBetweenTurns: true,
        policyId: "directed"
    )

    /// The sequence for one attempt, in the order it will be asked.
    public func buildPlan(using generator: inout some RandomNumberGenerator) -> [ActiveStep] {
        let source = pool.isEmpty ? ActiveChallenge.defaultPool : pool
        let wanted = max(1, min(challengeCount, Self.maxChallenges))

        // A pool of one is a mode, not a shuffle: turnTowards repeats, and the randomness
        // lives in the bearings rather than in the order.
        let ordered: [ActiveChallenge]
        if source.count == 1 {
            ordered = Array(repeating: source[0], count: wanted)
        } else if randomize {
            ordered = source.shuffled(using: &generator)
        } else {
            ordered = source
        }

        var previous = Float.nan
        return ordered.prefix(wanted).map { challenge in
            guard challenge.needsBearing else { return ActiveStep(challenge: challenge) }
            let bearing = nextBearing(after: previous, using: &generator)
            previous = bearing
            return ActiveStep(challenge: challenge, bearingDegrees: bearing)
        }
    }

    public func buildPlan() -> [ActiveStep] {
        var generator = SystemRandomNumberGenerator()
        return buildPlan(using: &generator)
    }

    /// A bearing at least ``minBearingSeparationDegrees`` away from the last one.
    ///
    /// Drawn from the whole circle rather than from a set of directions. Eight compass
    /// points would be easier to draw and easier to describe, and it would also be eight
    /// recordings an attacker can prepare. The continuous circle is the only part of this
    /// that an attacker cannot enumerate ahead of the prompt.
    private func nextBearing(
        after previous: Float,
        using generator: inout some RandomNumberGenerator
    ) -> Float {
        guard !previous.isNaN else { return Float.random(in: 0..<360, using: &generator) }
        let separation = min(max(minBearingSeparationDegrees, 0), 179)
        // Pick inside the arc that excludes the forbidden wedge around the previous
        // bearing, rather than rejection-sampling: one draw, no loop, no worst case.
        let span = max(360 - 2 * separation, 0.001)
        let offset = separation + Float.random(in: 0..<span, using: &generator)
        return (previous + offset).truncatingRemainder(dividingBy: 360)
    }

    /// +1 when the challenge wants a positive yaw, -1 for a negative one.
    internal func yawSign(_ challenge: ActiveChallenge) -> Float {
        challenge == .turnRight ? 1 : -1
    }

    internal func pitchSign(_ challenge: ActiveChallenge) -> Float {
        challenge == .tiltUp ? 1 : -1
    }

    /// Liveness is only scored while the gate is open, unless ``passiveFloor`` is in use.
    internal var scoresDuringChallenges: Bool { passiveFloor > 0 }
}

public enum ActivePhase: Sendable, Equatable {
    /// Nothing started.
    case idle
    /// Waiting for one face, framed well enough to be scored.
    case aligning
    /// Averaging passive scores. No challenge is asked until this clears.
    case scoring
    /// Asking challenges, one at a time.
    case challenging
    case passed
    case failed
}

public enum ChallengeState: Sendable, Equatable {
    case pending
    case active
    case passed
    case failed
}

public enum ActiveLivenessFailure: Sendable, Equatable {
    case none
    /// The passive gate did not clear. The strongest signal here.
    case spoof
    /// A challenge was not completed within its budget.
    case challengeTimeout
    /// A stage ran out of frames, or the whole attempt ran out of time.
    case sessionTimeout
    /// The tracked face jumped — only possible with `requireFaceContinuity`.
    case faceChanged
    /// A challenge was satisfied too quickly — only possible with `minReaction`.
    case implausibleReaction
    case cancelled

    public var name: String {
        switch self {
        case .none: return "NONE"
        case .spoof: return "SPOOF"
        case .challengeTimeout: return "CHALLENGE_TIMEOUT"
        case .sessionTimeout: return "SESSION_TIMEOUT"
        case .faceChanged: return "FACE_CHANGED"
        case .implausibleReaction: return "IMPLAUSIBLE_REACTION"
        case .cancelled: return "CANCELLED"
        }
    }
}

/// What to tell the subject right now. Guidance, not a verdict.
///
/// The order these are checked in is the order a user would fix them in: get into the frame,
/// get the distance right, face the camera, then the light.
public enum ActiveGuidance: Sendable, Equatable {
    case none
    case noFace
    case multipleFaces
    /// Too small a part of the frame to score.
    case tooFar
    /// Running past the edge of the frame, or filling nearly all of it.
    case tooClose
    case offCentre
    case lookStraight
    /// Usually the light.
    case lowQuality
    /// Well framed, and the engine still returned no liveness score.
    case notScorable
    /// A turn or tilt went the opposite way to the one asked for.
    case wrongWay
    /// A directed turn is waiting for the head to come back to the middle.
    case backToCentre
    /// Satisfied, and being confirmed.
    case holdStill

    public var message: String {
        switch self {
        case .none: return ""
        case .noFace: return "Looking for your face"
        case .multipleFaces: return "Only one person in frame, please"
        case .tooFar: return "Move a little closer"
        case .tooClose: return "Move back a little"
        case .offCentre: return "Centre your face in the oval"
        case .lookStraight: return "Look straight at the camera"
        case .lowQuality: return "Find better light"
        case .notScorable: return "Hold still a moment"
        case .wrongWay: return "The other way"
        case .backToCentre: return "Face the camera straight on, then follow the next turn"
        case .holdStill: return "Hold it"
        }
    }

    /// True where the user is being asked to fix their framing rather than follow a prompt.
    public var isFraming: Bool {
        switch self {
        case .tooFar, .tooClose, .offCentre, .lookStraight, .lowQuality, .backToCentre:
            return true
        default: return false
        }
    }
}

/// A snapshot of the attempt, published once per analysed frame.
public struct ActiveLivenessState: Sendable, Equatable {
    public var phase: ActivePhase = .idle
    /// The challenges for this attempt, in order. Revealed one at a time on screen.
    public var plan: [ActiveStep] = []
    public var outcomes: [ChallengeState] = []
    /// Index into ``plan``, or -1 before the first challenge.
    public var currentIndex: Int = -1
    /// How the passive gate is doing.
    public var gate: ChallengeState = .pending
    /// Mean passive score so far, or `nan` before any scorable frame.
    public var passiveScore: Float = .nan
    /// 0...1 across the whole attempt — the gate is the first segment, the challenges share
    /// the rest. One ring that only ever moves forwards reads better than a bar per stage.
    public var progress: Double = 0
    /// 0...1 towards the current challenge on its own.
    public var challengeProgress: Double = 0
    public var guidance: ActiveGuidance = .none
    public var failure: ActiveLivenessFailure = .none
    public var elapsed: TimeInterval = 0
    /// How many times the face was lost badly enough to start over.
    public var restarts: Int = 0
    /// Half-width of the arc a directed turn will accept, in degrees, or `nan`.
    ///
    /// Published so the UI can draw the range the engine will actually accept rather than
    /// a mark at the exact bearing. A target drawn tighter than the check is a target that
    /// tells the user they missed when they did not.
    public var bearingToleranceDegrees: Float = .nan
    /// Upright analysis-frame size for the last submitted image. The overlay maps
    /// ``FaceOvalGuide/rect(width:height:)`` from this space onto the preview.
    public var frameWidth: Int = 0
    public var frameHeight: Int = 0

    public init() {}

    public var current: ActiveStep? {
        plan.indices.contains(currentIndex) ? plan[currentIndex] : nil
    }

    /// The bearing the UI should draw an arrow at, or `nan` when this step has none.
    public var bearingDegrees: Float { current?.bearingDegrees ?? .nan }

    public var isFinished: Bool { phase == .passed || phase == .failed }
    public var isRunning: Bool { phase != .idle && !isFinished }
    public var completedCount: Int { outcomes.filter { $0 == .passed }.count }
}

/// What one attempt came to.
///
/// ``passed`` is true only when the passive gate cleared **and** every challenge completed.
/// Reporting a challenge sequence alone as proof of liveness is the mistake this type is
/// shaped to prevent.
public struct ActiveLivenessResult: Sendable {
    public let passed: Bool
    public let failure: ActiveLivenessFailure
    public let plan: [ActiveStep]
    public let outcomes: [ChallengeState]
    /// The gate's mean score, or `nan` when it never produced one.
    public let passiveScore: Float
    /// Frames the gate averaged.
    public let passiveSamples: Int
    public let passivePassed: Bool
    /// Lowest passive sample seen, or `nan`. Only meaningful with `passiveFloor` enabled.
    public let passiveLowest: Float
    /// Seconds from the challenge being asked to it being satisfied, per challenge. -1 for
    /// one that was never completed.
    public let reactions: [TimeInterval]
    public let duration: TimeInterval
    public let restarts: Int
    public let policyId: String
    public let report: CallReport

    /// The step that ended the attempt, when one did.
    public var failedStep: ActiveStep? {
        guard let index = outcomes.firstIndex(of: .failed), plan.indices.contains(index) else {
            return nil
        }
        return plan[index]
    }

    /// A sentence for a human.
    public var summary: String {
        if passed {
            return "Live · \(plan.count) challenges · gate \(passiveScore.formatScore())"
        }
        switch failure {
        case .spoof:
            return "Not live · the anti-spoofing gate scored \(passiveScore.formatScore())"
        case .implausibleReaction:
            return "Not live · a challenge was answered before it could be read"
        case .faceChanged:
            return "Stopped · the face changed mid-attempt"
        case .challengeTimeout:
            return "Stopped · \(failedStep?.instruction ?? "a challenge") was not completed"
        case .sessionTimeout:
            return "Stopped · took too long"
        case .cancelled:
            return "Cancelled"
        default:
            return "Not completed"
        }
    }
}
