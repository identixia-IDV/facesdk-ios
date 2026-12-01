import Foundation
import facefullsdk

/// Passive liveness: is this a real face in front of the camera, or a picture of one.
///
/// Passive means no blinking, no head turns and no instructions — the score comes from a
/// single frame, so it works on a user who does not know they are being checked and cannot be
/// defeated by rehearsing a movement.
///
/// A score the engine could not produce comes back as ``LivenessDecision/inconclusive`` with a
/// `nan` score. Treating "could not tell" as "spoof" turns a dark room into an accusation.
public enum PassiveLivenessEvaluator {

    /// Scores one already-detected face.
    public static func evaluate(
        _ image: FaceImage,
        face: FaceObservation,
        policy: LivenessPolicy = .default
    ) async throws -> LivenessResult {
        try await IdentixiaFaceSdk.engineAsyncThrowing {
            let recorder = CallRecorder("checkLiveness")
            try IdentixiaFaceSdk.requireLiveness()
            let frame = try image.requireOpen()

            let native = recorder.step(
                "checkLiveness",
                ok: { $0.ok },
                detail: { "\($0.score.formatScore()) · quality \($0.quality.formatScore())" }
            ) {
                FaceFullSDK.checkLivenessFrame(frame, face: face.native, mode: LivenessRunMode.native)
            }

            return result(score: native.score, quality: native.quality, policy: policy, recorder: recorder)
        }
    }

    /// Detects first, then scores the largest face.
    public static func evaluate(
        _ image: FaceImage,
        policy: LivenessPolicy = .default
    ) async throws -> LivenessResult {
        try await IdentixiaFaceSdk.engineAsyncThrowing {
            let recorder = CallRecorder("checkLiveness")
            try IdentixiaFaceSdk.requireLiveness()

            let faces = try recorder.step(
                "detect",
                ok: { !$0.isEmpty },
                detail: { $0.count == 1 ? "1 face" : "\($0.count) faces" }
            ) {
                try FaceDetector.detectBlocking(image, options: .boxesOnly)
            }

            guard let face = faces.first else {
                return LivenessResult(
                    decision: .inconclusive,
                    score: .nan,
                    appliedThreshold: policy.liveThreshold,
                    policyId: policy.policyId,
                    qualityScore: .nan,
                    failureReasons: [.noFace],
                    report: recorder.failed("No face found")
                )
            }

            let frame = try image.requireOpen()
            let native = recorder.step(
                "checkLiveness",
                ok: { $0.ok },
                detail: { "\($0.score.formatScore()) · quality \($0.quality.formatScore())" }
            ) {
                FaceFullSDK.checkLivenessFrame(frame, face: face.native, mode: LivenessRunMode.native)
            }

            return result(score: native.score, quality: native.quality, policy: policy, recorder: recorder)
        }
    }

    private static func result(
        score: Float,
        quality: Float,
        policy: LivenessPolicy,
        recorder: CallRecorder
    ) -> LivenessResult {
        let decision: LivenessDecision
        if score.isNaN { decision = .inconclusive }
        else if score >= policy.liveThreshold { decision = .live }
        else { decision = .spoof }

        let headline: String
        switch decision {
        case .live:
            headline = "Live · \(score.formatScore()) ≥ \(policy.liveThreshold.formatScore())"
        case .spoof:
            headline = "Not live · \(score.formatScore()) < \(policy.liveThreshold.formatScore())"
        case .inconclusive:
            headline = "Liveness returned no score"
        }

        return LivenessResult(
            decision: decision,
            score: score,
            appliedThreshold: policy.liveThreshold,
            policyId: policy.policyId,
            qualityScore: quality,
            failureReasons: [],
            report: decision == .inconclusive ? recorder.failed(headline) : recorder.done(headline)
        )
    }
}
