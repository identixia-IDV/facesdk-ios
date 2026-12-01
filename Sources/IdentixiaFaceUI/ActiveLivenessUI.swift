import IdentixiaFaceEngine
import SwiftUI

/// The oval, the ring and the halo an active-liveness attempt is driven by.
///
/// Put it over a ``CameraSurface`` with `reticle: .none` — this draws its own cut-out,
/// because the ring has to sit exactly on the oval's edge and a separate reticle would
/// disagree with it by a point or two at every size.
///
/// The ring shows the attempt as a whole, not the current challenge: the anti-spoofing gate
/// is the first segment and the challenges share the rest. One bar that only moves forwards
/// is far easier to read mid-movement than a bar that resets at every step, and it makes the
/// gate visible as work rather than as a pause before anything happens.
public struct ActiveLivenessOverlay: View {
    @Environment(\.faceTheme) private var theme
    private let state: ActiveLivenessState
    /// True when the preview is mirrored, as a front camera is.
    ///
    /// Bearings are in the subject's own frame: their right, not the screen's. A mirrored
    /// preview already matches that, so the vector passes straight through; an unmirrored
    /// one is a reflection and the horizontal component flips. Getting this wrong points
    /// every arrow the wrong way and is invisible until someone switches camera.
    private let mirrored: Bool
    private let onPreviewSize: ((CGSize) -> Void)?
    @State private var haloing = false
    @State private var chasing = false

    private static let ringInset: CGFloat = 14
    private static let ringWidth: CGFloat = 7
    /// How far outside the progress ring the target band sits, so the two never collide.
    private static let targetGap: CGFloat = 13
    /// The target band's stroke. Deliberately heavier than the progress ring.
    private static let targetWidth: CGFloat = 11

    public init(
        state: ActiveLivenessState,
        mirrored: Bool = true,
        onPreviewSize: ((CGSize) -> Void)? = nil
    ) {
        self.state = state
        self.mirrored = mirrored
        self.onPreviewSize = onPreviewSize
    }

    public var body: some View {
        GeometryReader { geo in
            // Original preview oval size — session maps the face into this same space.
            let oval = faceOvalRect(in: geo.size)
            let ring = oval.insetBy(dx: -Self.ringInset, dy: -Self.ringInset)
            let accent = accentColour
            let track = Color.white.opacity(0.18)
            let progress = min(max(state.progress, 0), 1)
            let segments = max(state.plan.count + 1, 1)

            ZStack {
                Color.black.opacity(0.52)
                    .reverseMask {
                        Ellipse()
                            .frame(width: oval.width, height: oval.height)
                            .position(x: oval.midX, y: oval.midY)
                    }

                // The halo, outside everything, so it reads as light rather than as
                // another ring.
                if state.isRunning {
                    Ellipse()
                        .strokeBorder(accent.opacity(haloing ? 0 : 0.22), lineWidth: 6)
                        .frame(
                            width: ring.width + (haloing ? 52 : 0),
                            height: ring.height + (haloing ? 52 : 0)
                        )
                        .position(x: ring.midX, y: ring.midY)
                        .animation(
                            .easeInOut(duration: 1.9).repeatForever(autoreverses: false),
                            value: haloing
                        )
                }

                Ellipse()
                    .strokeBorder(track, lineWidth: Self.ringWidth)
                    .frame(width: ring.width, height: ring.height)
                    .position(x: ring.midX, y: ring.midY)

                if progress > 0.002 {
                    let sweep = 360 * progress
                    // Angular sweep — same measure as the bead, ticks, and Android drawArc.
                    // Ellipse.trim is arc-length; on a tall face oval that drifts from the
                    // head and stage marks, which is what made the ring look wrong.
                    EllipticalAngleArc(startDegrees: -90, sweepDegrees: sweep)
                        .stroke(
                            accent.opacity(0.28),
                            style: StrokeStyle(lineWidth: Self.ringWidth * 2.6, lineCap: .round)
                        )
                        .frame(width: ring.width + 6, height: ring.height + 6)
                        .position(x: ring.midX, y: ring.midY)

                    EllipticalAngleArc(startDegrees: -90, sweepDegrees: sweep)
                        .stroke(
                            AngularGradient(
                                gradient: Gradient(stops: [
                                    .init(color: accent.opacity(0.5), location: 0),
                                    .init(
                                        color: accent,
                                        location: min(max(progress * 0.995, 0.01), 0.99)
                                    ),
                                    .init(color: accent.opacity(0.5), location: 1),
                                ]),
                                center: .center,
                                startAngle: .degrees(-90),
                                endAngle: .degrees(270)
                            ),
                            style: StrokeStyle(lineWidth: Self.ringWidth, lineCap: .round)
                        )
                        .frame(width: ring.width, height: ring.height)
                        .position(x: ring.midX, y: ring.midY)

                    // The head of the arc, as a bead. It is the one point on the ring that
                    // answers how far along the attempt is without counting anything.
                    let head = point(on: ring, at: -90 + sweep)
                    Circle()
                        .fill(.white.opacity(0.92))
                        .frame(width: Self.ringWidth * 1.7, height: Self.ringWidth * 1.7)
                        .position(head)
                    Circle()
                        .fill(accent)
                        .frame(width: Self.ringWidth * 1.04, height: Self.ringWidth * 1.04)
                        .position(head)

                    // A highlight chasing the earned arc. Only while running, and never
                    // past the part already filled, so it cannot imply progress that has
                    // not happened.
                    if state.isRunning {
                        Circle()
                            .fill(.white.opacity(chasing ? 0 : 0.5))
                            .frame(width: Self.ringWidth, height: Self.ringWidth)
                            .position(
                                point(on: ring, at: -90 + sweep * (chasing ? 1 : 0))
                            )
                            .animation(
                                .linear(duration: 2.4).repeatForever(autoreverses: false),
                                value: chasing
                            )
                    }
                }

                // The target for a directed turn, drawn as the **range** the engine
                // will accept rather than as a mark at the exact bearing.
                //
                // A single arrowhead says where but not how close is close enough, so a
                // user who lands two degrees off has no way to know whether that was the
                // idea. A band says both at once, and it is the honest shape: the check
                // really is an arc, and drawing it narrower than the check would tell
                // people they missed when they did not.
                // Hide the next-turn band until the head is back in the middle — otherwise
                // Directed mode shows the next arrow while still asking for centre.
                if !state.bearingDegrees.isNaN,
                   !state.bearingToleranceDegrees.isNaN,
                   state.phase == .challenging,
                   state.guidance != .backToCentre {
                    let radians = Double(state.bearingDegrees) * .pi / 180
                    let unitX = mirrored ? sin(radians) : -sin(radians)
                    // Screen y grows downward, so up is negative.
                    let unitY = -cos(radians)
                    // Measured from three o'clock, clockwise on screen, to match `trim`
                    // once the shape has been rotated into place.
                    let centre = atan2(unitY, unitX) * 180 / .pi
                    let half = Double(min(max(state.bearingToleranceDegrees, 8), 80))

                    // Outside the progress ring, so the two never sit on top of one
                    // another.
                    let band = ring.insetBy(dx: -Self.targetGap, dy: -Self.targetGap)

                    // A wide, dim pass under the band. The same trick as the progress
                    // arc: a single stroke looks drawn, a stroke over a soft copy of
                    // itself looks lit.
                    EllipticalAngleArc(startDegrees: centre - half, sweepDegrees: half * 2)
                        .stroke(
                            Brand.beacon.opacity(haloing ? 0.22 : 0.32),
                            style: StrokeStyle(
                                lineWidth: Self.targetWidth * 2.1,
                                lineCap: .round
                            )
                        )
                        .frame(width: band.width + 10, height: band.height + 10)
                        .position(x: band.midX, y: band.midY)

                    EllipticalAngleArc(startDegrees: centre - half, sweepDegrees: half * 2)
                        .stroke(
                            Brand.beacon,
                            style: StrokeStyle(lineWidth: Self.targetWidth, lineCap: .round)
                        )
                        .frame(width: band.width, height: band.height)
                        .position(x: band.midX, y: band.midY)

                    // Two short ticks square to the band, marking where it stops. Round
                    // caps alone leave the ends looking approximate, and the edge of the
                    // accepted range is the one thing here a user might want to judge
                    // precisely.
                    ForEach([centre - half, centre + half], id: \.self) { edge in
                        Path { path in
                            path.move(
                                to: point(
                                    on: band.insetBy(
                                        dx: Self.targetWidth * 1.4,
                                        dy: Self.targetWidth * 1.4
                                    ),
                                    at: edge
                                )
                            )
                            path.addLine(to: point(on: band, at: edge))
                        }
                        .stroke(
                            Brand.beacon.opacity(0.85),
                            style: StrokeStyle(lineWidth: 3, lineCap: .round)
                        )
                    }
                }

                // One tick per stage boundary. They turn a bar into a sequence, which is
                // what the attempt actually is, and they show the gate as a share of the
                // ring before the gate has done anything.
                if segments > 1 {
                    ForEach(Array(1..<segments), id: \.self) { index in
                        let angle = -90 + 360 * Double(index) / Double(segments)
                        Path { path in
                            path.move(
                                to: point(
                                    on: ring.insetBy(dx: Self.ringWidth, dy: Self.ringWidth),
                                    at: angle
                                )
                            )
                            path.addLine(to: point(on: ring, at: angle))
                        }
                        .stroke(
                            progress >= Double(index) / Double(segments)
                                ? Color.white.opacity(0.8)
                                : track,
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
                        )
                    }
                }
            }
            .animation(.easeInOut(duration: 0.16), value: state.progress)
            .onAppear {
                haloing = true
                chasing = true
                onPreviewSize?(geo.size)
            }
            .onChange(of: geo.size) { size in
                onPreviewSize?(size)
            }
        }
        .allowsHitTesting(false)
    }

    /// A point on the ring's ellipse at `degrees`, measured the way Android `drawArc` does
    /// (three o'clock origin; on screen, increasing angle reads clockwise).
    private func point(on rect: CGRect, at degrees: Double) -> CGPoint {
        let radians = degrees * .pi / 180
        return CGPoint(
            x: rect.midX + (rect.width / 2) * cos(radians),
            y: rect.midY + (rect.height / 2) * sin(radians)
        )
    }

    private var accentColour: Color {
        switch state.phase {
        case .passed: return Brand.green
        case .failed: return Brand.rose
        default:
            return (state.guidance.isFraming || state.guidance == .wrongWay)
                ? Brand.amber
                : theme.primary
        }
    }
}

/// Elliptical arc by **angle**, matching ``point(on:at:)`` and Android `drawArc`.
///
/// `Ellipse.trim` follows arc length. On the tall face oval that puts the stroke end away
/// from the bead and stage ticks, so the progress ring looks wrong even when the value is
/// right.
private struct EllipticalAngleArc: Shape {
    var startDegrees: Double
    var sweepDegrees: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(startDegrees, sweepDegrees) }
        set {
            startDegrees = newValue.first
            sweepDegrees = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let sweep = sweepDegrees
        guard abs(sweep) > 0.05 else { return path }
        let steps = max(Int(abs(sweep).rounded(.up)), 12)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let rx = rect.width / 2
        let ry = rect.height / 2
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            let radians = (startDegrees + sweep * t) * .pi / 180
            let point = CGPoint(
                x: center.x + rx * cos(radians),
                y: center.y + ry * sin(radians)
            )
            if i == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        return path
    }
}

/// The instruction over the preview: one line, plus the guidance under it.
///
/// One challenge is shown at a time because the plan is revealed as it is asked — putting
/// the whole sequence on screen up front is exactly what lets someone record it.
public struct ActiveLivenessPrompt: View {
    private let state: ActiveLivenessState

    public init(state: ActiveLivenessState) { self.state = state }

    public var body: some View {
        CameraPrompt(state.headline, detail: state.subtitle, tone: tone)
    }

    private var tone: Color {
        switch state.phase {
        case .passed: return Brand.green.opacity(0.92)
        case .failed: return Brand.rose.opacity(0.92)
        default: return .black.opacity(0.58)
        }
    }
}

public extension ActiveChallenge {
    /// The glyph for one challenge. A picture of a head turning beats the word "left".
    var symbolName: String {
        switch self {
        case .blink: return "eye"
        case .smile: return "face.smiling"
        case .turnLeft: return "arrow.left.circle.fill"
        case .turnRight: return "arrow.right.circle.fill"
        case .tiltUp: return "arrow.up.circle.fill"
        case .tiltDown: return "arrow.down.circle.fill"
        case .moveCloser: return "plus.magnifyingglass"
        // Rotated to the bearing by the callout; the glyph only has to point somewhere
        // definite to start with.
        case .turnTowards: return "arrow.up"
        }
    }
}

/// The whole instruction block: where you are, what to do, and what is wrong.
///
/// This replaces a bare line of text, and the icon is the reason. A user mid-attempt is
/// being asked to move their head while reading — at that moment a glyph lands in a glance
/// and a sentence does not, and "turn left" is ambiguous besides (yours or the camera's?).
/// The arrow points the way the head should go.
///
/// The step chip is the other half: an attempt with no visible end is one people abandon.
public struct ActiveLivenessCallout: View {
    private let state: ActiveLivenessState
    private let mirrored: Bool

    public init(state: ActiveLivenessState, mirrored: Bool = true) {
        self.state = state
        self.mirrored = mirrored
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !stepLabel.isEmpty {
                Text(stepLabel)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.42), in: Capsule())
                    .foregroundStyle(.white)
                    .transition(.opacity)
                Spacer().frame(height: 12)
            }

            HStack(spacing: 14) {
                // A directed turn is carried entirely by the arrow — there is no
                // sentence naming the direction — so it gets the room to be read at a
                // glance by someone already moving their head.
                Image(systemName: symbol)
                    .font(.system(size: isDirectedTurn ? 38 : 24, weight: .medium))
                    .rotationEffect(.degrees(arrowRotation))
                    .frame(
                        width: isDirectedTurn ? 62 : 44,
                        height: isDirectedTurn ? 62 : 44
                    )
                    .background(
                        .white.opacity(isDirectedTurn ? 0.22 : 0.16),
                        in: Circle()
                    )
                    .id(symbol)
                    .transition(.scale.combined(with: .opacity))
                    .animation(.easeInOut(duration: 0.32), value: arrowRotation)
                    .animation(.easeInOut(duration: 0.28), value: isDirectedTurn)

                VStack(alignment: .leading, spacing: 2) {
                    Text(state.headline)
                        .font(.headline)
                        .id(state.headline)
                        .transition(.opacity)
                    if !state.subtitle.isEmpty {
                        Text(state.subtitle)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.84))
                    }
                }
                .frame(maxWidth: 220, alignment: .leading)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(tone, in: RoundedRectangle(cornerRadius: 22))
            .foregroundStyle(.white)

            // Nudges that are not the prompt itself — wrong way, or return to centre
            // between directed turns — get their own colour so they cannot be missed.
            if state.guidance == .wrongWay || state.guidance == .backToCentre {
                Spacer().frame(height: 10)
                Text(
                    state.guidance == .backToCentre
                        ? "Face the camera straight on"
                        : ActiveGuidance.wrongWay.message
                )
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Brand.amber, in: Capsule())
                .foregroundStyle(.white)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: state.headline)
        .animation(.easeInOut(duration: 0.22), value: stepLabel)
        .animation(.easeInOut(duration: 0.18), value: state.guidance)
    }

    /// Where the attempt is, in words a user can act on.
    private var stepLabel: String {
        switch state.phase {
        case .aligning: return "Getting ready"
        case .scoring: return "Checking you are real"
        case .challenging:
            if state.guidance == .backToCentre {
                return "Return to centre"
            }
            return "Step \(state.currentIndex + 1) of \(state.plan.count)"
        default: return ""
        }
    }

    /// True while a directed bearing is being asked — not while waiting to face forward again.
    private var isDirectedTurn: Bool {
        state.phase == .challenging
            && !state.bearingDegrees.isNaN
            && state.guidance != .backToCentre
    }

    /// How far to turn the arrow glyph, in screen degrees.
    ///
    /// Zero for anything that is not a directed turn: the glyph for blink has no bearing
    /// and spinning it would be nonsense. The plan also keeps its last step after the
    /// attempt ends, so keying off the bearing alone leaves the final tick or cross
    /// rotated to whatever angle the last turn happened to be.
    private var arrowRotation: Double {
        guard isDirectedTurn else { return 0 }
        return mirrored ? Double(state.bearingDegrees) : -Double(state.bearingDegrees)
    }

    private var symbol: String {
        if state.guidance == .backToCentre { return "face.smiling" }
        switch state.phase {
        case .passed: return "checkmark"
        case .failed: return "xmark"
        case .challenging: return state.current?.challenge.symbolName ?? "eye"
        case .scoring: return "shield.lefthalf.filled"
        default: return "face.dashed"
        }
    }

    private var tone: Color {
        switch state.phase {
        case .passed: return Brand.green.opacity(0.94)
        case .failed: return Brand.rose.opacity(0.94)
        default: return .black.opacity(0.6)
        }
    }
}

/// The step track: the gate first, then one pip per challenge.
///
/// The gate gets its own pip deliberately. It is the part that actually resists a
/// photograph, and a track that showed only the challenges would teach a reader that the
/// challenges are the check.
public struct ChallengeTrack: View {
    @Environment(\.faceTheme) private var theme
    private let state: ActiveLivenessState

    public init(state: ActiveLivenessState) { self.state = state }

    public var body: some View {
        if !state.plan.isEmpty {
            HStack(spacing: 7) {
                pip(state.gate, active: state.phase == .scoring)
                Spacer().frame(width: 3)
                ForEach(Array(state.outcomes.enumerated()), id: \.offset) { index, outcome in
                    pip(outcome, active: index == state.currentIndex && !state.isFinished)
                }
            }
        }
    }

    private func pip(_ step: ChallengeState, active: Bool) -> some View {
        Capsule()
            .fill(colour(step, active: active))
            .frame(width: active ? 28 : 9, height: 9)
            .animation(.easeInOut(duration: 0.26), value: active)
    }

    private func colour(_ step: ChallengeState, active: Bool) -> Color {
        switch step {
        case .passed: return Brand.green
        case .failed: return Brand.rose
        default: return active ? theme.primary : .white.opacity(0.32)
        }
    }
}

/// The verdict band shown once an attempt is over.
public struct ActiveLivenessVerdict: View {
    @Environment(\.faceTheme) private var theme
    private let passed: Bool
    private let headline: String
    private let detail: String

    public init(passed: Bool, headline: String, detail: String) {
        self.passed = passed
        self.headline = headline
        self.detail = detail
    }

    public var body: some View {
        let verdict: Verdict = passed ? .pass : .fail
        HStack(spacing: 14) {
            Image(systemName: passed ? "checkmark" : "xmark")
                .font(.subheadline.bold())
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(verdict.accent, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(headline).font(.headline).foregroundStyle(theme.onSurface)
                Text(detail).font(.caption).foregroundStyle(theme.onSurfaceVariant)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(verdict.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 20))
    }
}

/// A big centred instruction, for a layout that wants it below the preview rather than over it.
public struct ActiveLivenessHeadline: View {
    @Environment(\.faceTheme) private var theme
    private let state: ActiveLivenessState

    public init(state: ActiveLivenessState) { self.state = state }

    public var body: some View {
        VStack(spacing: 6) {
            Text(state.headline)
                .font(.title2.weight(.semibold))
                .foregroundStyle(theme.onSurface)
                .multilineTextAlignment(.center)
            Text(state.subtitle.isEmpty ? " " : state.subtitle)
                .font(.subheadline)
                .foregroundStyle(theme.onSurfaceVariant)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.2), value: state.headline)
    }
}

// MARK: - Wording

public extension ActiveLivenessState {
    /// The one line that should be read first.
    var headline: String {
        switch phase {
        case .idle: return "Ready when you are"
        case .aligning: return "Centre your face"
        case .scoring: return "Hold still"
        case .challenging:
            // Between directed turns the next bearing is not armed yet — lead with centre.
            if guidance == .backToCentre { return "Face the camera straight on" }
            return current?.instruction ?? "Follow the prompt"
        case .passed: return "Live"
        case .failed: return "Not completed"
        }
    }

    /// The supporting line — guidance while running, nothing to say once finished.
    var subtitle: String {
        if phase == .idle { return "A few short prompts, about fifteen seconds" }
        if isFinished { return "" }
        if guidance == .backToCentre { return "Then follow the next turn" }
        if guidance != .none { return guidance.message }
        switch phase {
        case .aligning: return "Look straight at the camera"
        case .scoring: return "Checking you are really here"
        default: return "Step \(currentIndex + 1) of \(plan.count)"
        }
    }
}
