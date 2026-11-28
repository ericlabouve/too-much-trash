import XCTest
@testable import TooMuchTrash

final class ContinuousCaptureTests: XCTestCase {
    func testPartsSurviveSourceRemovalAndFinalizeOnlyAfterPendingCloses() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("part.mp4")
        try Data([1,2,3]).write(to: source)
        let journal = try ContinuousCapture(owner: base, start: 10)
        try journal.stop(at: 14, pending: [source], reason: "user_stop")
        XCTAssertFalse(try journal.finishIfReady())
        try journal.segment(.init(url: source, firstTimestamp: 10, lastTimestamp: 14, frameCount: 4, error: nil))
        XCTAssertTrue(try journal.finishIfReady())
        try FileManager.default.removeItem(at: source)
        XCTAssertEqual(try Data(contentsOf: journal.directory.appendingPathComponent("part.mp4")), Data([1,2,3]))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal.directory.appendingPathComponent("session.json"))) as? [String: Any])
        XCTAssertEqual(manifest["finalized"] as? Bool, true)
    }
    func testUnfinishedSessionPreservesManifestAndSensorWindow() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let journal = try ContinuousCapture(owner: base, start: 10)
        try journal.append(["time": 9], stream: "imu", time: 9)
        try journal.append(["time": 11], stream: "imu", time: 11)
        try journal.stop(at: 12, pending: [], reason: "interruption")
        try journal.append(["time": 13], stream: "imu", time: 13)
        XCTAssertTrue(try journal.finishIfReady())
        let lines = try String(contentsOf: journal.directory.appendingPathComponent("imu.jsonl"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
    }
}

extension ContinuousCaptureTests {
    func testFailedVideoPartCannotBePresentedAsFinalized() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let missing = base.appendingPathComponent("missing.mp4")
        let journal = try ContinuousCapture(owner: base, start: 1)
        try journal.stop(at: 2, pending: [missing], reason: "test")
        XCTAssertThrowsError(try journal.segment(.init(url: missing, firstTimestamp: 1, lastTimestamp: 2, frameCount: 0, error: "failed")))
        XCTAssertFalse(try journal.finishIfReady())
        XCTAssertThrowsError(try ContinuousCapture.fileNames(journal.directory))
    }
    func testInterruptedRecordingIsExplicitlyRecoveredWithoutChangingRawJournals() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("part.mp4")
        try Data([1]).write(to: source)
        let journal = try ContinuousCapture(owner: base, start: 1)
        try journal.segment(.init(url: source, firstTimestamp: 1, lastTimestamp: 2, frameCount: 2, error: nil))
        try journal.event(["kind": "squeeze_reference", "callback_uptime": 1.5], stream: "references")
        let raw = try Data(contentsOf: journal.directory.appendingPathComponent("references.jsonl"))
        try ContinuousCapture.recover(in: base)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal.directory.appendingPathComponent("session.json"))) as? [String: Any])
        XCTAssertEqual(manifest["recovered_after_interruption"] as? Bool, true)
        XCTAssertEqual(manifest["end"] as? Double, 2)
        XCTAssertEqual(try Data(contentsOf: journal.directory.appendingPathComponent("references.jsonl")), raw)
        XCTAssertEqual(try ContinuousCapture.fileNames(journal.directory).count, 7)
    }
}

extension ContinuousCaptureTests {
    func testReferencesHaveStableIDsAndNoDuplicateMediaBundles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try ContinuousCapture(owner: root, start: 7, requestedStart: 10)
        try journal.reference(source: "primary", phase: "press", time: 10)
        let first = try XCTUnwrap(journal.squeezes.first)
        XCTAssertEqual(first.start, 7)
        try journal.reference(source: "primary", phase: "press", time: 10.01)
        XCTAssertEqual(journal.squeezes.count, 1)
        try journal.reference(source: "primary", phase: "release", time: 12)
        XCTAssertEqual(journal.squeezes.first?.id, first.id)
        XCTAssertEqual(journal.squeezes.first?.end, 15)
        try journal.reference(source: "primary", phase: "press", time: 13)
        try journal.reference(source: "primary", phase: "cancel", time: 14)
        XCTAssertEqual(journal.squeezes.count, 2)
        XCTAssertNil(journal.squeezes[1].release)
        XCTAssertEqual(journal.squeezes[1].reason, "button_cancelled")
        let refs = try SqueezeReferenceFiles.load(root)
        XCTAssertEqual(Set(refs.map(\.id)), Set(journal.squeezes.map(\.id)))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix("episode-") })
        let rows = try String(contentsOf: journal.directory.appendingPathComponent("references.jsonl"), encoding: .utf8).split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        XCTAssertEqual(rows[0]["squeeze_id"] as? String, rows[2]["squeeze_id"] as? String)
    }
    func testStopFinishesPaddingAndInterruptedHoldDoesNotInventRelease() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try ContinuousCapture(owner: root, start: 7)
        try journal.reference(source: "primary", phase: "press", time: 10)
        let deadline = try journal.requestStop(at: 12)
        XCTAssertEqual(deadline, 15)
        XCTAssertFalse(journal.acceptsSqueezes)
        XCTAssertNil(journal.squeezes[0].release)
        XCTAssertEqual(journal.squeezes[0].reason, "full_recording_stopped_while_held")
        try journal.stop(at: 13, pending: [], reason: "system_interruption")
        XCTAssertEqual(journal.squeezes[0].end, 15) // Requested padding remains distinct from actual source end.
        XCTAssertTrue(try journal.finishIfReady())
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: journal.directory.appendingPathComponent("session.json"))) as! [String: Any]
        XCTAssertEqual(manifest["end"] as? Double, 13)
        XCTAssertEqual(manifest["reference_contract_version"] as? Int, 1)
    }
    func testRecoveredReferenceKeepsIdentityAndMarksMissingRelease() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let part = root.appendingPathComponent("part.mp4"); try Data([1]).write(to: part)
        let journal = try ContinuousCapture(owner: root, start: 7)
        try journal.reference(source: "primary", phase: "press", time: 10)
        let id = journal.squeezes[0].id
        try journal.segment(.init(url: part, firstTimestamp: 7, lastTimestamp: 12, frameCount: 2, error: nil))
        try ContinuousCapture.recover(in: root)
        let ref = try XCTUnwrap(SqueezeReferenceFiles.load(root).first)
        XCTAssertEqual(ref.id, id); XCTAssertNil(ref.reference.release)
        XCTAssertEqual(ref.reference.reason, "recovered_incomplete_hold")
        XCTAssertEqual(ref.reference.end, 12)
    }
}


extension ContinuousCaptureTests {
    func testCrashBetweenReferenceAndManifestWritesKeepsLateCallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let part = root.appendingPathComponent("part.mp4"); try Data([1]).write(to: part)
        let capture = try ContinuousCapture(owner: root, start: 7)
        try capture.segment(.init(url: part, firstTimestamp: 7, lastTimestamp: 9, frameCount: 2, error: nil))
        let ref = SqueezeReference(id: UUID(), recording_id: capture.id, cleanup_session_id: nil,
            source: "primary", created_at: 1000, press: 10, release: 11, start: 7, end: 14, reason: nil)
        try SqueezeReferenceFiles.update(ref, owner: root)
        XCTAssertFalse(SqueezeReferenceFiles.isCanonical(ref, owner: root))
        try ContinuousCapture.recover(in: root)
        let recovered = try XCTUnwrap(SqueezeReferenceFiles.load(root).first)
        XCTAssertEqual(recovered.id, ref.id)
        XCTAssertEqual(recovered.reference.reason, "recovered_uncommitted_reference")
        XCTAssertTrue(SqueezeReferenceFiles.isCanonical(recovered.reference, owner: root))
        let document = try JSONSerialization.jsonObject(with: Data(contentsOf: capture.directory.appendingPathComponent("session.json"))) as! [String: Any]
        XCTAssertEqual(document["end"] as? Double, 11) // Source video still explicitly stops at 9.
        XCTAssertEqual(recovered.reference.end, 14) // Missing post-roll remains visible.
    }
}


extension ContinuousCaptureTests {
    func testAsyncMetadataAndReleaseCannotResurrectHiddenSqueezeOrLoseReceipt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var ref = SqueezeReference(id: UUID(), recording_id: UUID(), cleanup_session_id: nil,
            source: "primary", created_at: 1000, press: 10, release: nil, start: 7, end: nil, reason: nil)
        try SqueezeReferenceFiles.update(ref, owner: root)
        let stale = try XCTUnwrap(SqueezeReferenceFiles.load(root).first)
        var hidden = stale; hidden.local_hidden = true; hidden.backend_excluded = true
        hidden.source_receipt = ContinuousReceipt(recording_id: ref.recording_id, bundle_sha256: "test", size_bytes: 1, complete: true)
        try SqueezeReferenceFiles.save(hidden, owner: root)
        ref.release = 11; ref.end = 14
        try SqueezeReferenceFiles.update(ref, owner: root)
        try SqueezeReferenceFiles.save(stale, owner: root) // Completion from an older async task.
        let final = try XCTUnwrap(SqueezeReferenceFiles.load(root).first)
        XCTAssertTrue(final.local_hidden); XCTAssertTrue(final.backend_excluded); XCTAssertTrue(final.synced)
        XCTAssertEqual(final.reference.release, 11)
    }
}
