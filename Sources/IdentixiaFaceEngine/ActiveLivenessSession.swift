import Combine
import CoreGraphics
import Foundation

/// One active-liveness attempt: ask the subject to do things, and watch whether they do.
///
/// Drive it from a camera handler — one ``submit(_:)`` per frame — and observe ``state``.
///
/// ```swift
/// let session = ActiveLivenessSession(policy: .default)
/// session.start()
///
/// camera.setHandler { frame in session.submit(frame.image) }
///
/// // in SwiftUI
/// @StateObject private var session = ActiveLivenessSession()
/// Text(session.state.current?.instruction ?? session.state.guidance.message)
/// ```
///
/// ### The three stages
///
/// 1. **Align** — wait for exactly one face, framed well enough to score.
/// 2. **Gate** — average ``ActiveLivenessPolicy/passiveSamples`` passive scores. Below
///    ``ActiveLivenessPolicy/liveThreshold`` the attempt ends here and **no challenge is ever
///    asked**. A printed photo or a replayed video should not get to perform actions.
/// 3. **Challenges** — one at a time, in a shuffled order, each with its own frame budget.
///
/// The anti-spoofing work happens at stage two, deliberately. Stage three asks "is a person
/// responding", which is a different question, and treating the answer to it as proof of
/// liveness is the mistake this class is shaped to prevent — hence the gate standing in front.
///
/// ### What does *not* fail an attempt
///
/// Losing the face, bad framing, turning the wrong way and a slow device are all recoverable.
/// Losing the face long enough starts the attempt over from stage one — gate included — so no
/// attempt can be half-completed by one face and finished by another, and the user simply
/// tries again instead of reading a failure they cannot act on. Framing is checked while
/// aligning and gating, and deliberately **not** during the challenges: turning your head
/// moves your face off centre, and a session that blocked on that could never complete a turn.
///
/// Three stricter checks are available and all are off by default. See
/// ``ActiveLivenessPolicy``.
///
/// Drive it from one capture queue and read ``state`` from the main thread.
public final class ActiveLivenessSession: ObservableObject {

    /// The latest snapshot, published on the main thread for SwiftUI.
    ///
    /// Frames arrive on the capture queue, and `@Published` written from there would be a
    /// background mutation of UI state. So the machine keeps its own copy and hands a
    /// snapshot to the main queue; ``submit(_:)`` also returns it, for a caller that wants
    /// the answer on the thread it asked from.
    @Published public private(set) var state = ActiveLivenessState()

    /// The same value as a publisher.
    ///
    /// `@Published private(set)` makes `$state` unreachable from outside the type — the
    /// projected value takes the setter's visibility — so anything observing this from
    /// another module needs this instead. Same shape as `IdentixiaFaceSdk.statusPublisher`.
    public var statePublisher: AnyPublisher<ActiveLivenessState, Never> {
        $state.eraseToAnyPublisher()
    }

    private let policy: ActiveLivenessPolicy
    // Not a CallRecorder: that times a block, and this machine is driven a frame at a
    // time rather than a call at a time. Each stage records its own wall clock, and the
    // detect passes are accumulated across every frame of the attempt.
    private var steps: [CallStep] = []
    private var detectSeconds: TimeInterval = 0
    private var detectFrames = 0
    private var gateStartedAt: TimeInterval = 0

    private var plan: [ActiveStep] = []
    private var awaitingCentre = false
    private var outcomes: [ChallengeState] = []
    private var reactions: [TimeInterval] = []

    private var phase = ActivePhase.idle
    private var index = -1
    private var gate = ChallengeState.pending
    private var failure = ActiveLivenessFailure.none
    private var guidance = ActiveGuidance.none
    private var restarts = 0
    private var frameWidth = 0
    private var frameHeight = 0
    /// Preview (overlay) size — oval is drawn here; framing maps the face into it.
    private var previewWidth = 0
    private var previewHeight = 0

    private var startedAt: TimeInterval = 0
    private var finishedAt: TimeInterval = 0
    private var alignStartedAt: TimeInterval = 0
    private var challengeAskedAt: TimeInterval = 0
    private var lastFaceAt: TimeInterval = 0

    // The gate.
    private var passiveSum: Float = 0
    private var passiveCount = 0
    private var passiveScore: Float = .nan
    private var passiveLowest: Float = .nan
    private var framesOnGate = 0

    // Current challenge.
    private var framesOnChallenge = 0
    private var holdFrames = 0
    private var challengeProgress: Double = 0
    private var blinks = 0
    private var eyesWereClosed = false
    private var baselineWidth: CGFloat = 0

    private var lastBounds: CGRect?
    private var computed: ActiveLivenessResult?

    /// Align needs framing only. Liveness on every align frame is what burned SE-class
    /// devices into FrontBoard watchdogs (~9s SIGKILL).
    private let alignOptions: DetectOptions
    /// Passive gate — the only phase that must score anti-spoofing every analysed frame.
    private let gateOptions: DetectOptions
    private let challengeOptions: DetectOptions

    private var lastPublishedAt: TimeInterval = 0
    private var lastPublishedKey = ""
    private var lastDetectAt: TimeInterval = 0
    /// Latest snapshot waiting for a coalesced UI flush (so the ring never stalls mid-move).
    private var pendingPublish: ActiveLivenessState?
    private var flushScheduled = false

    public init(policy: ActiveLivenessPolicy = .default) {
        self.policy = policy
        // Align is framing only. Quality/liveness here is what burned SE-class devices.
        alignOptions = DetectOptions(
            wantLiveness: false,
            wantQuality: false,
            wantPose: true,
            wantExpression: false
        )
        gateOptions = DetectOptions(
            wantLiveness: true,
            wantQuality: true,
            wantPose: true,
            wantExpression: true
        )
        challengeOptions = DetectOptions(
            wantLiveness: policy.scoresDuringChallenges,
            wantQuality: false,
            wantPose: true,
            wantExpression: true
        )
    }

    /// Begins an attempt. Safe to call again to restart from scratch.
    public func start() {
        plan = policy.buildPlan()
        outcomes = Array(repeating: .pending, count: plan.count)
        reactions = Array(repeating: -1, count: plan.count)
        phase = plan.isEmpty ? .failed : .aligning
        failure = .none
        guidance = .noFace
        restarts = 0
        startedAt = now()
        finishedAt = 0
        lastFaceAt = startedAt
        passiveLowest = .nan
        computed = nil
        // A fresh recorder per attempt. Reusing one would hand the second attempt a report
        // containing the first attempt's steps, which is worse than no report at all.
        steps = []
        detectSeconds = 0
        detectFrames = 0
        gateStartedAt = 0
        pendingPublish = nil
        flushScheduled = false
        lastPublishedAt = 0
        lastPublishedKey = ""
        lastDetectAt = 0
        resetAttempt()
        publish()
    }

    /// Ends the attempt as ``ActiveLivenessFailure/cancelled``.
    ///
    /// A no-op from ``ActivePhase/idle`` and from a finished attempt, so a screen that calls
    /// it on disappear does not manufacture a cancelled result for a session that never ran.
    public func cancel() {
        guard phase == .aligning || phase == .scoring || phase == .challenging else { return }
        _ = finish(.failed, .cancelled)
    }

    /// Feeds one camera frame. Blocking, because a capture callback cannot await.
    ///
    /// Returns the state after this frame, which is also published on ``state``.
    @discardableResult
    /// Preview size in points (the camera overlay). Call when the overlay is laid out so
    /// framing uses the same oval the UI draws.
    public func setPreviewSize(width: Int, height: Int) {
        if width > 0, height > 0 {
            previewWidth = width
            previewHeight = height
        }
    }

    public func submit(_ image: FaceImage) -> ActiveLivenessState {
        guard phase == .aligning || phase == .scoring || phase == .challenging else {
            return snapshot()
        }

        frameWidth = image.width
        frameHeight = image.height

        let at = now()
        if at - startedAt > policy.sessionTimeout {
            return finish(.failed, .sessionTimeout)
        }
        if phase == .aligning, at - alignStartedAt > policy.alignTimeout {
            return finish(.failed, .sessionTimeout)
        }

        let options: DetectOptions
        let minGap: TimeInterval
        switch phase {
        case .aligning:
            options = alignOptions
            minGap = 0.08
        case .scoring:
            options = gateOptions
            // Passive gate is expensive; a few well-spaced samples beat a thermal runaway.
            minGap = 0.22
        case .challenging:
            options = challengeOptions
            minGap = policy.scoresDuringChallenges ? 0.16 : 0.08
        default:
            return snapshot()
        }
        if at - lastDetectAt < minGap {
            return snapshot()
        }
        lastDetectAt = at

        let began = ProcessInfo.processInfo.systemUptime
        let faces = (try? FaceDetector.detectBlocking(image, options: options)) ?? []
        detectSeconds += ProcessInfo.processInfo.systemUptime - began
        detectFrames += 1

        if faces.isEmpty {
            guidance = .noFace
            holdFrames = 0
            // A dropped frame is not a lost face; a second of nothing is. Aligning has
            // nothing to lose yet, so it simply waits.
            if phase != .aligning, at - lastFaceAt > policy.maxFaceGap {
                return restart()
            }
            return publish()
        }
        lastFaceAt = at

        if faces.count > 1 {
            guidance = .multipleFaces
            holdFrames = 0
            return publish()
        }
        let face = faces[0]

        if policy.requireFaceContinuity, !isContinuous(face.bounds) {
            return finish(.failed, .faceChanged)
        }
        lastBounds = face.bounds

        if policy.scoresDuringChallenges, !face.livenessScore.isNaN {
            passiveLowest = passiveLowest.isNaN
                ? face.livenessScore
                : min(passiveLowest, face.livenessScore)
            if phase == .challenging, passiveLowest < policy.passiveFloor {
                record("passiveFloor", at - gateStartedAt, "dipped to \(passiveLowest.formatScore())", ok: false)
                return finish(.failed, .spoof)
            }
        }

        switch phase {
        case .aligning: return onAligning(face, image: image, at: at)
        case .scoring: return onScoring(face, image: image, at: at)
        case .challenging: return onChallenging(face, at: at)
        default: return publish()
        }
    }

    /// The finished attempt. Call after ``state`` reports `isFinished`.
    ///
    /// Built once and cached: a SwiftUI view that re-renders will call this more than once,
    /// and a ``CallReport`` that grew a step each time it was read would be useless as an
    /// audit record.
    public func result() -> ActiveLivenessResult {
        if let computed { return computed }

        let passivePassed = gate == .passed
        let allDone = !outcomes.isEmpty && outcomes.allSatisfy { $0 == .passed }

        // The detect passes, as one line. It is the only number here that is engine time
        // rather than human time, and keeping the two apart is the point of the report: an
        // attempt that took twelve seconds of which forty milliseconds were the engine is a
        // slow user, not a slow device.
        let detectMs = detectSeconds * 1000
        let perFrame = detectFrames == 0 ? 0 : detectMs / Double(detectFrames)
        steps.append(
            CallStep(
                name: "detect",
                ms: detectMs,
                detail: "\(detectFrames) frames, \(perFrame.formatMillis()) each",
                ok: detectFrames > 0
            )
        )

        let passed = phase == .passed && allDone && passivePassed
        let built = ActiveLivenessResult(
            passed: passed,
            failure: failure,
            plan: plan,
            outcomes: outcomes,
            passiveScore: passiveScore,
            passiveSamples: passiveCount,
            passivePassed: passivePassed,
            passiveLowest: passiveLowest,
            reactions: reactions,
            duration: (finishedAt > 0 ? finishedAt : now()) - startedAt,
            restarts: restarts,
            policyId: policy.policyId,
            report: CallReport(
                function: "activeLiveness",
                steps: steps,
                headline: passed
                    ? "Live, \(plan.count) challenges, gate \(passiveScore.formatScore())"
                    : "Not live, stopped by \(failure.name)",
                success: passed
            )
        )
        computed = built
        return built
    }

    // MARK: - Stages

    private func onAligning(
        _ face: FaceObservation,
        image: FaceImage,
        at: TimeInterval
    ) -> ActiveLivenessState {
        let framing = framingGuidance(face, width: image.width, height: image.height)
        guidance = framing
        if framing != .none { return publish() }

        record("align", at - alignStartedAt, "one face, framed and square to the camera")
        phase = .scoring
        gate = .active
        gateStartedAt = at
        framesOnGate = 0
        // Align runs without liveness (watchdog). The next submit uses gateOptions.
        return publish()
    }

    /// The anti-spoofing gate: average a few well-framed frames, then decide once.
    private func onScoring(
        _ face: FaceObservation,
        image: FaceImage,
        at: TimeInterval
    ) -> ActiveLivenessState {
        framesOnGate += 1

        let framing = framingGuidance(face, width: image.width, height: image.height)
        if framing != .none {
            // Say what is wrong rather than counting an unusable frame towards the verdict.
            guidance = framing
            return framesOnGate >= policy.framesPerStage
                ? finish(.failed, .sessionTimeout)
                : publish()
        }

        if face.livenessScore.isNaN {
            guidance = .notScorable
            if framesOnGate >= policy.framesPerStage {
                gate = .failed
                return finish(.failed, .spoof)
            }
            return publish()
        }

        guidance = .none
        passiveSum += face.livenessScore
        passiveCount += 1
        passiveScore = passiveSum / Float(passiveCount)
        passiveLowest = passiveLowest.isNaN
            ? face.livenessScore
            : min(passiveLowest, face.livenessScore)

        if passiveCount < max(policy.passiveSamples, 1) { return publish() }

        if passiveScore >= policy.liveThreshold {
            gate = .passed
            record(
                "gate",
                at - gateStartedAt,
                "\(passiveScore.formatScore()) over \(passiveCount) frames, "
                    + "threshold \(policy.liveThreshold.formatScore())"
            )
            phase = .challenging
            return ask(0, face: face, at: at)
        } else {
            gate = .failed
            record(
                "gate",
                at - gateStartedAt,
                "\(passiveScore.formatScore()) under \(policy.liveThreshold.formatScore())",
                ok: false
            )
            return finish(.failed, .spoof)
        }
    }

    /// One challenge frame.
    ///
    /// Framing is **not** checked here. Every challenge in the pool moves the face — turning
    /// takes it off centre, tilting shrinks the box — so a framing gate at this point would
    /// block exactly the movement it is waiting for.
    private func onChallenging(_ face: FaceObservation, at: TimeInterval) -> ActiveLivenessState {
        guard plan.indices.contains(index) else { return publish() }
        let step = plan[index]
        framesOnChallenge += 1

        // A sequence of turns with no return between them is one continuous movement, and
        // one long sweep satisfies several bearings on the way past. So the next target is
        // not armed until the head has come back.
        if awaitingCentre {
            guard isNearCentre(face) else {
                guidance = .backToCentre
                challengeProgress = 0
                holdFrames = 0
                if framesOnChallenge >= policy.framesPerStage {
                    outcomes[index] = .failed
                    record(
                        "challenge \(step.key)",
                        at - challengeAskedAt,
                        "head never returned to the middle",
                        ok: false
                    )
                    return finish(.failed, .challengeTimeout)
                }
                return publish()
            }
            awaitingCentre = false
            // The clock starts when the target is really asked for, not when the previous
            // turn ended, or the time spent coming back counts against the user.
            challengeAskedAt = at
        }

        let verdict = evaluate(step, face)
        challengeProgress = min(max(verdict.progress, 0), 1)
        guidance = verdict.wrongWay ? .wrongWay : .none

        if verdict.satisfied {
            holdFrames += 1
            if holdFrames >= max(policy.holdFrames, 1) { return complete(step, at: at) }
            guidance = .holdStill
            return publish()
        }

        holdFrames = 0
        if framesOnChallenge >= policy.framesPerStage {
            outcomes[index] = .failed
            record(
                "challenge \(step.key)",
                at - challengeAskedAt,
                "not completed within \(policy.framesPerStage) frames",
                ok: false
            )
            return finish(.failed, .challengeTimeout)
        }
        return publish()
    }

    private func complete(_ step: ActiveStep, at: TimeInterval) -> ActiveLivenessState {
        let reaction = at - challengeAskedAt

        if policy.minReaction > 0, reaction < policy.minReaction {
            outcomes[index] = .failed
            record(
                "challenge \(step.key)",
                reaction,
                "satisfied in \(Int(reaction * 1000))ms, under the "
                    + "\(Int(policy.minReaction * 1000))ms floor",
                ok: false
            )
            return finish(.failed, .implausibleReaction)
        }

        outcomes[index] = .passed
        reactions[index] = reaction
        record("challenge \(step.key)", reaction, "completed in \(framesOnChallenge) frames")

        if index + 1 < plan.count {
            // The next directed target is not armed until the head comes back to the
            // middle, so a single long sweep cannot satisfy two bearings on the way past.
            return ask(
                index + 1,
                face: nil,
                at: at,
                holdForCentre: policy.returnToCentreBetweenTurns
                    && plan[index + 1].challenge.needsBearing
            )
        }
        return finish(.passed, .none)
    }

    private func ask(
        _ next: Int,
        face: FaceObservation?,
        at: TimeInterval,
        holdForCentre: Bool = false
    ) -> ActiveLivenessState {
        index = next
        phase = .challenging
        outcomes[next] = .active
        challengeAskedAt = at
        resetChallenge()
        awaitingCentre = holdForCentre
        // "Move closer" measures against the face size it starts from.
        if plan[next].challenge == .moveCloser, let face {
            baselineWidth = face.bounds.width
        }
        guidance = holdForCentre ? .backToCentre : .none
        return publish()
    }

    /// Everything the attempt achieved, back to stage one, with the same plan.
    ///
    /// The gate goes with it. A half-finished attempt must not be completed by a different
    /// face, and the cheapest way to guarantee that is to make the face prove itself again.
    private func restart() -> ActiveLivenessState {
        restarts += 1
        phase = .aligning
        guidance = .noFace
        lastFaceAt = now()
        lastBounds = nil
        // Zero is honest here: a restart is an event, not work the engine did.
        record("restart", 0, "face lost, starting over (restart \(restarts))")
        resetAttempt()
        return publish()
    }

    @discardableResult
    private func finish(
        _ end: ActivePhase,
        _ why: ActiveLivenessFailure
    ) -> ActiveLivenessState {
        if end == .failed {
            if gate == .active { gate = .failed }
            if outcomes.indices.contains(index), outcomes[index] != .passed {
                outcomes[index] = .failed
            }
        } else {
            gate = .passed
            outcomes = outcomes.map { _ in .passed }
            challengeProgress = 1
        }
        phase = end
        failure = why
        guidance = .none
        finishedAt = now()
        return publish()
    }

    // MARK: - Evaluation

    private struct Verdict {
        let satisfied: Bool
        let progress: Double
        var wrongWay = false
    }

    private func evaluate(_ step: ActiveStep, _ face: FaceObservation) -> Verdict {
        switch step.challenge {
        case .blink:
            return blink(face)
        case .smile:
            return ratio(face.expression.smile, policy.smileScore)
        case .turnLeft, .turnRight:
            return angle(face.pose.yaw, policy.yawDegrees, policy.yawSign(step.challenge))
        case .tiltUp, .tiltDown:
            return angle(face.pose.pitch, policy.pitchDegrees, policy.pitchSign(step.challenge))
        case .moveCloser:
            return closer(face)
        case .turnTowards:
            return towards(step.bearingDegrees, face)
        }
    }

    /// A turn towards an arbitrary bearing.
    ///
    /// Pose is two numbers with different ranges, because a comfortable yaw is wider than a
    /// comfortable pitch, so both are normalised against their own threshold first. After
    /// that the head is a point on a unit disc and the question is simply how far it has
    /// travelled along the asked-for direction.
    ///
    /// Progress is the projection onto that direction, not the distance from centre.
    /// Turning hard the wrong way must not look like progress, and with a projection it
    /// cannot: the dot product goes negative.
    private func towards(_ bearingDegrees: Float, _ face: FaceObservation) -> Verdict {
        let yaw = face.pose.yaw
        let pitch = face.pose.pitch
        guard !bearingDegrees.isNaN, !yaw.isNaN, !pitch.isNaN else {
            return Verdict(satisfied: false, progress: challengeProgress)
        }

        let radians = Double(bearingDegrees) * .pi / 180
        // Bearing is clockwise from up, as the subject sees it: +yaw is their right and
        // +pitch is up, so the target vector is (sin, cos) in that order.
        let targetX = Float(sin(radians))
        let targetY = Float(cos(radians))

        let x = yaw / max(policy.yawDegrees, 1)
        let y = pitch / max(policy.pitchDegrees, 1)
        let along = x * targetX + y * targetY
        let magnitude = (x * x + y * y).squareRoot()

        // Off-axis far enough to be a different direction: nudge rather than count it.
        let tolerance = Float(cos(Double(policy.directionToleranceDegrees) * .pi / 180))
        let onTarget = magnitude <= 0.001 || along / magnitude >= tolerance
        if !onTarget, magnitude >= Self.wrongWayFraction {
            return Verdict(satisfied: false, progress: 0, wrongWay: true)
        }

        return Verdict(satisfied: onTarget && along >= 1, progress: Double(max(0, along)))
    }

    /// True once the head is back near the middle, for the gap between directed turns.
    private func isNearCentre(_ face: FaceObservation) -> Bool {
        let yaw = face.pose.yaw
        let pitch = face.pose.pitch
        guard !yaw.isNaN, !pitch.isNaN else { return true }
        let x = yaw / max(policy.yawDegrees, 1)
        let y = pitch / max(policy.pitchDegrees, 1)
        return (x * x + y * y).squareRoot() <= Self.centreFraction
    }

    private func ratio(_ value: Float, _ threshold: Float) -> Verdict {
        guard !value.isNaN else { return Verdict(satisfied: false, progress: challengeProgress) }
        let target = max(threshold, 0.01)
        return Verdict(satisfied: value >= threshold, progress: Double(value / target))
    }

    /// A head turn or tilt.
    ///
    /// Going well past the threshold the *other* way earns a nudge rather than a failure. A
    /// user who mirrors the instruction has misunderstood it, not faked it.
    private func angle(_ value: Float, _ threshold: Float, _ sign: Float) -> Verdict {
        guard !value.isNaN else { return Verdict(satisfied: false, progress: challengeProgress) }
        let target = max(threshold, 1)
        let towards = value * sign
        if towards <= 0, abs(value) >= target * Self.wrongWayFraction {
            return Verdict(satisfied: false, progress: 0, wrongWay: true)
        }
        return Verdict(satisfied: towards >= target, progress: Double(max(0, towards / target)))
    }

    /// A blink is eyes closing and opening again, ``ActiveLivenessPolicy/blinkCount`` times.
    ///
    /// Counting transitions rather than sampling "eyes closed" matters: a still photograph of
    /// someone with their eyes shut reads as closed on every frame forever, and would satisfy
    /// any check that only looks at the current value. The gap between the closed and open
    /// thresholds is hysteresis — without it, a score hovering on the line counts a blink
    /// every other frame.
    private func blink(_ face: FaceObservation) -> Verdict {
        let open = face.expression.eyesOpen
        if !open.isNaN {
            if open <= policy.eyesClosedScore {
                eyesWereClosed = true
            } else if eyesWereClosed, open >= policy.eyesClosedScore + Self.blinkHysteresis {
                eyesWereClosed = false
                blinks += 1
            }
        }
        let target = max(policy.blinkCount, 1)
        return Verdict(satisfied: blinks >= target, progress: Double(blinks) / Double(target))
    }

    private func closer(_ face: FaceObservation) -> Verdict {
        let width = face.bounds.width
        guard width > 0 else { return Verdict(satisfied: false, progress: challengeProgress) }
        if baselineWidth <= 0 {
            baselineWidth = width
            return Verdict(satisfied: false, progress: 0)
        }
        let growth = width / baselineWidth - 1
        let target = max(policy.closerFraction, 0.01)
        return Verdict(satisfied: growth >= target, progress: Double(max(0, growth / target)))
    }

    // MARK: - Framing

    /// Whether this face can be judged at all, and if not, what the user should change.
    ///
    /// The order is the order a user would fix things in: get into the frame, get the
    /// distance right, face the camera, then the light.
    private func framingGuidance(
        _ face: FaceObservation,
        width: Int,
        height: Int
    ) -> ActiveGuidance {
        if width > 0, height > 0 {
            let bounds = face.bounds
            let w = CGFloat(width)
            let h = CGFloat(height)
            let shortSide = min(w, h)
            let margin = shortSide * Self.edgeMarginFraction
            let cropped = bounds.minX < -margin || bounds.minY < -margin
                || bounds.maxX > w + margin || bounds.maxY > h + margin
            if cropped { return .tooClose }

            // Oval in preview space (same as the drawn guide). Face mapped into that space.
            let oval: CGRect
            let faceInView: CGRect
            if previewWidth > 0, previewHeight > 0 {
                let view = CGSize(width: previewWidth, height: previewHeight)
                oval = FaceOvalGuide.rect(width: view.width, height: view.height)
                faceInView = FaceOvalGuide.mapFrameToView(
                    bounds,
                    frameSize: CGSize(width: w, height: h),
                    viewSize: view
                )
            } else {
                oval = FaceOvalGuide.rect(width: w, height: h)
                faceInView = bounds
            }

            switch FaceOvalGuide.judge(face: faceInView, oval: oval) {
            case .tooClose: return .tooClose
            case .tooFar: return .tooFar
            case .outside: return .offCentre
            case .ok: break
            }
        }

        if !isSquareToCamera(face) { return .lookStraight }

        if !face.qualityScore.isNaN, face.qualityScore < policy.minQuality { return .lowQuality }
        return .none
    }

    private func isSquareToCamera(_ face: FaceObservation) -> Bool {
        let limit = max(policy.alignDegrees, 1)
        func within(_ v: Float) -> Bool { v.isNaN || abs(v) <= limit }
        return within(face.pose.yaw) && within(face.pose.pitch) && within(face.pose.roll)
    }

    /// Box overlap between consecutive frames. Detects a swap, not an identity.
    private func isContinuous(_ bounds: CGRect) -> Bool {
        guard let previous = lastBounds else { return true }
        let overlap = previous.intersection(bounds)
        guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { return false }
        let overlapArea = overlap.width * overlap.height
        let union = previous.width * previous.height + bounds.width * bounds.height - overlapArea
        guard union > 0 else { return false }
        return overlapArea / union >= policy.minBoxOverlap
    }

    // MARK: - State

    /// Back to stage one: no gate samples, no passed challenges, the align clock running.
    private func resetAttempt() {
        outcomes = outcomes.map { _ in .pending }
        reactions = reactions.map { _ in -1 }
        gate = .pending
        index = -1
        passiveSum = 0
        passiveCount = 0
        passiveScore = .nan
        framesOnGate = 0
        gateStartedAt = 0
        alignStartedAt = now()
        resetChallenge()
    }

    private func resetChallenge() {
        challengeProgress = 0
        awaitingCentre = false
        framesOnChallenge = 0
        holdFrames = 0
        blinks = 0
        eyesWereClosed = false
        baselineWidth = 0
    }

    /// One ring for the whole attempt: the gate is the first segment, the challenges share
    /// the rest. A single bar that only moves forwards is easier to read mid-movement than
    /// one bar per stage, and it makes the gate visible as work rather than as a pause.
    private func ringProgress() -> Double {
        let segments = Double(plan.count + 1)
        guard segments > 0 else { return 0 }
        switch phase {
        case .passed:
            return 1
        case .idle, .aligning:
            return 0
        case .scoring:
            let wanted = Double(max(policy.passiveSamples, 1))
            return min(max(Double(passiveCount) / wanted / segments, 0), 1 / segments)
        default:
            let base = (1 + Double(outcomes.filter { $0 == .passed }.count)) / segments
            return min(max(base + challengeProgress / segments, base), 1)
        }
    }

    private func snapshot() -> ActiveLivenessState {
        var next = ActiveLivenessState()
        next.phase = phase
        next.plan = plan
        next.outcomes = outcomes
        next.currentIndex = index
        next.gate = gate
        next.passiveScore = passiveScore
        next.progress = ringProgress()
        next.challengeProgress = challengeProgress
        next.guidance = guidance
        next.failure = failure
        next.elapsed = (finishedAt > 0 ? finishedAt : now()) - startedAt
        next.restarts = restarts
        next.bearingToleranceDegrees =
            plan.indices.contains(index) && plan[index].challenge.needsBearing
                ? policy.directionToleranceDegrees
                : .nan
        next.frameWidth = frameWidth
        next.frameHeight = frameHeight
        return next
    }

    @discardableResult
    private func publish() -> ActiveLivenessState {
        let next = snapshot()
        let key = publishKey(next)
        let at = now()
        pendingPublish = next

        // Phase / guidance / ~4% progress buckets are significant. Raw per-frame progress
        // still must not hit SwiftUI at camera rate (SE scene-update watchdog), but the
        // ring has to advance with the subject — so deferrals always flush the latest.
        let significant = key != lastPublishedKey
        let minGap: TimeInterval = significant ? 0.05 : 0.14
        if at - lastPublishedAt < minGap {
            schedulePublishFlush(after: minGap - (at - lastPublishedAt))
            return next
        }
        flushPublish(next, key: key, at: at)
        return next
    }

    private func schedulePublishFlush(after delay: TimeInterval) {
        guard !flushScheduled else { return }
        flushScheduled = true
        let wait = max(delay, 0.01)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            guard let pending = self.pendingPublish else { return }
            let at = self.now()
            let key = self.publishKey(pending)
            if at - self.lastPublishedAt < 0.045 {
                self.schedulePublishFlush(after: 0.045 - (at - self.lastPublishedAt))
                return
            }
            self.flushPublish(pending, key: key, at: at)
        }
    }

    private func flushPublish(_ next: ActiveLivenessState, key: String, at: TimeInterval) {
        pendingPublish = nil
        lastPublishedKey = key
        lastPublishedAt = at
        if Thread.isMainThread {
            state = next
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Prefer a newer pending snapshot if one landed while hopping to main.
                let delivered = self.pendingPublish ?? next
                self.pendingPublish = nil
                self.lastPublishedKey = self.publishKey(delivered)
                self.state = delivered
            }
        }
    }

    /// Phase / guidance / gate, plus coarse progress so the ring moves with the subject.
    private func publishKey(_ next: ActiveLivenessState) -> String {
        let outcomes = next.outcomes.map { String(describing: $0) }.joined(separator: ",")
        let progressBucket = Int((next.progress * 25).rounded())
        return "\(next.phase)|\(next.guidance)|\(next.gate)|\(next.currentIndex)|\(next.failure)|"
            + "\(outcomes)|\(progressBucket)"
    }

    /// One stage of the attempt, with how long it actually took.
    private func record(_ name: String, _ seconds: TimeInterval, _ detail: String, ok: Bool = true) {
        steps.append(CallStep(name: name, ms: max(seconds, 0) * 1000, detail: detail, ok: ok))
    }

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: - Constants

    /// Eyes count as open again this far above the closed threshold.
    private static let blinkHysteresis: Float = 0.2
    /// Turning this far past the threshold the wrong way earns a nudge.
    private static let wrongWayFraction: Float = 0.6
    /// How far outside the frame a face box may sit before it counts as cropped.
    private static let edgeMarginFraction: CGFloat = 0.02
    /// How near the middle the head must come back between directed turns, as a fraction
    /// of the turn threshold. Deliberately not zero: asking someone to return to dead
    /// centre is asking them to fail.
    private static let centreFraction: Float = 0.45
}
