import CoreGraphics
import Foundation
import facefullsdk

/// Finding faces, and deciding whether one is good enough to use.
///
/// Detection confidence is not recognition confidence and not a liveness score. A face can be
/// detected with complete certainty and still be a photograph of someone else.
public enum FaceDetector {

    /// Every face in `image`, largest first.
    public static func detect(
        _ image: FaceImage,
        options: DetectOptions = .boxesOnly
    ) async throws -> [FaceObservation] {
        try await IdentixiaFaceSdk.engineAsyncThrowing {
            try detectBlocking(image, options: options)
        }
    }

    /// The largest face, or nil when there is none.
    ///
    /// "Largest" is the usual proxy for "the person in front of the camera", which is why it
    /// is offered — but an operation that must be about one specific person should check the
    /// count rather than accept whoever happens to be nearest.
    public static func detectLargest(
        _ image: FaceImage,
        options: DetectOptions = .boxesOnly
    ) async throws -> FaceObservation? {
        try await detect(image, options: options).max { $0.area < $1.area }
    }

    /// The non-suspending form, for a camera callback.
    ///
    /// A frame handler cannot await, and wrapping ``detect(_:options:)`` in a semaphore there
    /// would park the capture thread inside the engine queue — which is how a preview ends up
    /// seconds behind the person in front of it. This takes the queue directly and returns on
    /// the thread it was called from.
    ///
    /// Anywhere else, use ``detect(_:options:)``.
    public static func detectBlocking(
        _ image: FaceImage,
        options: DetectOptions = .boxesOnly
    ) throws -> [FaceObservation] {
        try IdentixiaFaceSdk.requireReady()
        let frame = try image.requireOpen()
        let config = options.native
        if config.wantLiveness, !IdentixiaFaceSdk.capabilities().passiveLiveness {
            config.wantLiveness = false
        }
        return FaceFullSDK.detect(frame, config: config)
            .map(FaceObservation.init)
            .sorted { $0.area > $1.area }
    }

    /// Landmark points for one face, in `image` coordinates.
    ///
    /// Equivalent to detecting with `wantLandmarks`, for a caller that already has the
    /// observation and wants the points without paying for a second full detect.
    public static func landmarks(
        _ image: FaceImage,
        face: FaceObservation
    ) async throws -> [CGPoint] {
        try await IdentixiaFaceSdk.engineAsyncThrowing {
            try IdentixiaFaceSdk.requireReady()
            let frame = try image.requireOpen()
            let raw = FaceFullSDK.landmarks(for: frame, face: face.native)
            return stride(from: 0, to: max(0, raw.count - 1), by: 2).map {
                CGPoint(x: CGFloat(truncating: raw[$0]), y: CGFloat(truncating: raw[$0 + 1]))
            }
        }
    }
}

/// Whether a face is usable, and what is wrong when it is not.
///
/// The issues are the point. "Rejected" sends a user round the same failing loop; "move
/// closer" ends it. Only measurements the engine actually produced are judged — a profile
/// that asks about pose on an observation detected without `wantPose` does not invent a
/// verdict, it leaves pose unchecked.
public enum FaceQualityEvaluator {

    /// Judges one already-detected face against `profile`.
    public static func evaluate(
        _ face: FaceObservation,
        profile: QualityProfile = .verification,
        faceCount: Int = 1
    ) -> FaceQualityResult {
        var issues: [QualityIssue] = []

        if faceCount == 0 { issues.append(.noFace) }
        if faceCount > 1 { issues.append(.multipleFaces) }

        if min(face.bounds.width, face.bounds.height) < profile.minFaceSizePoints {
            issues.append(.faceTooSmall)
        }

        let rotated = exceeds(face.pose.yaw, profile.maxYawDegrees)
            || exceeds(face.pose.pitch, profile.maxPitchDegrees)
            || exceeds(face.pose.roll, profile.maxRollDegrees)
        if rotated { issues.append(.excessiveHeadRotation) }

        if !face.qualityScore.isNaN, face.qualityScore < profile.minQualityScore {
            issues.append(.lowQualityScore)
        }

        return FaceQualityResult(
            acceptable: issues.isEmpty,
            issues: issues,
            qualityScore: face.qualityScore,
            profileId: profile.profileId
        )
    }

    /// Detects with the flags this profile needs, then judges the largest face.
    public static func evaluate(
        _ image: FaceImage,
        profile: QualityProfile = .verification
    ) async throws -> FaceQualityResult {
        let faces = try await FaceDetector.detect(
            image,
            options: DetectOptions(wantQuality: true, wantPose: true)
        )
        guard let largest = faces.first else {
            return FaceQualityResult(
                acceptable: false,
                issues: [.noFace],
                qualityScore: .nan,
                profileId: profile.profileId
            )
        }
        return evaluate(largest, profile: profile, faceCount: faces.count)
    }

    /// A measurement the engine did not produce is not a failure, so `nan` passes.
    private static func exceeds(_ value: Float, _ limit: Float) -> Bool {
        !value.isNaN && abs(value) > limit
    }
}
