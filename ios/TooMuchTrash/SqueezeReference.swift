import Foundation
import AVFoundation
import CryptoKit

/// Immutable event provenance. Display exclusions and upload receipts live outside the source bundle.
struct SqueezeReference: Codable, Identifiable, Equatable {
    let id: UUID
    let recording_id: UUID
    let cleanup_session_id: UUID?
    let source: String
    let created_at: Double
    let press: Double
    var release: Double?
    let start: Double
    var end: Double?
    var reason: String?
}
struct StoredSqueeze: Codable, Identifiable, Equatable {
    var schema = "tmt-squeeze-reference-v1"
    var reference: SqueezeReference
    var local_hidden = false
    var backend_excluded = false
    var source_receipt: ContinuousReceipt?
    var uploaded_at: Date?
    var materialized = false
    var id: UUID { reference.id }
    var synced: Bool { source_receipt?.complete == true && source_receipt?.recording_id == reference.recording_id }
}

enum SqueezeReferenceFiles {
    private static let metadataLock = NSRecursiveLock()
    static func file(_ owner: URL, _ id: UUID) -> URL { owner.appendingPathComponent("squeeze-\(id.uuidString.lowercased()).json") }
    static func source(_ owner: URL, _ id: UUID) -> URL { owner.appendingPathComponent("continuous-\(id.uuidString.lowercased())") }
    static func materialized(_ owner: URL, _ id: UUID) -> URL { owner.appendingPathComponent("derived-\(id.uuidString.lowercased())") }
    static func save(_ value: StoredSqueeze, owner: URL) throws {
        metadataLock.lock(); defer { metadataLock.unlock() }
        var merged = value
        if let old = try? JSONDecoder().decode(StoredSqueeze.self, from: Data(contentsOf: file(owner, value.id))) {
            guard old.reference.recording_id == value.reference.recording_id else { throw ClientError.storage }
            // Event provenance is changed only by update. Metadata writes may be stale
            // after an async export; exclusions are monotonic and cannot be undone here.
            merged.reference = old.reference
            merged.local_hidden = merged.local_hidden || old.local_hidden
            merged.backend_excluded = merged.backend_excluded || old.backend_excluded
            merged.materialized = merged.materialized || old.materialized
            merged.source_receipt = merged.source_receipt ?? old.source_receipt
            merged.uploaded_at = merged.uploaded_at ?? old.uploaded_at
        }
        try write(merged, owner: owner)
    }
    private static func write(_ value: StoredSqueeze, owner: URL) throws {
        let target = file(owner, value.id)
        try JSONEncoder().encode(value).write(to: target, options: .atomic)
        try CaptureQueue.protect(target)
    }
    static func update(_ reference: SqueezeReference, owner: URL) throws {
        metadataLock.lock(); defer { metadataLock.unlock() }
        var stored = (try? JSONDecoder().decode(StoredSqueeze.self, from: Data(contentsOf: file(owner, reference.id)))) ?? StoredSqueeze(reference: reference)
        guard stored.reference.recording_id == reference.recording_id else { throw ClientError.storage }
        stored.reference = reference
        try write(stored, owner: owner)
    }
    static func load(_ owner: URL) throws -> [StoredSqueeze] {
        metadataLock.lock(); defer { metadataLock.unlock() }
        return try FileManager.default.contentsOfDirectory(at: owner, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]).filter {
            $0.lastPathComponent.hasPrefix("squeeze-") && $0.pathExtension == "json"
        }.map { file in
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ClientError.storage }
            let value = try JSONDecoder().decode(StoredSqueeze.self, from: Data(contentsOf: file))
            guard file.lastPathComponent == "squeeze-\(value.id.uuidString.lowercased()).json", value.schema == "tmt-squeeze-reference-v1" else { throw ClientError.storage }
            return value
        }
    }
    static func isCanonical(_ reference: SqueezeReference, owner: URL) -> Bool {
        let manifestURL = source(owner, reference.recording_id).appendingPathComponent("session.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              document["finalized"] as? Bool == true,
              let values = document["squeeze_entries"],
              let encoded = try? JSONSerialization.data(withJSONObject: values),
              let entries = try? JSONDecoder().decode([SqueezeReference].self, from: encoded) else { return false }
        return entries.contains(reference)
    }
    static func segments(_ owner: URL, reference: SqueezeReference) throws -> [ARVideoSegmentWriter.Segment] {
        let folder = source(owner, reference.recording_id)
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("session.json"))) as? [String: Any]
        guard let parts = manifest?["video_parts"] as? [[String: Any]] else { throw ClientError.storage }
        return try parts.map { part in
            guard let name = part["file"] as? String, !name.contains("/"), !name.contains("\\"), !name.contains(".."),
                  let first = part["first"] as? Double, let last = part["last"] as? Double,
                  let frames = part["frames"] as? Int else { throw ClientError.storage }
            return .init(url: folder.appendingPathComponent(name), firstTimestamp: first, lastTimestamp: last,
                         frameCount: frames, error: part["error"] as? String, frameTimestamps: part["frame_timestamps"] as? [Double] ?? [],
                         framePresentationTimes: part["frame_pts"] as? [Double])
        }
    }
    /// Playback is a composition, not a duplicate MP4. Empty timeline regions retain gaps.
    static func playerItem(owner: URL, stored: StoredSqueeze) async throws -> AVPlayerItem {
        if stored.materialized { return AVPlayerItem(url: materialized(owner, stored.id).appendingPathComponent("video.mp4")) }
        let ref = stored.reference
        guard let end = ref.end, end > ref.start else { throw ClientError.storage }
        let composition = AVMutableComposition()
        guard let target = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw ClientError.storage }
        var cursor = ref.start
        var lastNative = -Double.infinity
        for segment in try segments(owner, reference: ref).sorted(by: { $0.firstTimestamp < $1.firstTimestamp }) {
            let asset = AVURLAsset(url: segment.url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { continue }
            let range = try await track.load(.timeRange)
            if let pts = segment.framePresentationTimes, pts.count == segment.frameTimestamps.count {
                guard let first = segment.frameTimestamps.indices.first(where: { segment.frameTimestamps[$0] >= ref.start && segment.frameTimestamps[$0] > lastNative }),
               let last = segment.frameTimestamps.indices.last(where: { segment.frameTimestamps[$0] <= end }), first <= last else { continue }
                let sourceStart = pts[first]
                let sourceEnd = last + 1 < pts.count ? pts[last + 1] : range.end.seconds
                guard sourceEnd > sourceStart else { continue }
                let nativeStart = segment.frameTimestamps[first]
                try target.insertTimeRange(CMTimeRange(start: CMTime(seconds: sourceStart, preferredTimescale: 1_000_000_000),
                    duration: CMTime(seconds: sourceEnd - sourceStart, preferredTimescale: 1_000_000_000)),
                    of: track, at: CMTime(seconds: nativeStart - ref.start, preferredTimescale: 1_000_000_000))
                lastNative = segment.frameTimestamps[last]
                cursor = segment.frameTimestamps[last] + max(0, sourceEnd - pts[last])
                continue
            }
            let from = max(ref.start, cursor, segment.firstTimestamp + range.start.seconds)
            let to = min(end, segment.firstTimestamp + range.end.seconds)
            guard to > from else { continue }
            try target.insertTimeRange(CMTimeRange(start: CMTime(seconds: from - segment.firstTimestamp, preferredTimescale: 1_000_000_000), duration: CMTime(seconds: to - from, preferredTimescale: 1_000_000_000)), of: track, at: CMTime(seconds: from - ref.start, preferredTimescale: 1_000_000_000))
            cursor = to
        }
        guard !target.segments.isEmpty else { throw ClientError.storage }
        return AVPlayerItem(asset: composition)
    }
    /// Explicit source deletion promotes retained entries into independently readable local bundles.
    static func preserve(owner: URL, stored: StoredSqueeze) async throws -> StoredSqueeze {
        if stored.materialized {
            let folder = materialized(owner, stored.id)
            for name in ["video.mp4", "imu.jsonl", "poses.jsonl", "manifest.json"] {
                let info = try folder.appendingPathComponent(name).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ClientError.storage }
            }
            let document = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("manifest.json"))) as? [String: Any]
            guard document?["episode_id"] as? String == stored.id.uuidString.lowercased(),
                  let map = document?["video_frame_map"] as? [[String: Double]], !map.isEmpty,
                  ARVideoSegmentWriter.presentationTimes(folder.appendingPathComponent("video.mp4"), count: map.count) != nil else { throw ClientError.storage }
            return stored
        }
        let ref = stored.reference
        guard let end = ref.end, end > ref.start else { throw ClientError.storage }
        let destination = materialized(owner, ref.id), temporary = owner.appendingPathComponent("preserve-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let result = try await EpisodeVideoAssembler.assemble(segments: segments(owner, reference: ref), start: ref.start, end: end,
            output: temporary.appendingPathComponent("video.mp4"), maximumVideoBytes: Int64.max / 4)
        guard let frameMap = result.videoFrameMap else { throw ClientError.storage }
        let source = source(owner, ref.recording_id)
        for name in ["imu.jsonl", "poses.jsonl"] {
            let input = try FileHandle(forReadingFrom: source.appendingPathComponent(name))
            defer { try? input.close() }
            let output = temporary.appendingPathComponent(name)
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            var pending = Data()
            while let block = try input.read(upToCount: 65536), !block.isEmpty {
                pending.append(block)
                while let newline = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<newline]); pending.removeSubrange(...newline)
                    if let object = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                       let time = object["timestamp"] as? Double, time >= ref.start, time <= end {
                        try handle.write(contentsOf: line + Data([10]))
                    }
                }
            }
            guard pending.isEmpty else { throw ClientError.storage }
            try handle.synchronize()
        }
        var manifest = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ref)) as! [String: Any]
        manifest["schema"] = "tmt-derived-squeeze-v1"
        manifest["schema_version"] = 1
        manifest["episode_id"] = ref.id.uuidString.lowercased()
        manifest["cleanup_session_id"] = ref.cleanup_session_id?.uuidString.lowercased() as Any? ?? NSNull()
        manifest["full_session_recording_id"] = ref.recording_id.uuidString.lowercased()
        manifest["complete"] = false
        manifest["timing"] = ["start": ref.start, "press": ref.press, "release": ref.release as Any? ?? NSNull(), "end": end]
        manifest["files"] = ["video": "video.mp4", "imu": "imu.jsonl", "poses": "poses.jsonl"]
        let original = try JSONSerialization.jsonObject(with: Data(contentsOf: source.appendingPathComponent("session.json"))) as! [String: Any]
        manifest["sensor_metadata"] = ["nativeClockAlignment": "unverified", "derived_from_full_recording": true,
                                       "jsonl_schema": "continuous_raw_timestamp_v1"]
        manifest["source_video_parts"] = (original["video_parts"] as? [[String: Any]])?.filter {
            ($0["last"] as? Double ?? -.infinity) >= ref.start && ($0["first"] as? Double ?? .infinity) <= end
        }
        manifest["source_clock"] = original["clock"]
        manifest["source_manifest_sha256"] = SHA256.hash(data: try Data(contentsOf: source.appendingPathComponent("session.json"))).map { String(format: "%02x", $0) }.joined()
        manifest["video_gaps"] = result.gaps.map { ["start": $0.start, "end": $0.end] }
        manifest["video_frame_map"] = frameMap
        manifest["clock"] = "system_uptime_seconds"
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: temporary.appendingPathComponent("manifest.json"), options: .atomic)
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw ClientError.storage }
        try FileManager.default.moveItem(at: temporary, to: destination)
        var saved = stored; saved.materialized = true
        try save(saved, owner: owner)
        return saved
    }
}
