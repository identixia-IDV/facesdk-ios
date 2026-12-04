import Foundation
import SwiftUI
import UIKit
import IdentixiaFaceCamera
import IdentixiaFaceEngine

/// Serialises a flow outcome to the JSON envelope the cross-platform binders forward
/// verbatim to Flutter / React Native / Capacitor / Cordova / MAUI.
///
/// The shapes match `FaceFlowJson` on Android exactly, so one parser serves both
/// platforms:
///
///     { "status": "success" | "cancelled" | "failure",
///       "error": "...", "message": "...",        // failure only
///       "value": { ... } }                        // success only
public enum FaceFlowJSON {

    public static func cancelled() -> String {
        encode(["status": "cancelled"])
    }

    public static func failure(_ error: FaceSdkErrorCode, _ message: String) -> String {
        encode([
            "status": "failure",
            "error": error.rawValue,
            "message": message,
        ])
    }

    public static func success(_ value: [String: Any]) -> String {
        encode(["status": "success", "value": value])
    }

    /// A captured face. The image is written to the temporary directory and referenced by
    /// path so a full-resolution frame never has to cross the bridge as a string; the
    /// binder reads the file and base64-encodes it on its own side.
    public static func capture(image: UIImage, observation: FaceObservation?) -> String {
        let scaled = downscale(image, maxEdge: maxEdge)
        guard let data = scaled.jpegData(compressionQuality: 0.9) else {
            return failure(.internalError, "Could not encode the captured image")
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("identixia_capture_\(Int(Date().timeIntervalSince1970 * 1000)).jpg")
        do {
            try data.write(to: url)
        } catch {
            return failure(.internalError, "Could not store the captured image")
        }
        var value: [String: Any] = [
            "imagePath": url.path,
            "width": Int(scaled.size.width * scaled.scale),
            "height": Int(scaled.size.height * scaled.scale),
        ]
        value["face"] = observation.map(self.observation) ?? NSNull()
        return success(value)
    }

    public static func liveness(_ r: LivenessResult) -> String {
        success([
            "decision": r.decision.rawValue,
            "live": r.isLive,
            "score": nanOr(r.score),
            "appliedThreshold": Double(r.appliedThreshold),
            "policyId": r.policyId,
            "qualityScore": nanOr(r.qualityScore),
            "report": r.report.toJSON(),
        ])
    }

    public static func verification(_ r: VerificationResult) -> String {
        success([
            "decision": r.decision.rawValue,
            "matched": r.matched,
            "similarityScore": Double(r.similarityScore),
            "appliedThreshold": Double(r.appliedThreshold),
            "policyId": r.policyId,
            "report": r.report.toJSON(),
        ])
    }

    public static func active(_ r: ActiveLivenessResult) -> String {
        success([
            "passed": r.passed,
            "failure": String(describing: r.failure),
            "passiveScore": nanOr(r.passiveScore),
            "passiveSamples": r.passiveSamples,
            "passivePassed": r.passivePassed,
            "report": r.report.toJSON(),
        ])
    }

    public static func observation(_ face: FaceObservation) -> [String: Any] {
        [
            "bounds": [
                "left": Int(face.bounds.minX),
                "top": Int(face.bounds.minY),
                "right": Int(face.bounds.maxX),
                "bottom": Int(face.bounds.maxY),
            ],
            "detectionConfidence": Double(face.detectionConfidence),
            "yaw": nanOr(face.pose.yaw),
            "pitch": nanOr(face.pose.pitch),
            "roll": nanOr(face.pose.roll),
            "age": face.demographics.age,
            "genderLabel": face.demographics.genderLabel,
            "livenessScore": nanOr(face.livenessScore),
            "qualityScore": nanOr(face.qualityScore),
            "landmarks": face.landmarks.map { ["x": Double($0.x), "y": Double($0.y)] },
        ]
    }

    // ---- helpers ----------------------------------------------------------

    private static let maxEdge: CGFloat = 1600

    private static func downscale(_ image: UIImage, maxEdge: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxEdge else { return image }
        let ratio = maxEdge / longest
        let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    private static func nanOr(_ v: Float) -> Any {
        (v.isNaN || v.isInfinite) ? NSNull() : Double(v)
    }

    private static func encode(_ dict: [String: Any]) -> String {
        guard
            let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
            let json = String(data: data, encoding: .utf8)
        else {
            return "{\"status\":\"failure\",\"error\":\"internalError\",\"message\":\"encoding failed\"}"
        }
        return json
    }
}

/// Presents a ready-made Identixia flow modally and returns its outcome as JSON.
///
/// This is the entry point the cross-platform binders use. Presenting the real SwiftUI
/// flow means a Flutter / React Native / Capacitor / Cordova / MAUI app shows the same UI
/// as the native sample — identical by construction rather than by reimplementation —
/// while the binder itself needs no SwiftUI, only this call.
///
///     FaceFlowPresenter.present(flow: FaceFlowPresenter.liveness, argsJSON: nil) { json in
///         // forward `json` straight to the host platform
///     }
public enum FaceFlowPresenter {

    public static let capture = "capture"
    public static let liveness = "liveness"
    public static let activeLiveness = "activeLiveness"
    public static let verification = "verification"

    /// - Parameters:
    ///   - flow: one of the flow constants above.
    ///   - argsJSON: flow-specific arguments; see the binder docs.
    ///   - host: presenting controller. Defaults to the key window's top controller.
    ///   - completion: called once with the JSON envelope.
    @MainActor
    public static func present(
        flow: String,
        argsJSON: String?,
        from host: UIViewController? = nil,
        completion: @escaping (String) -> Void
    ) {
        guard let presenter = host ?? topViewController() else {
            completion(FaceFlowJSON.failure(.internalError, "No view controller to present from"))
            return
        }

        let args = parse(argsJSON)
        let lens: CameraLens = (args["lens"] as? String)?.lowercased() == "back" ? .back : .front

        // One settle path: whatever ends the flow dismisses it and reports exactly once.
        let box = OutcomeBox(completion: completion)
        let settle: (String) -> Void = { [weak box] json in
            guard let box, !box.settled else { return }
            box.settled = true
            box.controller?.dismiss(animated: true) { box.completion(json) }
        }

        let content: AnyView
        switch flow {
        case liveness:
            content = AnyView(
                FaceLivenessFlow(policy: livenessPolicy(args), lens: lens) { outcome in
                    settle(encode(outcome, FaceFlowJSON.liveness))
                }
            )

        case activeLiveness:
            content = AnyView(
                ActiveLivenessFlow(
                    policy: activePolicy(args),
                    lens: lens,
                    autoRestart: args["autoRestart"] as? Bool ?? false
                ) { outcome in
                    settle(encode(outcome, FaceFlowJSON.active))
                }
            )

        case verification:
            guard let reference = referenceTemplate(args) else {
                completion(FaceFlowJSON.failure(
                    .incompatibleTemplate,
                    "verification requires a base64 referenceTemplate"
                ))
                return
            }
            content = AnyView(
                FaceVerificationFlow(
                    reference: reference,
                    policy: verificationPolicy(args),
                    livenessPolicy: livenessPolicy(args),
                    requireLiveness: args["requireLiveness"] as? Bool ?? true,
                    lens: lens
                ) { outcome in
                    settle(encode(outcome, FaceFlowJSON.verification))
                }
            )

        default:
            content = AnyView(
                FaceCaptureFlow(
                    lens: lens,
                    guidance: args["guidance"] as? String ?? "Centre your face in the frame"
                ) { outcome in
                    switch outcome {
                    case .success(let captured):
                        settle(FaceFlowJSON.capture(
                            image: captured.image,
                            observation: captured.observation
                        ))
                    case .cancelled:
                        settle(FaceFlowJSON.cancelled())
                    case .failure(_, let message):
                        settle(FaceFlowJSON.failure(.internalError, message))
                    }
                }
            )
        }

        let hosting = UIHostingController(
            rootView: AnyView(content.padding(20).identixiaTheme())
        )
        // A navigation controller gives the standard iOS way out, mirroring Android back.
        let nav = UINavigationController(rootViewController: hosting)
        nav.modalPresentationStyle = .fullScreen
        hosting.navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "Cancel",
            style: .plain,
            target: nil,
            action: nil
        )
        hosting.navigationItem.leftBarButtonItem?.primaryAction = UIAction { _ in
            settle(FaceFlowJSON.cancelled())
        }
        box.controller = nav
        presenter.present(nav, animated: true)
    }

    // ---- internals --------------------------------------------------------

    private final class OutcomeBox {
        var settled = false
        weak var controller: UIViewController?
        let completion: (String) -> Void
        init(completion: @escaping (String) -> Void) { self.completion = completion }
    }

    private static func encode<T>(
        _ outcome: FaceFlowOutcome<T>,
        _ onSuccess: (T) -> String
    ) -> String {
        switch outcome {
        case .success(let value): return onSuccess(value)
        case .cancelled: return FaceFlowJSON.cancelled()
        case .failure(let error, let message): return FaceFlowJSON.failure(error.code, message)
        }
    }

    private static func parse(_ json: String?) -> [String: Any] {
        guard
            let json, let data = json.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return dict
    }

    private static func livenessPolicy(_ args: [String: Any]) -> LivenessPolicy {
        guard let t = args["livenessThreshold"] as? Double else { return .default }
        return LivenessPolicy(liveThreshold: Float(t))
    }

    private static func verificationPolicy(_ args: [String: Any]) -> VerificationPolicy {
        guard let t = args["matchThreshold"] as? Double else { return .default }
        return VerificationPolicy(matchThreshold: Float(t))
    }

    private static func activePolicy(_ args: [String: Any]) -> ActiveLivenessPolicy {
        var policy = ActiveLivenessPolicy()
        if let t = args["livenessThreshold"] as? Double { policy.liveThreshold = Float(t) }
        if let c = args["challengeCount"] as? Int { policy.challengeCount = c }
        if let r = args["randomize"] as? Bool { policy.randomize = r }
        return policy
    }

    private static func referenceTemplate(_ args: [String: Any]) -> FaceTemplate? {
        guard
            let b64 = args["referenceTemplate"] as? String,
            let data = Data(base64Encoded: b64.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        return try? FaceTemplateCodec.decode(data)
    }

    @MainActor
    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = (scene?.windows.first { $0.isKeyWindow })?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}
