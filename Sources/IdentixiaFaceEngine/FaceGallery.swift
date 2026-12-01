import Foundation

/// One subject in a gallery, as the caller knows them.
public struct GallerySubject: Sendable {
    /// The application's own identifier. The SDK never invents one.
    public let subjectId: String
    public let templates: [FaceTemplate]
    /// Anything the caller wants back with a hit — a display name, a badge number.
    public let tag: String

    public init(subjectId: String, templates: [FaceTemplate], tag: String = "") {
        self.subjectId = subjectId
        self.templates = templates
        self.tag = tag
    }
}

/// One ranked hit from a 1:N search.
public struct GalleryCandidate: Sendable {
    public let subjectId: String
    public let tag: String
    public let similarity: Float

    public init(subjectId: String, tag: String, similarity: Float) {
        self.subjectId = subjectId
        self.tag = tag
        self.similarity = similarity
    }
}

public struct IdentificationResult: Sendable {
    /// Highest similarity first. Empty when nothing reached the threshold.
    public let candidates: [GalleryCandidate]
    public let appliedThreshold: Float
    public let policyId: String
    public let gallerySize: Int
    public let report: CallReport

    public var best: GalleryCandidate? { candidates.first }
    public var identified: Bool { !candidates.isEmpty }

    public init(
        candidates: [GalleryCandidate],
        appliedThreshold: Float,
        policyId: String,
        gallerySize: Int,
        report: CallReport
    ) {
        self.candidates = candidates
        self.appliedThreshold = appliedThreshold
        self.policyId = policyId
        self.gallerySize = gallerySize
        self.report = report
    }
}

/// An in-memory index for one-to-many search.
///
/// The SDK deliberately does not persist anything. Templates are biometric data, and where
/// they live, how long they are kept and who can delete them are decisions that belong to the
/// application and its operator, not to a library that quietly creates a database of people.
/// Load this from your own store at start-up and keep it in step.
///
/// ```swift
/// let gallery = FaceGallery()
/// gallery.add(GallerySubject(subjectId: "staff-412", templates: [template], tag: "Amara Okafor"))
/// let result = try await gallery.identify(probe, policy: VerificationPolicy(matchThreshold: 0.82))
/// ```
///
/// A search returns no candidate rather than the least-bad one: "nobody here matches" is an
/// answer a correct system has to be able to give.
public final class FaceGallery: @unchecked Sendable {

    private var subjects: [GallerySubject] = []
    private let lock = NSLock()

    public init() {}

    public var size: Int {
        lock.lock(); defer { lock.unlock() }
        return subjects.count
    }

    public func add(_ subject: GallerySubject) {
        lock.lock(); defer { lock.unlock() }
        subjects.removeAll { $0.subjectId == subject.subjectId }
        subjects.append(subject)
    }

    public func addAll(_ all: [GallerySubject]) { all.forEach(add) }

    @discardableResult
    public func remove(subjectId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let before = subjects.count
        subjects.removeAll { $0.subjectId == subjectId }
        return subjects.count != before
    }

    public func get(subjectId: String) -> GallerySubject? {
        lock.lock(); defer { lock.unlock() }
        return subjects.first { $0.subjectId == subjectId }
    }

    public func snapshot() -> [GallerySubject] {
        lock.lock(); defer { lock.unlock() }
        return subjects
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        subjects.removeAll()
    }

    /// Detects the largest face in `probeImage`, extracts a template, then ``identify(_:policy:maxCandidates:)``.
    ///
    /// Convenience for capture screens that have a frame but not a stored probe template yet.
    /// Optional gates default **off** so existing call sites keep the same decisions.
    public func identify(
        probeImage: FaceImage,
        policy: VerificationPolicy = .default,
        maxCandidates: Int = FaceGallery.defaultMaxCandidates,
        profile: QualityProfile = .verification,
        requireAcceptableQuality: Bool = false,
        rejectMultipleFaces: Bool = false
    ) async throws -> IdentificationResult {
        let everyone = snapshot()
        return try await IdentixiaFaceSdk.engineAsyncThrowing {
            let recorder = CallRecorder("identifyImage")
            try IdentixiaFaceSdk.requireRecognition()

            let faces = try recorder.step(
                "detect",
                ok: { !$0.isEmpty },
                detail: { $0.count == 1 ? "1 face" : "\($0.count) faces" }
            ) {
                try FaceDetector.detectBlocking(
                    probeImage,
                    options: DetectOptions(wantQuality: true, wantPose: true)
                )
            }

            guard let face = faces.first else {
                return IdentificationResult(
                    candidates: [],
                    appliedThreshold: policy.matchThreshold,
                    policyId: policy.policyId,
                    gallerySize: everyone.count,
                    report: recorder.failed("No face in the probe image")
                )
            }

            if rejectMultipleFaces, faces.count > 1 {
                return IdentificationResult(
                    candidates: [],
                    appliedThreshold: policy.matchThreshold,
                    policyId: policy.policyId,
                    gallerySize: everyone.count,
                    report: recorder.failed("More than one face in the probe image")
                )
            }

            let quality = FaceQualityEvaluator.evaluate(face, profile: profile, faceCount: faces.count)
            recorder.note(
                "quality",
                quality.acceptable ? "acceptable" : quality.issues.map(\.rawValue).joined(separator: ", "),
                ok: quality.acceptable
            )

            if requireAcceptableQuality, !quality.acceptable {
                return IdentificationResult(
                    candidates: [],
                    appliedThreshold: policy.matchThreshold,
                    policyId: policy.policyId,
                    gallerySize: everyone.count,
                    report: recorder.failed("Probe face did not meet quality profile \(profile.profileId)")
                )
            }

            guard let probe = try? FaceRecognizer.extractBlocking(probeImage, face: face) else {
                return IdentificationResult(
                    candidates: [],
                    appliedThreshold: policy.matchThreshold,
                    policyId: policy.policyId,
                    gallerySize: everyone.count,
                    report: recorder.failed("Could not extract a template from the probe")
                )
            }

            return try Self.identifyBlocking(
                probe: probe,
                everyone: everyone,
                policy: policy,
                maxCandidates: maxCandidates,
                recorder: recorder
            )
        }
    }

    /// Searches every subject and returns those at or above the policy threshold.
    ///
    /// `maxCandidates` caps the returned list, not the comparison — every template is
    /// compared, so a caller can raise the cap without re-running the search.
    public func identify(
        _ probe: FaceTemplate,
        policy: VerificationPolicy = .default,
        maxCandidates: Int = FaceGallery.defaultMaxCandidates
    ) async throws -> IdentificationResult {
        let everyone = snapshot()
        return try await IdentixiaFaceSdk.engineAsyncThrowing {
            try Self.identifyBlocking(
                probe: probe,
                everyone: everyone,
                policy: policy,
                maxCandidates: maxCandidates,
                recorder: CallRecorder("identify")
            )
        }
    }

    private static func identifyBlocking(
        probe: FaceTemplate,
        everyone: [GallerySubject],
        policy: VerificationPolicy,
        maxCandidates: Int,
        recorder: CallRecorder
    ) throws -> IdentificationResult {
        try IdentixiaFaceSdk.requireRecognition()

        let ranked = try recorder.step(
            "compareTemplates",
            detail: { "\(everyone.count) enrolled · \($0.count) at or above threshold" }
        ) {
            try everyone.compactMap { subject -> GalleryCandidate? in
                // A subject enrolled from several samples keeps its best score.
                let scores = try subject.templates
                    .filter(FaceRecognizer.checkCompatibility)
                    .map { try FaceRecognizer.compareBlocking(probe, $0) }
                guard let best = scores.max() else { return nil }
                return GalleryCandidate(subjectId: subject.subjectId, tag: subject.tag, similarity: best)
            }
            .filter { $0.similarity >= policy.matchThreshold }
            .sorted { $0.similarity > $1.similarity }
        }

        let headline: String
        if everyone.isEmpty {
            headline = "The gallery is empty — nothing to search"
        } else if let first = ranked.first {
            let who = first.tag.isEmpty ? first.subjectId : first.tag
            headline = "\(who) at \(first.similarity.formatScore())"
        } else {
            headline = "No subject reached \(policy.matchThreshold.formatScore())"
        }

        return IdentificationResult(
            candidates: Array(ranked.prefix(maxCandidates)),
            appliedThreshold: policy.matchThreshold,
            policyId: policy.policyId,
            gallerySize: everyone.count,
            report: recorder.done(headline)
        )
    }

    /// Every subject's score, including those below the threshold.
    ///
    /// For a review screen that has to show how close the near misses were. Do not use it to
    /// make a decision — that is what ``identify(_:policy:maxCandidates:)`` is for.
    public func rankAll(_ probe: FaceTemplate) async throws -> [GalleryCandidate] {
        let everyone = snapshot()
        return try await IdentixiaFaceSdk.engineAsyncThrowing {
            try IdentixiaFaceSdk.requireRecognition()
            return try everyone.compactMap { subject -> GalleryCandidate? in
                let scores = try subject.templates
                    .filter(FaceRecognizer.checkCompatibility)
                    .map { try FaceRecognizer.compareBlocking(probe, $0) }
                guard let best = scores.max() else { return nil }
                return GalleryCandidate(subjectId: subject.subjectId, tag: subject.tag, similarity: best)
            }
            .sorted { $0.similarity > $1.similarity }
        }
    }

    public static let defaultMaxCandidates = 10
}

/// What an enrolment session decided about one submitted sample.
public enum SampleOutcome: Sendable {
    case accepted(template: FaceTemplate, collected: Int, required: Int)
    case rejected(issues: [QualityIssue], reason: String)
}

public struct EnrollmentResult: Sendable {
    public let templates: [FaceTemplate]
    /// Subjects already in the gallery that this face also matches, highest first.
    public let duplicates: [GalleryCandidate]
    public let report: CallReport
}

/// Collecting enough good samples to enrol someone.
///
/// The session returns templates for the caller to store; it does not write anything itself
/// and it does not know the person's name. Rejecting a poor sample at capture time is far
/// cheaper than discovering at a door, months later, that an enrolment was made from a
/// blurred frame.
///
/// Not thread safe: drive it from one capture screen.
public final class EnrollmentSession {

    private let requiredSamples: Int
    private let profile: QualityProfile
    private let policy: VerificationPolicy
    private let gallery: FaceGallery?
    private var collected: [FaceTemplate] = []
    private let recorder = CallRecorder("enroll")

    public init(
        requiredSamples: Int = 1,
        profile: QualityProfile = .enrollment,
        policy: VerificationPolicy = .default,
        gallery: FaceGallery? = nil
    ) {
        self.requiredSamples = requiredSamples
        self.profile = profile
        self.policy = policy
        self.gallery = gallery
    }

    public var progress: (collected: Int, required: Int) { (collected.count, requiredSamples) }
    public var isComplete: Bool { collected.count >= requiredSamples }

    public func addSample(_ image: FaceImage) async throws -> SampleOutcome {
        try await IdentixiaFaceSdk.engineAsyncThrowing {
            try IdentixiaFaceSdk.requireRecognition()

            let faces = try FaceDetector.detectBlocking(
                image,
                options: DetectOptions(wantQuality: true, wantPose: true)
            )
            if faces.isEmpty {
                return .rejected(issues: [.noFace], reason: "No face found. Use a clear, front-facing photo.")
            }
            if faces.count > 1 {
                return .rejected(
                    issues: [.multipleFaces],
                    reason: "\(faces.count) faces found. Enrol one person at a time."
                )
            }

            let face = faces[0]
            let quality = FaceQualityEvaluator.evaluate(face, profile: self.profile, faceCount: faces.count)
            guard quality.acceptable else {
                return .rejected(issues: quality.issues, reason: Self.describe(quality.issues))
            }

            guard let template = try? FaceRecognizer.extractBlocking(image, face: face) else {
                return .rejected(
                    issues: [],
                    reason: "Could not read this face. Use a clear, front-facing photo."
                )
            }

            self.collected.append(template)
            self.recorder.note("sample \(self.collected.count)", "\(template.size) bytes")
            return .accepted(
                template: template,
                collected: self.collected.count,
                required: self.requiredSamples
            )
        }
    }

    /// Throws when called before any sample was accepted.
    public func finish() async throws -> EnrollmentResult {
        guard let first = collected.first else {
            throw FaceSdkError(.invalidImage, "No samples were accepted")
        }
        var duplicates: [GalleryCandidate] = []
        if let gallery {
            duplicates = try await gallery.rankAll(first)
                .filter { $0.similarity >= policy.matchThreshold }
        }
        if !duplicates.isEmpty {
            recorder.note(
                "duplicateCheck",
                duplicates
                    .map { "\($0.tag.isEmpty ? $0.subjectId : $0.tag) \($0.similarity.formatScore())" }
                    .joined(separator: ", ")
            )
        }
        let headline = duplicates.isEmpty
            ? "\(collected.count) sample(s) accepted"
            : "\(collected.count) sample(s) accepted · also matches \(duplicates.count) enrolled"
        return EnrollmentResult(
            templates: collected,
            duplicates: duplicates,
            report: recorder.done(headline)
        )
    }

    public func cancel() { collected.removeAll() }

    private static func describe(_ issues: [QualityIssue]) -> String {
        if issues.contains(.faceTooSmall) { return "Move closer to the camera." }
        if issues.contains(.excessiveHeadRotation) { return "Look straight at the camera." }
        if issues.contains(.lowQualityScore) { return "Find better light and hold still." }
        return "This sample was not good enough to enrol."
    }
}
