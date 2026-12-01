import Foundation
import facefullsdk

/// Templates, and comparing them.
///
/// A similarity score is a similarity score. It is not a probability that two images show the
/// same person, and this SDK never presents it as one — ``VerificationResult`` carries the
/// score and the threshold it was judged against so a caller can show both.
public enum FaceRecognizer {

    /// A template for one detected face.
    public static func extractTemplate(
        _ image: FaceImage,
        face: FaceObservation
    ) async throws -> FaceTemplate {
        try await IdentixiaFaceSdk.engineAsyncThrowing {
            try IdentixiaFaceSdk.requireRecognition()
            return try extractBlocking(image, face: face)
        }
    }

    /// A template for the largest face, or nil when there is no usable face.
    public static func extractTemplate(_ image: FaceImage) async throws -> FaceTemplate? {
        guard let face = try await FaceDetector.detectLargest(image) else { return nil }
        return try await extractTemplate(image, face: face)
    }

    internal static func extractBlocking(
        _ image: FaceImage,
        face: FaceObservation
    ) throws -> FaceTemplate {
        let frame = try image.requireOpen()
        guard
            let bytes = FaceFullSDK.extractTemplate(from: frame, face: face.native),
            !bytes.isEmpty
        else {
            throw FaceSdkError(.invalidImage, "Could not read this face. Use a clear, front-facing photo.")
        }
        return FaceTemplate(
            bytes: bytes,
            modelId: FaceSdkBuild.modelId,
            formatVersion: FaceSdkBuild.templateFormatVersion
        )
    }

    /// 1:1 comparison. Returns 0...1, or -1 when the comparison failed.
    public static func compare(_ probe: FaceTemplate, _ reference: FaceTemplate) async throws -> Float {
        try await IdentixiaFaceSdk.engineAsyncThrowing {
            try compareBlocking(probe, reference)
        }
    }

    internal static func compareBlocking(_ probe: FaceTemplate, _ reference: FaceTemplate) throws -> Float {
        try IdentixiaFaceSdk.requireRecognition()
        guard checkCompatibility(probe), checkCompatibility(reference) else {
            throw FaceSdkError(
                .incompatibleTemplate,
                "These templates were made by a different model and cannot be compared"
            )
        }
        return FaceFullSDK.compareTemplates(probe.bytes, with: reference.bytes)
    }

    /// The whole check, from an image to a decision.
    ///
    /// Returns ``MatchDecision/inconclusive`` rather than guessing when there is no face or no
    /// comparable template — a verification that cannot be made is not a rejection, and
    /// collapsing the two is how a door ends up logging failed attempts that never happened.
    public static func verify(
        _ probeImage: FaceImage,
        against reference: FaceTemplate,
        policy: VerificationPolicy = .default,
        profile: QualityProfile = .verification
    ) async throws -> VerificationResult {
        try await IdentixiaFaceSdk.engineAsyncThrowing {
            let recorder = CallRecorder("verify")
            try IdentixiaFaceSdk.requireRecognition()

            let faces = try recorder.step(
                "detect",
                ok: { !$0.isEmpty },
                detail: { faceCount($0.count) }
            ) {
                try FaceDetector.detectBlocking(
                    probeImage,
                    options: DetectOptions(wantQuality: true, wantPose: true)
                )
            }

            guard let face = faces.first else {
                return VerificationResult(
                    decision: .inconclusive,
                    similarityScore: -1,
                    appliedThreshold: policy.matchThreshold,
                    policyId: policy.policyId,
                    qualityIssues: [.noFace],
                    report: recorder.failed("No face in the probe image")
                )
            }

            let quality = FaceQualityEvaluator.evaluate(face, profile: profile, faceCount: faces.count)
            recorder.note(
                "quality",
                quality.acceptable ? "acceptable" : quality.issues.map(\.rawValue).joined(separator: ", "),
                ok: quality.acceptable
            )

            let probe = recorder.step(
                "extractTemplate",
                ok: { $0 != nil },
                detail: { $0.map { "\($0.size) bytes" } ?? "no template" }
            ) { try? extractBlocking(probeImage, face: face) }

            guard let probe else {
                return VerificationResult(
                    decision: .inconclusive,
                    similarityScore: -1,
                    appliedThreshold: policy.matchThreshold,
                    policyId: policy.policyId,
                    qualityIssues: quality.issues,
                    report: recorder.failed("Could not extract a template from the probe")
                )
            }

            let score = try recorder.step(
                "compareTemplates",
                ok: { $0 >= 0 },
                detail: { $0 < 0 ? "comparison failed" : "similarity \($0.formatScore())" }
            ) { try compareBlocking(probe, reference) }

            let decision: MatchDecision
            if score < 0 { decision = .inconclusive }
            else if score >= policy.matchThreshold { decision = .match }
            else { decision = .noMatch }

            let headline: String
            switch decision {
            case .match:
                headline = "Match · \(score.formatScore()) ≥ \(policy.matchThreshold.formatScore())"
            case .noMatch:
                headline = "No match · \(score.formatScore()) < \(policy.matchThreshold.formatScore())"
            case .inconclusive:
                headline = "Could not compare"
            }

            return VerificationResult(
                decision: decision,
                similarityScore: score,
                appliedThreshold: policy.matchThreshold,
                policyId: policy.policyId,
                qualityIssues: quality.issues,
                report: recorder.done(headline)
            )
        }
    }

    /// True when this template was produced by the model currently loaded.
    public static func checkCompatibility(_ template: FaceTemplate) -> Bool {
        template.bytes.count == Int(FaceFullSDK.template_SIZE())
            && template.modelId == FaceSdkBuild.modelId
            && template.formatVersion == FaceSdkBuild.templateFormatVersion
    }

    private static func faceCount(_ n: Int) -> String { n == 1 ? "1 face" : "\(n) faces" }
}

/// Turning a template into bytes you can store, and back.
///
/// The envelope records the model and format so a template read years later can be recognised
/// as unreadable instead of silently producing meaningless scores. Serialisation is **not**
/// encryption: templates are biometric data, and protecting them at rest is the
/// application's responsibility.
public enum FaceTemplateCodec {

    private static let magic: UInt32 = 0x4958_5446 // "IXTF"
    private static let envelopeVersion: UInt16 = 1
    private static let headerBytes = 4 + 2 + 2 + 2 + 4

    public static func encode(_ template: FaceTemplate) -> Data {
        let model = Data(template.modelId.utf8)
        var out = Data(capacity: headerBytes + model.count + template.bytes.count)
        out.appendBigEndian(magic)
        out.appendBigEndian(envelopeVersion)
        out.appendBigEndian(UInt16(template.formatVersion))
        out.appendBigEndian(UInt16(model.count))
        out.appendBigEndian(UInt32(template.bytes.count))
        out.append(model)
        out.append(template.bytes)
        return out
    }

    /// Throws ``FaceSdkError`` when the bytes are not a template this SDK wrote.
    public static func decode(_ data: Data) throws -> FaceTemplate {
        guard let info = inspect(data) else {
            throw FaceSdkError(.incompatibleTemplate, "Not an Identixia face template")
        }
        let modelLength = Data(info.modelId.utf8).count
        let start = headerBytes + modelLength
        let end = start + info.templateSizeBytes
        guard data.count >= end else {
            throw FaceSdkError(.incompatibleTemplate, "Truncated face template")
        }
        return FaceTemplate(
            bytes: data.subdata(in: start..<end),
            modelId: info.modelId,
            formatVersion: info.templateFormatVersion
        )
    }

    /// Reads the envelope without decoding, to check compatibility before trusting a store.
    public static func inspect(_ data: Data) -> SdkVersionInfo? {
        guard data.count >= headerBytes else { return nil }
        var cursor = 0
        func read<T: FixedWidthInteger>(_ type: T.Type) -> T {
            let width = MemoryLayout<T>.size
            let value = data.subdata(in: cursor..<(cursor + width))
                .reduce(T.zero) { ($0 << 8) | T($1) }
            cursor += width
            return value
        }
        guard read(UInt32.self) == magic else { return nil }
        _ = read(UInt16.self) // envelope version, reserved for a future layout change
        let formatVersion = Int(read(UInt16.self))
        let modelLength = Int(read(UInt16.self))
        let dataLength = Int(read(UInt32.self))
        guard modelLength > 0, dataLength > 0,
              data.count >= headerBytes + modelLength + dataLength else { return nil }
        let model = data.subdata(in: cursor..<(cursor + modelLength))
        return SdkVersionInfo(
            sdkVersion: "",
            modelId: String(decoding: model, as: UTF8.self),
            templateFormatVersion: formatVersion,
            templateSizeBytes: dataLength
        )
    }
}

private extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }
}
