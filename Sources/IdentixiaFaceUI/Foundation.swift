import IdentixiaFaceEngine
import SwiftUI

/// A small all-caps label above a value. The quietest way to name something.
public struct Eyebrow: View {
    @Environment(\.faceTheme) private var theme
    private let text: String

    public init(_ text: String) { self.text = text }

    public var body: some View {
        Text(text.uppercased())
            .font(.faceEyebrow)
            .kerning(0.8)
            .foregroundStyle(theme.onSurfaceVariant)
    }
}

/// The card everything on a results page sits in.
public struct SurfaceCard<Content: View>: View {
    @Environment(\.faceTheme) private var theme
    private let padding: CGFloat
    private let background: Color?
    private let bordered: Bool
    private let content: Content

    public init(
        padding: CGFloat = 16,
        background: Color? = nil,
        bordered: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.background = background
        self.bordered = bordered
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background ?? theme.surface, in: RoundedRectangle(cornerRadius: 20))
            .overlay {
                if bordered {
                    RoundedRectangle(cornerRadius: 20).strokeBorder(theme.outline, lineWidth: 1)
                }
            }
    }
}

/// A heading with an optional eyebrow, subtitle and trailing slot.
public struct SectionHeader<Trailing: View>: View {
    @Environment(\.faceTheme) private var theme
    private let title: String
    private let eyebrow: String?
    private let subtitle: String?
    private let trailing: Trailing

    public init(
        title: String,
        eyebrow: String? = nil,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.eyebrow = eyebrow
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                if let eyebrow { Eyebrow(eyebrow) }
                Text(title).font(.headline).foregroundStyle(theme.onSurface)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(theme.onSurfaceVariant)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

/// A verdict as a word plus a tick. Not colour alone — about one man in twelve cannot use it.
public struct StatusPill: View {
    private let text: String
    private let verdict: Verdict

    public init(_ text: String, verdict: Verdict = .unknown) {
        self.text = text
        self.verdict = verdict
    }

    public var body: some View {
        HStack(spacing: 6) {
            Image(systemName: verdict.symbol).font(.caption2.bold())
            Text(text)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(verdict.container, in: Capsule())
        .foregroundStyle(verdict.accent)
    }
}

/// A neutral chip, for a mode name or a count.
public struct Tag: View {
    @Environment(\.faceTheme) private var theme
    private let text: String

    public init(_ text: String) { self.text = text }

    public var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(theme.surfaceHigh, in: Capsule())
            .foregroundStyle(theme.onSurfaceVariant)
    }
}

/// A score against the threshold it is judged by.
///
/// The threshold is drawn as a notch on the bar rather than printed beside it. A score of
/// 0.62 means nothing on its own; 0.62 with the line at 0.50 visible behind it means
/// "comfortably past", and that is the only form in which a number like this is useful.
public struct ScoreMeter: View {
    @Environment(\.faceTheme) private var theme
    private let value: Float
    private let threshold: Float
    private let label: String?
    private let verdict: Verdict

    public init(value: Float, threshold: Float, label: String? = nil, verdict: Verdict? = nil) {
        self.value = value
        self.threshold = threshold
        self.label = label
        self.verdict = verdict ?? (value.isNaN ? .unknown : (value >= threshold ? .pass : .fail))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                if let label { Eyebrow(label) }
                Spacer()
                Text(value.formatScore()).font(.faceNumeric).foregroundStyle(theme.onSurface)
            }
            GeometryReader { geo in
                let width = geo.size.width
                let filled = value.isNaN ? 0 : CGFloat(min(max(value, 0), 1)) * width
                let mark = CGFloat(min(max(threshold, 0), 1)) * width
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.surfaceHighest)
                    Capsule().fill(verdict.accent).frame(width: filled)
                    Rectangle()
                        .fill(theme.onSurfaceVariant)
                        .frame(width: 2, height: 14)
                        .offset(x: mark - 1)
                }
            }
            .frame(height: 10)
            Text("threshold \(threshold.formatScore())")
                .font(.caption2)
                .foregroundStyle(theme.onSurfaceVariant)
        }
    }
}

/// A labelled number, for a row of three or four across a dashboard.
public struct MetricTile: View {
    @Environment(\.faceTheme) private var theme
    private let label: String
    private let value: String
    private let caption: String?

    public init(_ label: String, _ value: String, caption: String? = nil) {
        self.label = label
        self.value = value
        self.caption = caption
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Eyebrow(label)
            Text(value).font(.title3.weight(.semibold)).foregroundStyle(theme.onSurface)
            if let caption {
                Text(caption).font(.caption2).foregroundStyle(theme.onSurfaceVariant)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Key on the left, value on the right. Values are monospaced so a column of them lines up.
public struct KeyValueRow: View {
    @Environment(\.faceTheme) private var theme
    private let key: String
    private let value: String
    private let monospace: Bool

    public init(_ key: String, _ value: String, monospace: Bool = true) {
        self.key = key
        self.value = value
        self.monospace = monospace
    }

    public var body: some View {
        HStack(alignment: .top) {
            Text(key).font(.subheadline).foregroundStyle(theme.onSurfaceVariant)
            Spacer(minLength: 12)
            Text(value)
                .font(monospace ? .faceNumeric : .subheadline)
                .foregroundStyle(theme.onSurface)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 6)
    }
}

/// A hairline, for separating rows inside one card.
public struct HairLine: View {
    @Environment(\.faceTheme) private var theme
    public init() {}
    public var body: some View { Rectangle().fill(theme.outline).frame(height: 1) }
}

/// What a screen shows when there is nothing to show.
public struct EmptyState<Action: View>: View {
    @Environment(\.faceTheme) private var theme
    private let symbol: String
    private let title: String
    private let message: String
    private let action: Action

    public init(
        symbol: String,
        title: String,
        message: String,
        @ViewBuilder action: () -> Action = { EmptyView() }
    ) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.action = action()
    }

    public var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(theme.onSurfaceVariant)
                .padding(16)
                .background(theme.surfaceHigh, in: Circle())
            Text(title).font(.headline).foregroundStyle(theme.onSurface)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(theme.onSurfaceVariant)
                .multilineTextAlignment(.center)
            action.padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 40)
    }
}

/// The per-call breakdown that comes back with every result.
///
/// This is the difference between an integration that reports "match found" and one a
/// developer can profile. It costs a timer per call and it is what turns a support ticket
/// from "recognition is slow" into "templateExtraction is 180 ms on this device".
public struct CallReportCard: View {
    @Environment(\.faceTheme) private var theme
    private let report: CallReport
    @State private var expanded: Bool

    public init(_ report: CallReport, initiallyExpanded: Bool = false) {
        self.report = report
        _expanded = State(initialValue: initiallyExpanded)
    }

    public var body: some View {
        SurfaceCard {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Eyebrow(report.function)
                        Text(report.headline)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(theme.onSurface)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 10)
                    Text(report.totalMs.formatMillis())
                        .font(.faceNumeric)
                        .foregroundStyle(theme.onSurfaceVariant)
                    Image(systemName: "chevron.down")
                        .font(.caption.bold())
                        .foregroundStyle(theme.onSurfaceVariant)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
            }
            .buttonStyle(.plain)

            if expanded {
                let slowest = max(report.steps.map(\.ms).max() ?? 1, 0.001)
                VStack(spacing: 10) {
                    ForEach(Array(report.steps.enumerated()), id: \.offset) { _, step in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(step.ok ? Brand.green : Brand.rose)
                                    .frame(width: 7, height: 7)
                                Text(step.name)
                                    .font(.subheadline)
                                    .foregroundStyle(theme.onSurface)
                                Spacer(minLength: 8)
                                Text(step.ms.formatMillis())
                                    .font(.faceNumeric)
                                    .foregroundStyle(theme.onSurfaceVariant)
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(theme.surfaceHighest)
                                    Capsule()
                                        .fill(step.ok ? theme.primary : Brand.rose)
                                        .frame(width: geo.size.width * CGFloat(step.ms / slowest))
                                }
                            }
                            .frame(height: 4)
                            if !step.detail.isEmpty {
                                Text(step.detail)
                                    .font(.caption)
                                    .foregroundStyle(theme.onSurfaceVariant)
                            }
                        }
                    }
                }
                .padding(.top, 14)
            }
        }
    }
}
