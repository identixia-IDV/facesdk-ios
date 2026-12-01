import CoreGraphics
import Foundation
import facefullsdk

/// One face the tracker is following.
public struct TrackedFace: Sendable {
    /// Stable for as long as the tracker can follow this face **within this session**.
    ///
    /// It is a track id, not a person id: the same person walking out and back in gets a new
    /// one, and nothing about it should be stored as an identity.
    public let trackId: Int64
    public let name: String
    public let bounds: CGRect
    public let detectionConfidence: Float
    public let locked: Bool
}

/// A candidate from the tracker's own memory of this session.
public struct TrackCandidate: Sendable {
    public let trackId: Int64
    public let similarity: Float
}

/// Frame-to-frame tracking.
///
/// Detection alone gives a box per frame with no memory, so a name written on one frame is
/// gone by the next. The tracker keeps an id while it can follow a face, which is what makes
/// "greet this person once, not sixty times a second" possible.
///
/// Create one per camera session and ``close()`` it when the screen goes away; the native
/// tracker holds state and is not reclaimed for you.
public final class FaceTrackingSession {

    private let tracker: FaceFullTracker
    private var lockedIds: Set<Int64> = []
    private var closed = false

    public private(set) var lastFeedMillis: Double = 0

    private init(tracker: FaceFullTracker) {
        self.tracker = tracker
    }

    /// Returns nil when the engine is not ready or refused to create a tracker.
    public static func create() -> FaceTrackingSession? {
        IdentixiaFaceSdk.engineBlocking {
            guard IdentixiaFaceSdk.isReady, let tracker = FaceFullTracker.create() else { return nil }
            return FaceTrackingSession(tracker: tracker)
        }
    }

    /// Feeds one upright frame and returns who is in it.
    ///
    /// Blocking rather than async, because it is called from a camera callback that must not
    /// suspend. The caller keeps ownership of `image`.
    public func feed(_ image: FaceImage) -> [TrackedFace] {
        IdentixiaFaceSdk.engineBlocking {
            guard !closed, let frame = try? image.requireOpen() else { return [] }
            let started = DispatchTime.now().uptimeNanoseconds
            let hits = tracker.feed(frame)
            lastFeedMillis = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            return hits.map { hit in
                TrackedFace(
                    trackId: hit.trackId,
                    name: tracker.getName(hit.trackId),
                    bounds: hit.face.bounds,
                    detectionConfidence: hit.face.score,
                    locked: lockedIds.contains(hit.trackId)
                )
            }
        }
    }

    public func setName(_ trackId: Int64, _ name: String) {
        IdentixiaFaceSdk.engineBlocking { tracker.setName(trackId, name: name) }
    }

    public func name(_ trackId: Int64) -> String {
        IdentixiaFaceSdk.engineBlocking { tracker.getName(trackId) }
    }

    /// Pins this id so the tracker keeps it even when the face leaves the frame.
    public func lock(_ trackId: Int64) {
        IdentixiaFaceSdk.engineBlocking {
            tracker.lock(trackId)
            lockedIds.insert(trackId)
        }
    }

    public func unlock(_ trackId: Int64) {
        IdentixiaFaceSdk.engineBlocking {
            tracker.unlock(trackId)
            lockedIds.remove(trackId)
        }
    }

    /// Forgets this id and everything the tracker learned about it.
    public func purge(_ trackId: Int64) {
        IdentixiaFaceSdk.engineBlocking {
            tracker.purge(trackId)
            lockedIds.remove(trackId)
        }
    }

    /// An engine-specific tracker parameter. Names and accepted values depend on the engine
    /// build; one that is not understood returns a non-zero code rather than throwing.
    @discardableResult
    public func setParameter(_ key: String, _ value: String) -> Int {
        IdentixiaFaceSdk.engineBlocking { Int(tracker.setParam(key, value: value)) }
    }

    public func template(for trackId: Int64) -> FaceTemplate? {
        IdentixiaFaceSdk.engineBlocking {
            guard let bytes = tracker.template(for: trackId), !bytes.isEmpty else { return nil }
            return FaceTemplate(
                bytes: bytes,
                modelId: FaceSdkBuild.modelId,
                formatVersion: FaceSdkBuild.templateFormatVersion
            )
        }
    }

    /// The tracker's own search over the faces it has seen in this session.
    ///
    /// `threshold` drops candidates below that score. Defaults to
    /// `FaceFullSDK.match_THRESHOLD()` (0.8). Callers that re-identify people should keep it
    /// at least that high — a low floor (historically 0.5) returns weak lookalikes.
    ///
    /// Rebuild `facefullsdk` (`python scripts/prepare.py framework` on macOS) so the ObjC
    /// bridge passes the floor into `TrackerMatchFaces`; until then this filters in Swift.
    public func match(
        _ template: FaceTemplate,
        maxCount: Int = 5,
        threshold: Float = FaceFullSDK.match_THRESHOLD()
    ) -> [TrackCandidate] {
        IdentixiaFaceSdk.engineBlocking {
            tracker.match(template.bytes, maxCount: Int32(maxCount), threshold: threshold)
                .map { TrackCandidate(trackId: $0.trackId, similarity: $0.score) }
                .filter { $0.similarity >= threshold }
        }
    }

    /// Writes the tracker's memory to `url`. Returns false when there was nothing to write.
    @discardableResult
    public func save(to url: URL) -> Bool {
        IdentixiaFaceSdk.engineBlocking {
            guard let data = tracker.save() else { return false }
            return (try? data.write(to: url, options: .atomic)) != nil
        }
    }

    /// Restores a memory written by ``save(to:)``. Returns the engine's return code, or -1.
    @discardableResult
    public func load(from url: URL) -> Int {
        IdentixiaFaceSdk.engineBlocking {
            guard let data = try? Data(contentsOf: url) else { return -1 }
            return Int(tracker.load(data))
        }
    }

    public func close() {
        IdentixiaFaceSdk.engineBlocking {
            guard !closed else { return }
            closed = true
            tracker.close()
            lockedIds.removeAll()
        }
    }

    deinit {
        if !closed { tracker.close() }
    }
}
