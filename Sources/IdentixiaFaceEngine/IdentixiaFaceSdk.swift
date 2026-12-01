import Combine
import Foundation
import UIKit
import facefullsdk

/// How the engine should start.
///
/// A licence is bound to one iOS bundle identifier. `licenseKey` is the key Identixia issued
/// for yours; the machine code to request one comes from ``IdentixiaFaceSdk/machineCode()``.
public struct FaceSdkConfig: Sendable {
    public var licenseKey: String
    /// Worker threads the native engine may use. 0 lets it decide.
    public var threadCount: Int

    public init(licenseKey: String = "", threadCount: Int = 0) {
        self.licenseKey = licenseKey
        self.threadCount = threadCount
    }
}

/// The entry point: licence, initialisation, and the queue every engine call goes through.
///
/// The native engine is a single shared resource. Everything in this SDK — a camera
/// analyser, a template extraction, a 1:N search, a tracker frame — runs on one serial
/// queue, so two call sites can never be inside the engine at the same time. That is a
/// property of the engine, not a style choice, and it is why none of these APIs ask the
/// caller to do their own synchronisation.
///
/// ```swift
/// // once, at launch
/// try await IdentixiaFaceSdk.initialize(config: FaceSdkConfig(licenseKey: key))
///
/// // anywhere
/// let faces = try await FaceDetector.detect(image)
/// ```
///
/// Call ``close()`` when the app is done with face work; the activation stored on the device
/// survives it, and ``resume()`` brings the engine back without re-sending a key.
public enum IdentixiaFaceSdk {

    /// The one queue engine calls run on.
    internal static let queue = DispatchQueue(
        label: "com.identixia.facesdk.engine",
        qos: .userInitiated
    )

    private static let state = StateHolder()

    // MARK: Observable state

    public static var status: SdkStatus { state.status }
    public static var license: LicenseInfo { state.license }
    public static var lastError: String { state.lastError }

    public static var statusPublisher: AnyPublisher<SdkStatus, Never> { state.$status.eraseToAnyPublisher() }
    public static var licensePublisher: AnyPublisher<LicenseInfo, Never> { state.$license.eraseToAnyPublisher() }

    public static var isReady: Bool { state.status == .ready }

    /// True when the engine framework and its licence native are present in this build.
    public static var isEnginePresent: Bool { FaceFullSDK.template_SIZE() > 0 }

    // MARK: Lifecycle

    /// Activates with the configured licence and initialises the engine.
    @discardableResult
    public static func initialize(config: FaceSdkConfig) async -> SdkStatus {
        guard isEnginePresent else {
            return publish(.failed, "The Face SDK engine is missing from this build")
        }
        state.status = .initializing
        return await engineAsync {
            FaceFullSDK.release()
            var code = FaceFullSDK.activate(config.licenseKey)
            if code == FaceFullSDK.ok() { code = FaceFullSDK.initSDK() }
            if code == FaceFullSDK.ok(), config.threadCount > 0 {
                _ = FaceFullSDK.setThreadCount(Int32(config.threadCount))
            }
            state.license = LicenseInfo.parse(FaceFullSDK.getLicenseStatus())
            return publish(
                statusFor(code),
                code == FaceFullSDK.ok() ? "" : FaceFullSDK.lastError()
            )
        }
    }

    /// Initialises from an activation already stored on this device, without a key.
    @discardableResult
    public static func resume() async -> SdkStatus {
        guard isEnginePresent else {
            return publish(.failed, "The Face SDK engine is missing from this build")
        }
        state.status = .initializing
        return await engineAsync {
            let code = FaceFullSDK.initSDK()
            state.license = LicenseInfo.parse(FaceFullSDK.getLicenseStatus())
            return publish(
                statusFor(code),
                code == FaceFullSDK.ok() ? "" : FaceFullSDK.lastError()
            )
        }
    }

    /// Runs one inference so the first real request does not pay for lazy model setup.
    /// Worth calling on the screen before a capture flow opens.
    public static func warmUp() async {
        await engineAsync {
            guard isReady else { return }
            let size = CGSize(width: 64, height: 64)
            let renderer = UIGraphicsImageRenderer(size: size)
            let blank = renderer.image { context in
                UIColor.gray.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            if let frame = FaceFullFrame.fromUIImage(blank) {
                _ = FaceFullSDK.detect(frame, config: FaceFullDetectConfig())
                frame.close()
            }
        }
    }

    /// Releases the native engine. The activation on disk survives; ``resume()`` brings it back.
    public static func close() async {
        await engineAsync {
            FaceFullSDK.release()
            _ = publish(.notInitialized, "")
        }
    }

    // MARK: Queries

    /// The opaque device token Identixia needs in order to issue a licence.
    public static func machineCode() async -> String {
        await engineAsync { FaceFullSDK.getMachineCode() }
    }

    @discardableResult
    public static func refreshLicense() async -> LicenseInfo {
        await engineAsync {
            let info = LicenseInfo.parse(FaceFullSDK.getLicenseStatus())
            state.license = info
            return info
        }
    }

    public static func capabilities() -> SdkCapabilities {
        guard isEnginePresent else { return .none }
        let recognition = FaceFullSDK.allowsRecognition()
        let liveness = FaceFullSDK.allowsLiveness()
        return SdkCapabilities(
            detection: true,
            recognition: recognition,
            passiveLiveness: liveness,
            tracking: recognition,
            activeLiveness: recognition && liveness
        )
    }

    public static func versionInfo() -> SdkVersionInfo {
        SdkVersionInfo(
            sdkVersion: FaceSdkBuild.sdkVersion,
            modelId: FaceSdkBuild.modelId,
            templateFormatVersion: FaceSdkBuild.templateFormatVersion,
            templateSizeBytes: Int(FaceFullSDK.template_SIZE())
        )
    }

    public static func threadCount() async -> Int {
        await engineAsync { Int(FaceFullSDK.getThreadCount()) }
    }

    @discardableResult
    public static func setThreadCount(_ n: Int) async -> Bool {
        await engineAsync { FaceFullSDK.setThreadCount(Int32(n)) == FaceFullSDK.ok() }
    }

    /// A sentence for the UI: why the engine is not usable, or that it is.
    public static func describe(_ s: SdkStatus = IdentixiaFaceSdk.status) -> String {
        switch s {
        case .notInitialized: return "Engine not started"
        case .initializing: return "Starting engine"
        case .ready: return "Engine ready"
        case .licenseProblem: return lastError.isEmpty ? "Licence problem" : lastError
        case .failed: return lastError.isEmpty ? "Engine failed to initialise" : lastError
        }
    }

    // MARK: The engine queue

    /// Runs `body` on the engine queue. Every public call goes through it.
    internal static func engineAsync<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }

    internal static func engineAsyncThrowing<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try body()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// The blocking form, for a camera callback that must not suspend.
    ///
    /// Public because an integration writing its own frame handler has to serialise its
    /// engine calls the same way the SDK does — two threads inside the native engine at once
    /// is undefined behaviour, not a slow path. Hold it for one call, never around I/O.
    public static func engineBlocking<T>(_ body: () throws -> T) rethrows -> T {
        try queue.sync(execute: body)
    }

    // MARK: Guards

    internal static func requireReady() throws {
        guard isReady else { throw FaceSdkError(.notInitialized, describe()) }
    }

    internal static func requireRecognition() throws {
        try requireReady()
        guard capabilities().recognition else {
            throw FaceSdkError(.unsupportedCapability, "This licence does not include face recognition")
        }
    }

    internal static func requireLiveness() throws {
        try requireReady()
        guard capabilities().passiveLiveness else {
            throw FaceSdkError(.unsupportedCapability, "This licence does not include passive liveness")
        }
    }

    // MARK: Private

    @discardableResult
    private static func publish(_ status: SdkStatus, _ error: String) -> SdkStatus {
        state.status = status
        state.lastError = error
        return status
    }

    private static func statusFor(_ code: Int32) -> SdkStatus {
        if code == FaceFullSDK.ok() { return .ready }
        if code == FaceFullSDK.err_LICENSE()
            || code == FaceFullSDK.err_EXPIRED()
            || code == FaceFullSDK.err_NOT_ACTIVATED() {
            return .licenseProblem
        }
        return .failed
    }

    /// Published state lives in a class so SwiftUI can observe it.
    private final class StateHolder: ObservableObject {
        @Published var status: SdkStatus = .notInitialized
        @Published var license: LicenseInfo = .none
        @Published var lastError: String = ""
    }
}
