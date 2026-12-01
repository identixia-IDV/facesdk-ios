import CoreGraphics
import SwiftUI
import UIKit

/// One box drawn over a still, with what it means.
public struct FaceAnnotation: Identifiable {
    public let id: Int
    public let bounds: CGRect
    public let label: String?
    public let verdict: Verdict
    /// Points in image coordinates, as `FaceObservation.landmarks` returns them.
    public let landmarks: [CGPoint]
    public let selected: Bool

    public init(
        id: Int = 0,
        bounds: CGRect,
        label: String? = nil,
        verdict: Verdict = .unknown,
        landmarks: [CGPoint] = [],
        selected: Bool = false
    ) {
        self.id = id
        self.bounds = bounds
        self.label = label
        self.verdict = verdict
        self.landmarks = landmarks
        self.selected = selected
    }
}

/// A captured still with labelled face boxes over it.
///
/// The mapping here is `min` of the two ratios with a positive offset, because the image is
/// letterboxed into the view — the opposite of the `max` a live preview needs, where the
/// frame is centre-cropped. The two look similar enough to copy from one another and the
/// result is boxes that drift away from faces near the edges, so they are kept apart on
/// purpose. See ``PreviewOverlay``.
public struct AnnotatedImage: View {
    private let image: UIImage
    private let annotations: [FaceAnnotation]
    private let cornerRadius: CGFloat
    private let showLandmarks: Bool
    private let fill: Bool
    private let onTap: ((Int) -> Void)?

    public init(
        image: UIImage,
        annotations: [FaceAnnotation] = [],
        cornerRadius: CGFloat = 14,
        showLandmarks: Bool = false,
        fill: Bool = false,
        onTap: ((Int) -> Void)? = nil
    ) {
        self.image = image
        self.annotations = annotations
        self.cornerRadius = cornerRadius
        self.showLandmarks = showLandmarks
        self.fill = fill
        self.onTap = onTap
    }

    public var body: some View {
        GeometryReader { geo in
            let pixels = CGSize(
                width: image.size.width * image.scale,
                height: image.size.height * image.scale
            )
            let layout = Layout(image: pixels, view: geo.size, fill: fill)

            ZStack(alignment: .topLeading) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: fill ? .fill : .fit)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()

                Canvas { context, _ in
                    for annotation in annotations {
                        let rect = layout.map(annotation.bounds)
                        let path = Path(roundedRect: rect, cornerRadius: 10)
                        context.stroke(path, with: .color(.black.opacity(0.25)), lineWidth: 5)
                        context.stroke(
                            path,
                            with: .color(annotation.verdict.accent),
                            lineWidth: annotation.selected ? 4 : 2.5
                        )

                        if showLandmarks {
                            for point in annotation.landmarks {
                                let mapped = layout.map(point)
                                context.fill(
                                    Path(ellipseIn: CGRect(
                                        x: mapped.x - 1.5,
                                        y: mapped.y - 1.5,
                                        width: 3,
                                        height: 3
                                    )),
                                    with: .color(Brand.blue)
                                )
                            }
                        }
                    }
                }
                .allowsHitTesting(false)

                ForEach(annotations) { annotation in
                    if let label = annotation.label {
                        let rect = layout.map(annotation.bounds)
                        Text(label)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(annotation.verdict.accent, in: Capsule())
                            .foregroundStyle(.white)
                            .fixedSize()
                            // Above the box, or below it when the box is near the top edge.
                            .position(
                                x: rect.midX,
                                y: rect.minY > 22 ? rect.minY - 12 : rect.maxY + 12
                            )
                    }
                }

                if let onTap {
                    ForEach(annotations) { annotation in
                        let rect = layout.map(annotation.bounds)
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                            .onTapGesture { onTap(annotation.id) }
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

/// Image pixels to view points, for one layout.
private struct Layout {
    let scale: CGFloat
    let dx: CGFloat
    let dy: CGFloat

    init(image: CGSize, view: CGSize, fill: Bool) {
        guard image.width > 0, image.height > 0 else {
            scale = 1
            dx = 0
            dy = 0
            return
        }
        let horizontal = view.width / image.width
        let vertical = view.height / image.height
        scale = fill ? max(horizontal, vertical) : min(horizontal, vertical)
        dx = (view.width - image.width * scale) / 2
        dy = (view.height - image.height * scale) / 2
    }

    func map(_ rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX * scale + dx,
            y: rect.minY * scale + dy,
            width: rect.width * scale,
            height: rect.height * scale
        )
    }

    func map(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale + dx, y: point.y * scale + dy)
    }
}
