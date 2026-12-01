import Foundation

/// Combined on-device IDV selfie step: optional passive liveness, then 1:1 verify.
///
/// Sequences the existing public APIs the way most KYC apps already do by hand, with one
/// spanning ``CallReport``. It does not change ``FaceRecognizer/verify`` or
/// ``PassiveLivenessEvaluator`` behaviour.
///
/// Optional quality / multi-face gates default **off** so decisions match calling those APIs
/// in order without gates.
///
/// Calls public APIs **sequentially** (each acquires and releases the engine queue) so this
/// never nests `engineAsync` and cannot deadlock.
public enum FaceIdvCheck {

    public static func verifyAgainstTemplate(
        probeImage: FaceImage,
        reference: FaceTemplate,
        verificationPolicy: VerificationPolicy = .default,
        livenessPolicy: LivenessPolicy = .default,
        profile: QualityProfile = .verification,
        requireLiveness: Bool = true,
        requireAcceptableQuality: Bool = false,
        rejectMultipleFaces: Bool = false
    ) async throws -> IdvCheckResult {
        try await run(
            probeImage: probeImage,
            livenessPolicy: livenessPolicy,
            requireLiveness: requireLiveness
        ) {
            try await FaceRecognizer.verify(
                probeImage,
                against: reference,
                policy: verificationPolicy,
                profile: profile,
                requireAcceptableQuality: requireAcceptableQuality,
                rejectMultipleFaces: rejectMultipleFaces
            )
        }
    }

    public static func verifyAgainstImage(
        probeImage: FaceImage,
        referenceImage: FaceImage,
        verificationPolicy: VerificationPolicy = .default,
        livenessPolicy: LivenessPolicy = .default,
        profile: QualityProfile = .verification,
        requireLiveness: Bool = true,
        requireAcceptableQuality: Bool = false,
        rejectMultipleFaces: Bool = false
    ) async throws -> IdvCheckResult {
        try await run(
            probeImage: probeImage,
            livenessPolicy: livenessPolicy,
            requireLiveness: requireLiveness
        ) {
            try await FaceRecognizer.verify(
                probeImage: probeImage,
                against: referenceImage,
                policy: verificationPolicy,
                profile: profile,
                requireAcceptableQuality: requireAcceptableQuality,
                rejectMultipleFaces: rejectMultipleFaces
            )
        }
    }

    private static func run(
        probeImage: FaceImage,
        livenessPolicy: LivenessPolicy,
        requireLiveness: Bool,
        verify: () async throws -> VerificationResult
    ) async throws -> IdvCheckResult {
        let recorder = CallRecorder("idvCheck")

        let liveness: LivenessResult?
        if requireLiveness {
            let live = try await PassiveLivenessEvaluator.evaluate(probeImage, policy: livenessPolicy)
            recorder.note(
                "liveness",
                "\(live.decision.rawValue) · \(live.score.formatScore())",
                ok: live.isLive
            )
            liveness = live
        } else {
            liveness = nil
        }

        if requireLiveness, liveness?.isLive != true {
            let headline = liveness.flatMap { live in
                live.report.headline.isEmpty ? nil : live.report.headline
            } ?? "Liveness did not pass"
            return IdvCheckResult(
                liveness: liveness,
                verification: nil,
                passed: false,
                report: recorder.failed(headline)
            )
        }

        let verification = try await verify()
        recorder.note("verify", verification.decision.rawValue, ok: verification.matched)
        return IdvCheckResult(
            liveness: liveness,
            verification: verification,
            passed: verification.matched,
            report: verification.matched
                ? recorder.done("IDV passed · \(verification.similarityScore.formatScore())")
                : recorder.failed(
                    verification.report.headline.isEmpty ? "IDV did not pass" : verification.report.headline
                )
        )
    }
}
