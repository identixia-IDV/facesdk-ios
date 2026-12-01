import Foundation

/// One timed engine call. `ok` is false for the step that stopped the operation.
public struct CallStep: Sendable, Codable {
    public let name: String
    public let ms: Double
    public let detail: String
    public let ok: Bool

    public init(name: String, ms: Double, detail: String, ok: Bool = true) {
        self.name = name
        self.ms = ms
        self.detail = detail
        self.ok = ok
    }
}

/// What the SDK actually did, returned alongside every result.
///
/// This is the difference between an integration that reports "match found" and one a
/// developer can profile: the entry points that ran, in order, what each returned and where
/// the time went. It costs a timer per call, and it is what turns a support ticket from
/// "recognition is slow" into "templateExtraction is 180 ms on this device".
///
/// Reports are cheap to keep. Encode one and store it beside an enrolment to know, later,
/// exactly how that record was produced.
public struct CallReport: Sendable, Codable {
    public let function: String
    public let steps: [CallStep]
    public let headline: String
    public let success: Bool
    public let finishedAt: Date

    public init(
        function: String,
        steps: [CallStep],
        headline: String,
        success: Bool = true,
        finishedAt: Date = Date()
    ) {
        self.function = function
        self.steps = steps
        self.headline = headline
        self.success = success
        self.finishedAt = finishedAt
    }

    public var totalMs: Double { steps.reduce(0) { $0 + $1.ms } }

    public var progress: String {
        if success { return "\(steps.count) of \(steps.count) steps" }
        let done = steps.filter(\.ok).count
        let stopped = steps.first { !$0.ok }?.name ?? "start"
        return "\(done) of \(steps.count) · stopped at \(stopped)"
    }

    public func toJSON() -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func fromJSON(_ raw: String?) -> CallReport? {
        guard let data = raw?.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(CallReport.self, from: data)
    }

    internal static let empty = CallReport(function: "", steps: [], headline: "")
}

/// Collects ``CallStep``s while one operation runs.
///
/// Not thread safe, which is fine: an operation runs start to finish on the engine's own
/// queue. A report is built at each return site rather than up front, so a report that comes
/// back from a failure holds the steps that had actually run by the time it gave up.
internal final class CallRecorder {

    private let function: String
    private var steps: [CallStep] = []

    init(_ function: String) {
        self.function = function
    }

    @discardableResult
    func step<T>(
        _ name: String,
        ok: (T) -> Bool = { _ in true },
        detail: (T) -> String,
        _ body: () throws -> T
    ) rethrows -> T {
        let started = DispatchTime.now().uptimeNanoseconds
        let value = try body()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        steps.append(CallStep(name: name, ms: ms, detail: detail(value), ok: ok(value)))
        return value
    }

    /// A step that took no measurable engine time, such as applying a threshold.
    func note(_ name: String, _ detail: String, ok: Bool = true) {
        steps.append(CallStep(name: name, ms: 0, detail: detail, ok: ok))
    }

    func done(_ headline: String) -> CallReport {
        CallReport(function: function, steps: steps, headline: headline, success: true)
    }

    func failed(_ headline: String) -> CallReport {
        CallReport(function: function, steps: steps, headline: headline, success: false)
    }
}
