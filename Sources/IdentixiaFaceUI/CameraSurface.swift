import AVFoundation
import IdentixiaFaceCamera
import IdentixiaFaceEngine
import SwiftUI

/// The guide drawn over the preview, if any.
public enum ReticleStyle: Sendable {
    case none
    /// A head-shaped oval with the rest of the frame dimmed. For a face the user is aiming.
    case oval
    /// Corner brackets only. For a screen where the whole frame is in play.
    case frame
}

/// One face box over a live preview. `label` sits at the top-left of the box when set.
public struct PreviewBox: Sendable {
    public let bounds: CGRect
    public let verdict: Verdict
    public let label: String?

    public init(bounds: CGRect, verdict: Verdict = .unknown, label: String? = nil) {
        self.bounds = bounds
        self.verdict = verdict
        self.label = label
    }
}

/// A full-bleed live camera.
///
/// A preview shown as a card inside a scrolling page reads as an illustration of a camera:
/// the page title is what the eye lands on, the preview is a rectangle below it, and the
/// user has to work out that the thing is live. This fills its space, runs edge to edge,
/// and carries its own dark chrome — so the screen looks like what it is.
///
/// Put the controls in `overlay`, which is laid out over the preview.
public struct CameraSurface<Overlay: View>: View {

    private let controller: FaceCameraController
    private let reticle: ReticleStyle
    private let boxes: [PreviewBox]
    private let frameSize: CGSize
    private let mirrored: Bool
    private let captured: UIImage?
    private let overlay: Overlay

    public init(
        controller: FaceCameraController,
        reticle: ReticleStyle = .none,
        boxes: [PreviewBox] = [],
        frameSize: CGSize = .zero,
        mirrored: Bool = true,
        captured: UIImage? = nil,
        @ViewBuilder overlay: () -> Overlay = { EmptyView() }
    ) {
        self.controller = controller
        self.reticle = reticle
        self.boxes = boxes
        self.frameSize = frameSize
        self.mirrored = mirrored
        self.captured = captured
        self.overlay = overlay()
    }

    /// Convenience for call sites that still pass `(bounds, verdict)` tuples.
    public init(
        controller: FaceCameraController,
        reticle: ReticleStyle = .none,
        boxes: [(CGRect, Verdict)],
        frameSize: CGSize = .zero,
        mirrored: Bool = true,
        captured: UIImage? = nil,
        @ViewBuilder overlay: () -> Overlay = { EmptyView() }
    ) {
        self.init(
            controller: controller,
            reticle: reticle,
            boxes: boxes.map { PreviewBox(bounds: $0.0, verdict: $0.1) },
            frameSize: frameSize,
            mirrored: mirrored,
            captured: captured,
            overlay: overlay
        )
    }

    public var body: some View {
        ZStack {
            Brand.cameraBackdrop

            if let captured {
                Image(uiImage: captured)
                    .resizable()
                    .scaledToFill()
            } else {
                CameraPreview(session: controller.session, mirrored: mirrored)
                if !boxes.isEmpty {
                    PreviewOverlay(boxes: boxes, frameSize: frameSize, mirrored: mirrored)
                }
            }

            if captured == nil, reticle != .none {
                Reticle(style: reticle)
            }

            overlay
        }
        .clipped()
    }
}

/// The `AVCaptureVideoPreviewLayer`, as a SwiftUI view.
public struct CameraPreview: UIViewRepresentable {
    private let session: AVCaptureSession
    private let mirrored: Bool

    public init(session: AVCaptureSession, mirrored: Bool = true) {
        self.session = session
        self.mirrored = mirrored
    }

    public func makeUIView(context: Context) -> CameraPreviewView {
        CameraPreviewView(session: session, mirrored: mirrored)
    }

    public func updateUIView(_ uiView: CameraPreviewView, context: Context) {
        if uiView.previewLayer.session !== session { uiView.previewLayer.session = session }
        if uiView.mirrored != mirrored { uiView.mirrored = mirrored }
    }
}

/// Face boxes over a live preview.
///
/// `resizeAspectFill` centre-crops the analysis frame into the view, so the mapping is `max`
/// of the two ratios with a negative offset — the opposite of the `min` a still image needs.
/// Getting it backwards is the classic live-overlay bug where boxes drift away from faces
/// near the edges, so it is spelled out here rather than shared with ``AnnotatedImage``.
public struct PreviewOverlay: View {
    private let boxes: [PreviewBox]
    private let frameSize: CGSize
    private let mirrored: Bool

    public init(boxes: [PreviewBox], frameSize: CGSize, mirrored: Bool) {
        self.boxes = boxes
        self.frameSize = frameSize
        self.mirrored = mirrored
    }

    public init(boxes: [(CGRect, Verdict)], frameSize: CGSize, mirrored: Bool) {
        self.init(
            boxes: boxes.map { PreviewBox(bounds: $0.0, verdict: $0.1) },
            frameSize: frameSize,
            mirrored: mirrored
        )
    }

    public var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack(alignment: .topLeading) {
                Canvas { context, canvasSize in
                    guard frameSize.width > 0, frameSize.height > 0 else { return }
                    let scale = max(canvasSize.width / frameSize.width, canvasSize.height / frameSize.height)
                    let dx = (canvasSize.width - frameSize.width * scale) / 2
                    let dy = (canvasSize.height - frameSize.height * scale) / 2

                    for box in boxes {
                        let width = box.bounds.width * scale
                        let rawLeft = box.bounds.minX * scale + dx
                        let left = mirrored ? canvasSize.width - rawLeft - width : rawLeft
                        let rect = CGRect(
                            x: left,
                            y: box.bounds.minY * scale + dy,
                            width: width,
                            height: box.bounds.height * scale
                        )
                        let path = Path(roundedRect: rect, cornerRadius: 9)
                        context.stroke(path, with: .color(.black.opacity(0.25)), lineWidth: 6)
                        context.stroke(path, with: .color(box.verdict.accent), lineWidth: 3)
                    }
                }
                .frame(width: size.width, height: size.height)

                if frameSize.width > 0, frameSize.height > 0 {
                    let scale = max(size.width / frameSize.width, size.height / frameSize.height)
                    let dx = (size.width - frameSize.width * scale) / 2
                    let dy = (size.height - frameSize.height * scale) / 2
                    ForEach(Array(boxes.enumerated()), id: \.offset) { _, box in
                        if let label = box.label {
                            let width = box.bounds.width * scale
                            let rawLeft = box.bounds.minX * scale + dx
                            let left = mirrored ? size.width - rawLeft - width : rawLeft
                            let top = box.bounds.minY * scale + dy
                            StatusPill(label, verdict: box.verdict)
                                .offset(x: max(left + 6, 2), y: max(top + 6, 2))
                        }
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Guide oval in preview space — same fractions as ``FaceOvalGuide``.
internal func faceOvalRect(in size: CGSize) -> CGRect {
    FaceOvalGuide.rect(width: size.width, height: size.height)
}

private struct Reticle: View {
    let style: ReticleStyle

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            switch style {
            case .oval:
                let rect = faceOvalRect(in: size)
                ZStack {
                    Color.black.opacity(0.42)
                        .reverseMask { Ellipse().frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY) }
                    Ellipse()
                        .strokeBorder(Color.white.opacity(0.35), lineWidth: 3)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
            case .frame:
                Canvas { context, canvasSize in
                    let inset = min(canvasSize.width, canvasSize.height) * 0.08
                    let arm = min(canvasSize.width, canvasSize.height) * 0.08
                    var path = Path()
                    let corners: [(CGPoint, CGFloat, CGFloat)] = [
                        (CGPoint(x: inset, y: inset), arm, arm),
                        (CGPoint(x: canvasSize.width - inset, y: inset), -arm, arm),
                        (CGPoint(x: inset, y: canvasSize.height - inset), arm, -arm),
                        (CGPoint(x: canvasSize.width - inset, y: canvasSize.height - inset), -arm, -arm),
                    ]
                    for (corner, dx, dy) in corners {
                        path.move(to: corner)
                        path.addLine(to: CGPoint(x: corner.x + dx, y: corner.y))
                        path.move(to: corner)
                        path.addLine(to: CGPoint(x: corner.x, y: corner.y + dy))
                    }
                    context.stroke(path, with: .color(.white.opacity(0.55)), lineWidth: 4)
                }
            case .none:
                EmptyView()
            }
        }
        .allowsHitTesting(false)
    }
}

internal extension View {
    /// Punches `mask` out of the receiver. SwiftUI has no `BlendMode.clear` on a plain fill.
    func reverseMask<Mask: View>(@ViewBuilder _ mask: () -> Mask) -> some View {
        self.mask {
            ZStack {
                Rectangle()
                mask().blendMode(.destinationOut)
            }
            .compositingGroup()
        }
    }
}

// MARK: - Chrome

/// The "this is running" indicator.
///
/// A camera that is live and a camera that is frozen look identical when nobody moves, and a
/// user who cannot tell will wait for something to happen. A pulsing dot settles it in about
/// a tenth of a second, which is cheaper than any amount of explanatory text.
public struct LiveBadge: View {
    private let label: String
    private let active: Bool
    @State private var pulsing = false

    public init(label: String = "LIVE", active: Bool = true) {
        self.label = label
        self.active = active
    }

    public var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(Brand.liveRed.opacity(active ? (pulsing ? 0.25 : 1) : 0.35))
                .frame(width: 7, height: 7)
                .animation(
                    active
                        ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true)
                        : .default,
                    value: pulsing
                )
            Text(label)
                .font(.caption2.bold())
                .kerning(1)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.45), in: Capsule())
        .foregroundStyle(.white)
        .onAppear { pulsing = true }
    }
}

/// A round, translucent button that stays legible on top of any frame.
public struct GlassIconButton: View {
    private let systemImage: String
    private let label: String
    private let enabled: Bool
    private let selected: Bool
    private let action: () -> Void

    public init(
        systemImage: String,
        label: String,
        enabled: Bool = true,
        selected: Bool = false,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.label = label
        self.enabled = enabled
        self.selected = selected
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 42, height: 42)
                .background(selected ? Color.white.opacity(0.92) : .black.opacity(0.42), in: Circle())
                .foregroundStyle(selected ? Brand.ink : .white.opacity(enabled ? 1 : 0.4))
        }
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

/// The instruction over a live preview.
///
/// One line, high contrast, centred. The thing being asked of the user has to win against a
/// moving image behind it, which is why this is a solid pill rather than plain text.
public struct CameraPrompt: View {
    private let text: String
    private let detail: String
    private let tone: Color

    public init(_ text: String, detail: String = "", tone: Color = .black.opacity(0.58)) {
        self.text = text
        self.detail = detail
        self.tone = tone
    }

    public var body: some View {
        if !text.isEmpty {
            VStack(spacing: 3) {
                Text(text)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.82))
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(tone, in: RoundedRectangle(cornerRadius: 18))
            .foregroundStyle(.white)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
            .animation(.easeInOut(duration: 0.2), value: text)
        }
    }
}

/// The big round shutter, with the ring a camera app has trained everyone to look for.
public struct ShutterButton: View {
    private let enabled: Bool
    private let busy: Bool
    private let action: () -> Void

    public init(enabled: Bool = true, busy: Bool = false, action: @escaping () -> Void) {
        self.enabled = enabled
        self.busy = busy
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .strokeBorder(Color.white.opacity(enabled ? 0.85 : 0.34), lineWidth: 4)
                Circle()
                    .fill(Color.white.opacity(enabled ? 0.95 : 0.38))
                    .padding(10)
                if busy {
                    ProgressView().tint(Brand.ink)
                } else if !enabled {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(Brand.muted)
                }
            }
            .frame(width: 74, height: 74)
        }
        .disabled(!enabled || busy)
        .accessibilityLabel("Capture")
    }
}

/// The shutter row, on the dark area below a full-bleed preview.
///
/// Same order as a phone's camera app — picker, shutter, lens — because that is where a
/// thumb already expects them.
public struct CameraDock: View {
    private let onCapture: (() -> Void)?
    private let captureEnabled: Bool
    private let busy: Bool
    private let onPick: (() -> Void)?
    private let onSwitchCamera: (() -> Void)?
    private let onRetake: (() -> Void)?
    private let retaking: Bool

    public init(
        onCapture: (() -> Void)? = nil,
        captureEnabled: Bool = true,
        busy: Bool = false,
        onPick: (() -> Void)? = nil,
        onSwitchCamera: (() -> Void)? = nil,
        onRetake: (() -> Void)? = nil,
        retaking: Bool = false
    ) {
        self.onCapture = onCapture
        self.captureEnabled = captureEnabled
        self.busy = busy
        self.onPick = onPick
        self.onSwitchCamera = onSwitchCamera
        self.onRetake = onRetake
        self.retaking = retaking
    }

    public var body: some View {
        HStack {
            Group {
                if let onPick, !retaking {
                    GlassIconButton(systemImage: "photo.on.rectangle", label: "Choose a photo", action: onPick)
                }
            }
            .frame(width: 48)

            Spacer()

            if retaking {
                Button {
                    onRetake?()
                } label: {
                    Label("Take another", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
            } else if let onCapture {
                ShutterButton(enabled: captureEnabled, busy: busy, action: onCapture)
            }

            Spacer()

            Group {
                if let onSwitchCamera, !retaking {
                    GlassIconButton(
                        systemImage: "arrow.triangle.2.circlepath.camera",
                        label: "Switch camera",
                        action: onSwitchCamera
                    )
                }
            }
            .frame(width: 48)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
    }
}

/// What a screen shows instead of a preview when the camera is not allowed.
public struct CameraBlockedPanel: View {
    private let onRequest: (() -> Void)?

    public init(onRequest: (() -> Void)? = nil) { self.onRequest = onRequest }

    public var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "video.slash.fill")
                .font(.title2)
                .foregroundStyle(.white.opacity(0.85))
                .padding(16)
                .background(.white.opacity(0.10), in: Circle())
            Text("Camera access is off").font(.headline).foregroundStyle(.white)
            Text("Every check runs on frames from this device's camera. Nothing is uploaded.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.72))
                .multilineTextAlignment(.center)
            if let onRequest {
                Button("Allow camera", action: onRequest)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Brand.cameraBackdrop)
    }
}
