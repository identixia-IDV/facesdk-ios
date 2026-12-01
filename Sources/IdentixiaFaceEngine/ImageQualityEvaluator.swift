import Foundation
import facefullsdk

/// Image quality for a face (0...1), or NaN.
///
/// Prefer ``LivenessResult/qualityScore`` after ``PassiveLivenessEvaluator`` — Luxand returns
/// quality on the same `"Liveness"` attribute pass. Use this only when you need quality
/// without a liveness decision (it still runs that full attribute pass).
///
/// Bridge note: iOS `FaceFullSDK` has no `checkImageQuality` entry point. Quality is read from
/// ``FaceFullSDK/checkLivenessFrame(_:face:mode:)``'s `quality` field (same underlying pass as
/// Android's `checkImageQuality`).
public enum ImageQualityEvaluator {

    /// Quality 0...1 for an already-detected face, or NaN.
    public static func score(
        _ image: FaceImage,
        face: FaceObservation
    ) async throws -> Float {
        try await IdentixiaFaceSdk.engineAsyncThrowing {
            try IdentixiaFaceSdk.requireReady()
            return try qualityBlocking(image, face: face)
        }
    }

    /// Detects the largest face, then scores its image quality.
    public static func score(_ image: FaceImage) async throws -> Float {
        try await IdentixiaFaceSdk.engineAsyncThrowing {
            try IdentixiaFaceSdk.requireReady()
            let face = try FaceDetector.detectBlocking(image, options: .boxesOnly).first
            guard let face else { return Float.nan }
            return try qualityBlocking(image, face: face)
        }
    }

    /// Same as ``score(_:face:)``, with a ``CallReport`` for timing.
    public static func scoreWithReport(
        _ image: FaceImage,
        face: FaceObservation
    ) async throws -> (Float, CallReport) {
        try await IdentixiaFaceSdk.engineAsyncThrowing {
            try IdentixiaFaceSdk.requireReady()
            let recorder = CallRecorder("checkImageQuality")
            let value = try recorder.step(
                "checkImageQuality",
                ok: { !$0.isNaN },
                detail: { $0.isNaN ? "no score" : $0.formatScore() }
            ) { try qualityBlocking(image, face: face) }
            let report = value.isNaN
                ? recorder.failed("No image quality score")
                : recorder.done("Image quality · \(value.formatScore())")
            return (value, report)
        }
    }

    private static func qualityBlocking(
        _ image: FaceImage,
        face: FaceObservation
    ) throws -> Float {
        let frame = try image.requireOpen()
        let result = FaceFullSDK.checkLivenessFrame(
            frame,
            face: face.native,
            mode: LivenessRunMode.default.native
        )
        return result.quality
    }
}
