import CoreGraphics
import Foundation
import UIKit
import facefullsdk

/// The shared vocabulary of the Identixia Face SDK.
///
/// Every entry point takes and returns these types, so a caller learns them once. They are
/// deliberately plain: structs, enums and one error. Nothing here holds a native handle
/// except ``FaceImage``, which says so in its name and must be closed.
///
/// This is a direct counterpart of the Android package `com.identixia.facesdk.engine`. The
/// two APIs are kept in step on purpose: a team shipping both platforms should be able to
/// read one and recognise the other.

// MARK: - Errors

public enum FaceSdkErrorCode: String, Sendable {
    case notInitialized
    case licenseInvalid
    case licenseExpired
    case notActivated
    case modelLoadFailed
    case unsupportedCapability
    case invalidImage
    case incompatibleTemplate
    case cameraUnavailable
    case internalError

    static func from(returnCode: Int32) -> FaceSdkErrorCode {
        switch returnCode {
        case FaceFullSDK.err_LICENSE(): return .licenseInvalid
        case FaceFullSDK.err_EXPIRED(): return .licenseExpired
        case FaceFullSDK.err_NOT_ACTIVATED(): return .notActivated
        case FaceFullSDK.err_INIT(): return .modelLoadFailed
        case FaceFullSDK.err_BAD_ARGS(): return .invalidImage
        default: return .internalError
        }
    }
}

/// Thrown for conditions the caller cannot handle as a result.
///
/// "No face", "no match" and "spoof detected" are *not* errors — they are outcomes a correct
/// integration must handle, and they come back as values. This is reserved for a broken
/// engine, a missing licence, or an image the SDK could not read at all.
public struct FaceSdkError: Error, CustomStringConvertible, Sendable {
    public let code: FaceSdkErrorCode
    public let message: String

    public init(_ code: FaceSdkErrorCode, _ message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { message }
}

// MARK: - Images

/// One decoded image, ready for the engine.
///
/// Decoding is not free, so a caller running several operations on the same picture should
/// build one `FaceImage` and pass it to each — detect, then extract, then evaluate — rather
/// than handing the same `UIImage` to three calls and paying three times.
///
/// ```swift
/// let image = try FaceImage(uiImage: photo)
/// defer { image.close() }
/// let faces = try await FaceDetector.detect(image)
/// ```
///
/// Face coordinates always refer to this image's own pixels.
public final class FaceImage {

    internal let frame: FaceFullFrame
    /// The image this was built from, when there was one. Used for crops.
    public let uiImage: UIImage?

    private var closed = false
    private let lock = NSLock()

    internal init(frame: FaceFullFrame, uiImage: UIImage?) {
        self.frame = frame
        self.uiImage = uiImage
    }

    public var width: Int { Int(frame.width()) }
    public var height: Int { Int(frame.height()) }

    /// The image is read immediately; the caller may discard `uiImage` afterwards.
    public convenience init(uiImage: UIImage) throws {
        guard let frame = FaceFullFrame.fromUIImage(uiImage) else {
            throw FaceSdkError(.invalidImage, "Could not read this image")
        }
        self.init(frame: frame, uiImage: uiImage)
    }

    /// A camera frame. Pass a portrait-oriented buffer (as ``FaceCameraController`` does);
    /// bounds are then in the same upright space as the live preview.
    public convenience init(sampleBuffer: CMSampleBuffer) throws {
        guard let frame = FaceFullFrame.fromSampleBuffer(sampleBuffer) else {
            throw FaceSdkError(.invalidImage, "Could not read this camera frame")
        }
        self.init(frame: frame, uiImage: nil)
    }

    public convenience init(jpeg: Data) throws {
        guard let frame = FaceFullFrame.fromJpeg(jpeg) else {
            throw FaceSdkError(.invalidImage, "Could not decode this JPEG")
        }
        self.init(frame: frame, uiImage: nil)
    }

    public convenience init(png: Data) throws {
        guard let frame = FaceFullFrame.fromPng(png) else {
            throw FaceSdkError(.invalidImage, "Could not decode this PNG")
        }
        self.init(frame: frame, uiImage: nil)
    }

    public convenience init(contentsOfFile path: String) throws {
        guard let frame = FaceFullFrame.fromFile(path) else {
            throw FaceSdkError(.invalidImage, "Could not read \(path)")
        }
        self.init(frame: frame, uiImage: nil)
    }

    internal func requireOpen() throws -> FaceFullFrame {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else {
            throw FaceSdkError(.invalidImage, "This FaceImage has been closed")
        }
        return frame
    }

    /// Frees the native handle. Safe to call more than once.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        frame.close()
    }

    deinit {
        // A safety net, not the contract: ARC may run this long after the frame stopped being
        // useful, and on a camera screen that is thirty handles a second.
        if !closed { frame.close() }
    }
}

// MARK: - Observations

/// Head rotation in degrees. A field the engine did not fill in is `nan`.
public struct HeadPose: Sendable, Equatable {
    public let yaw: Float
    public let pitch: Float
    public let roll: Float

    public var isKnown: Bool { !yaw.isNaN && !pitch.isNaN && !roll.isNaN }
}

/// Age and gender, when the caller asked for them.
public struct FaceDemographics: Sendable, Equatable {
    /// -1 when not estimated.
    public let age: Int
    /// Empty when not estimated.
    public let genderLabel: String
}

/// Expression signals, each 0...1 or `nan` when not estimated.
public struct FaceExpression: Sendable, Equatable {
    public let eyesOpen: Float
    public let smile: Float
    public let mouthOpen: Float
}

/// One face found in an image.
///
/// `bounds` is in the coordinates of the ``FaceImage`` it came from. The optional fields are
/// populated only when the matching ``DetectOptions`` flag was set — asking for everything on
/// every frame is the most common cause of a slow live pipeline.
public struct FaceObservation {

    public let bounds: CGRect
    /// Detector confidence, 0...1. This is **not** a recognition or liveness score.
    public let detectionConfidence: Float
    public let pose: HeadPose
    public let demographics: FaceDemographics
    public let expression: FaceExpression
    /// Liveness from the detect pass, or `nan`. ``PassiveLivenessEvaluator`` is the full check.
    public let livenessScore: Float
    /// Image quality, 0...1, or `nan`.
    public let qualityScore: Float
    /// Point pairs in image coordinates. Empty unless landmarks were requested.
    public let landmarks: [CGPoint]

    internal let native: FaceFullHit

    public var area: CGFloat { bounds.width * bounds.height }

    internal init(_ hit: FaceFullHit) {
        bounds = hit.bounds
        detectionConfidence = hit.score
        pose = HeadPose(yaw: hit.yaw, pitch: hit.pitch, roll: hit.roll)
        demographics = FaceDemographics(age: Int(hit.age), genderLabel: hit.genderLabel)
        expression = FaceExpression(eyesOpen: hit.eyesOpen, smile: hit.smile, mouthOpen: hit.mouthOpen)
        livenessScore = hit.liveness
        qualityScore = hit.quality
        landmarks = stride(from: 0, to: max(0, hit.landmarks.count - 1), by: 2).map {
            CGPoint(x: CGFloat(truncating: hit.landmarks[$0]),
                    y: CGFloat(truncating: hit.landmarks[$0 + 1]))
        }
        native = hit
    }
}

// MARK: - Options

/// How hard the passive liveness stack should work.
///
/// ``accuracy`` is the decision-grade default (matches Android ``LivenessRunMode.DEFAULT`` /
/// ``ACCURACY``). ``fast`` is available for preview metering when latency matters more than
/// a verdict — do not use it alone as a KYC decision.
public enum LivenessRunMode: String, Sendable {
    case `default`
    case fast
    case accuracy

    var native: FaceFullSDKLivenessMode {
        switch self {
        case .default, .accuracy: return .accuracy
        case .fast: return .fast
        }
    }
}

/// What one `detect` pass should compute.
///
/// Each flag adds work inside the same call. ``boxesOnly`` is what a live preview wants;
/// ``full`` is for the one frame a user actually captured.
public struct DetectOptions: Sendable {
    public var wantLiveness: Bool
    public var wantQuality: Bool
    public var wantPose: Bool
    public var wantDemographics: Bool
    public var wantExpression: Bool
    public var wantLandmarks: Bool

    public init(
        wantLiveness: Bool = false,
        wantQuality: Bool = false,
        wantPose: Bool = false,
        wantDemographics: Bool = false,
        wantExpression: Bool = false,
        wantLandmarks: Bool = false
    ) {
        self.wantLiveness = wantLiveness
        self.wantQuality = wantQuality
        self.wantPose = wantPose
        self.wantDemographics = wantDemographics
        self.wantExpression = wantExpression
        self.wantLandmarks = wantLandmarks
    }

    public static let boxesOnly = DetectOptions()

    public static let full = DetectOptions(
        wantLiveness: true,
        wantQuality: true,
        wantPose: true,
        wantDemographics: true,
        wantExpression: true,
        wantLandmarks: true
    )

    internal var native: FaceFullDetectConfig {
        let config = FaceFullDetectConfig()
        config.wantLiveness = wantLiveness
        config.livenessMode = LivenessRunMode.accuracy.native
        // The engine's liveness pass produces an ImageQuality anyway, so asking for liveness
        // and not taking the quality is paying for a number and throwing it away.
        config.wantQuality = wantQuality || wantLiveness
        config.wantPose = wantPose
        config.wantAgeGender = wantDemographics
        config.wantExpression = wantExpression
        config.wantLandmarks = wantLandmarks
        return config
    }

    internal var describe: String {
        var parts: [String] = []
        if wantLiveness { parts.append("liveness") }
        if wantQuality || wantLiveness { parts.append("quality") }
        if wantPose { parts.append("pose") }
        if wantDemographics { parts.append("age/gender") }
        if wantExpression { parts.append("expression") }
        if wantLandmarks { parts.append("landmarks") }
        return parts.isEmpty ? "boxes only" : parts.joined(separator: ", ")
    }
}

// MARK: - Policies

/// The thresholds one decision is made against.
///
/// A policy is passed in rather than read from a settings store, so the same build can run a
/// strict policy at a door and a lenient one in a kiosk. `policyId` is carried into the
/// result so an audit log can record which rules produced a decision.
public struct VerificationPolicy: Sendable {
    public var matchThreshold: Float
    public var policyId: String

    public init(matchThreshold: Float = FaceFullSDK.match_THRESHOLD(), policyId: String = "default") {
        self.matchThreshold = matchThreshold
        self.policyId = policyId
    }

    public static let `default` = VerificationPolicy()
}

public struct LivenessPolicy: Sendable {
    public var liveThreshold: Float
    public var policyId: String
    public var mode: LivenessRunMode

    public init(
        liveThreshold: Float = FaceFullSDK.liveness_THRESHOLD(),
        policyId: String = "default",
        mode: LivenessRunMode = .default
    ) {
        self.liveThreshold = liveThreshold
        self.policyId = policyId
        self.mode = mode
    }

    public static let `default` = LivenessPolicy()
}

/// What counts as a usable face. Enrolment and verification usually differ.
public struct QualityProfile: Sendable {
    public var minFaceSizePoints: CGFloat
    public var maxYawDegrees: Float
    public var maxPitchDegrees: Float
    public var maxRollDegrees: Float
    public var minQualityScore: Float
    public var profileId: String

    public init(
        minFaceSizePoints: CGFloat = 80,
        maxYawDegrees: Float = 20,
        maxPitchDegrees: Float = 20,
        maxRollDegrees: Float = 20,
        minQualityScore: Float = 0.3,
        profileId: String = "default"
    ) {
        self.minFaceSizePoints = minFaceSizePoints
        self.maxYawDegrees = maxYawDegrees
        self.maxPitchDegrees = maxPitchDegrees
        self.maxRollDegrees = maxRollDegrees
        self.minQualityScore = minQualityScore
        self.profileId = profileId
    }

    public static let enrollment = QualityProfile(minFaceSizePoints: 120, profileId: "enrollment")
    public static let verification = QualityProfile(profileId: "verification")
}

// MARK: - Results

public enum MatchDecision: String, Sendable { case match, noMatch, inconclusive }

public enum LivenessDecision: String, Sendable { case live, spoof, inconclusive }

public enum QualityIssue: String, Sendable {
    case faceTooSmall
    case excessiveHeadRotation
    case lowQualityScore
    case multipleFaces
    case noFace
}

public struct FaceQualityResult: Sendable {
    public let acceptable: Bool
    public let issues: [QualityIssue]
    public let qualityScore: Float
    public let profileId: String

    public init(
        acceptable: Bool,
        issues: [QualityIssue],
        qualityScore: Float,
        profileId: String
    ) {
        self.acceptable = acceptable
        self.issues = issues
        self.qualityScore = qualityScore
        self.profileId = profileId
    }
}

/// A face template.
///
/// The bytes are opaque and only comparable by this SDK, at the model version recorded in
/// `modelId`. Storing them is the application's job; so is deleting them.
public struct FaceTemplate: Sendable, Equatable {
    public let bytes: Data
    public let modelId: String
    public let formatVersion: Int

    internal init(bytes: Data, modelId: String, formatVersion: Int) {
        self.bytes = bytes
        self.modelId = modelId
        self.formatVersion = formatVersion
    }

    public var size: Int { bytes.count }
}

public struct VerificationResult: Sendable {
    public let decision: MatchDecision
    /// 0...1, or -1 when no comparison could be made.
    public let similarityScore: Float
    public let appliedThreshold: Float
    public let policyId: String
    public let qualityIssues: [QualityIssue]
    public let report: CallReport
    public let probeTemplate: FaceTemplate?
    public let face: FaceObservation?
    public let quality: FaceQualityResult?
    public let referenceFace: FaceObservation?

    public var matched: Bool { decision == .match }

    public init(
        decision: MatchDecision,
        similarityScore: Float,
        appliedThreshold: Float,
        policyId: String,
        qualityIssues: [QualityIssue] = [],
        report: CallReport,
        probeTemplate: FaceTemplate? = nil,
        face: FaceObservation? = nil,
        quality: FaceQualityResult? = nil,
        referenceFace: FaceObservation? = nil
    ) {
        self.decision = decision
        self.similarityScore = similarityScore
        self.appliedThreshold = appliedThreshold
        self.policyId = policyId
        self.qualityIssues = qualityIssues
        self.report = report
        self.probeTemplate = probeTemplate
        self.face = face
        self.quality = quality
        self.referenceFace = referenceFace
    }
}

public struct ComparisonResult: Sendable {
    public let decision: MatchDecision
    public let similarityScore: Float
    public let appliedThreshold: Float
    public let policyId: String
    public let report: CallReport

    public var matched: Bool { decision == .match }

    public init(
        decision: MatchDecision,
        similarityScore: Float,
        appliedThreshold: Float,
        policyId: String,
        report: CallReport
    ) {
        self.decision = decision
        self.similarityScore = similarityScore
        self.appliedThreshold = appliedThreshold
        self.policyId = policyId
        self.report = report
    }
}

public struct ImageMatchResult: Sendable {
    public let similarityScore: Float
    public let probeFace: FaceObservation?
    public let referenceFace: FaceObservation?
    public let report: CallReport

    public init(
        similarityScore: Float,
        probeFace: FaceObservation?,
        referenceFace: FaceObservation?,
        report: CallReport
    ) {
        self.similarityScore = similarityScore
        self.probeFace = probeFace
        self.referenceFace = referenceFace
        self.report = report
    }
}

public struct IdvCheckResult: Sendable {
    public let liveness: LivenessResult?
    public let verification: VerificationResult?
    public let passed: Bool
    public let report: CallReport

    public init(
        liveness: LivenessResult?,
        verification: VerificationResult?,
        passed: Bool,
        report: CallReport
    ) {
        self.liveness = liveness
        self.verification = verification
        self.passed = passed
        self.report = report
    }
}

public struct LivenessResult: Sendable {
    public let decision: LivenessDecision
    /// 0...1, or `nan` when the engine returned no score.
    public let score: Float
    public let appliedThreshold: Float
    public let policyId: String
    public let qualityScore: Float
    public let failureReasons: [QualityIssue]
    public let report: CallReport

    public var isLive: Bool { decision == .live }

    public init(
        decision: LivenessDecision,
        score: Float,
        appliedThreshold: Float,
        policyId: String,
        qualityScore: Float,
        failureReasons: [QualityIssue] = [],
        report: CallReport
    ) {
        self.decision = decision
        self.score = score
        self.appliedThreshold = appliedThreshold
        self.policyId = policyId
        self.qualityScore = qualityScore
        self.failureReasons = failureReasons
        self.report = report
    }
}

// MARK: - SDK status

public enum SdkStatus: String, Sendable {
    case notInitialized
    case initializing
    case ready
    case licenseProblem
    case failed
}

public struct SdkCapabilities: Sendable {
    public let detection: Bool
    public let recognition: Bool
    public let passiveLiveness: Bool
    public let tracking: Bool
    public let activeLiveness: Bool

    public static let none = SdkCapabilities(
        detection: false,
        recognition: false,
        passiveLiveness: false,
        tracking: false,
        activeLiveness: false
    )
}

public struct SdkVersionInfo: Sendable {
    public let sdkVersion: String
    public let modelId: String
    public let templateFormatVersion: Int
    public let templateSizeBytes: Int
}

public struct LicenseInfo: Sendable {
    public let licensed: Bool
    public let level: Int
    public let levelName: String
    public let recognition: Bool
    public let liveness: Bool
    public let label: String

    public var summary: String {
        if !licensed { return "Not licensed" }
        if !label.isEmpty { return label }
        if recognition && liveness { return "Recognition + liveness" }
        if recognition { return "Recognition only" }
        if liveness { return "Liveness only" }
        return levelName
    }

    public static let none = LicenseInfo(
        licensed: false, level: -1, levelName: "None",
        recognition: false, liveness: false, label: "Not licensed"
    )

    internal static func parse(_ json: String?) -> LicenseInfo {
        guard
            let data = json?.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .none }
        return LicenseInfo(
            licensed: object["licensed"] as? Bool ?? false,
            level: object["level"] as? Int ?? -1,
            levelName: object["levelName"] as? String ?? "None",
            recognition: object["recognition"] as? Bool ?? false,
            liveness: object["liveness"] as? Bool ?? false,
            label: object["label"] as? String ?? ""
        )
    }
}

// MARK: - Formatting

public extension Float {
    /// Two decimals with a dot, whatever the device locale, so scores line up in a column.
    func formatScore() -> String {
        isNaN ? "—" : String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), self)
    }
}

public extension Double {
    /// `12.4 ms`, or `1.24 s` once a call runs past a second.
    func formatMillis() -> String {
        let posix = Locale(identifier: "en_US_POSIX")
        return self >= 1000
            ? String(format: "%.2f s", locale: posix, self / 1000)
            : String(format: "%.1f ms", locale: posix, self)
    }
}
