import Foundation
import Security
import XCTest
@testable import TooMuchTrash

@MainActor
private final class MemoryVault: CredentialVault {
    var values: [URL: InstallationCredential] = [:]
    var failSave = false
    var failLoad = false
    var saves = 0
    func load(origin: URL) throws -> InstallationCredential? {
        if failLoad { throw ClientError.storage }
        return values[origin]
    }
    func save(_ credential: InstallationCredential, origin: URL) throws {
        if failSave { throw ClientError.storage }
        saves += 1
        values[origin] = credential
    }
    func remove(origin: URL) throws {
        if failSave { throw ClientError.storage }
        values.removeValue(forKey: origin)
    }
}

@MainActor
private final class StubAPI: CollectorAPI {
    let id = UUID()
    var meErrors: [Error] = []
    var refreshError: Error?
    var enrollError: Error?
    var uploadError: Error?
    var beforeUpload: (() async -> Void)?
    var endError: Error?
    var beforeEnd: (() async -> Void)?
    var endCalls = 0
    var endID: UUID?
    var acceptedUploads: [UUID: MediaReceipt] = [:]
    var meCalls = 0
    var refreshCalls = 0
    var enrollCalls = 0
    var invitesSeen: [String] = []
    var uploadCalls = 0
    var episodeUploadCalls = 0
    var episodeSupported = false
    var resumableEpisodeSupported = false
    var resumableChunkLimits: [UUID: Int] = [:]
    var beforeResumableUpload: ((UUID) async throws -> Void)?
    var developmentSession = false
    var developmentVideoDeleteVersion: Int?
    var developmentContinuousDeleteVersion: Int?
    var squeezeReferenceContractVersion: Int?
    var deletedSqueezeIDs: [UUID] = []
    var deletedFullIDs: [UUID] = []
    var videoDeleteError: ClientError?
    var deletedVideoIDs: [UUID] = []
    var reachable = false
    var servers: [AvailableServer] = []
    var catalogError: Error?
    var confirmedID: UUID?
    var delayProbe = false
    var probeContinuation: CheckedContinuation<Bool, Never>?
    var tokensSeen: [String] = []

    var enrollment: Enrollment {
        Enrollment(installationID: id, accessToken: "test-access", refreshToken: "test-refresh",
                   tokenType: "Bearer", expiresIn: 900, refreshExpiresIn: 2592000)
    }
    func enroll(invite: String, name: String?) async throws -> Enrollment {
        enrollCalls += 1
        invitesSeen.append(invite)
        if let enrollError { throw enrollError }
        return enrollment
    }
    func refresh(token: String) async throws -> AccessToken {
        refreshCalls += 1
        if let refreshError { throw refreshError }
        return AccessToken(accessToken: "test-refreshed", tokenType: "Bearer", expiresIn: 900)
    }
    func me(token: String) async throws -> Installation {
        meCalls += 1
        tokensSeen.append(token)
        if !meErrors.isEmpty { throw meErrors.removeFirst() }
        return Installation(installationID: confirmedID ?? id, installationName: "Test iPhone",
                            quotaBytes: 1000000, quotaUploads: 10, usedBytes: 0, usedUploads: 0, mediaContractVersion: 1,
                            episodeContractVersion: episodeSupported ? 1 : nil,
                            squeezeReferenceContractVersion: squeezeReferenceContractVersion,
                            developmentContinuousDeleteVersion: developmentContinuousDeleteVersion,
                            resumableEpisodeContractVersion: resumableEpisodeSupported ? 1 : nil, developmentSession: developmentSession,
                            developmentVideoDeleteVersion: developmentVideoDeleteVersion)
    }
    func upload(file: URL, token: String) async throws -> MediaReceipt {
        uploadCalls += 1
        await beforeUpload?()
        if let uploadError { throw uploadError }
        return MediaReceipt(id: UUID(), status: "queued", filename: "pickup.mov", sizeBytes: 10)
    }
    func upload(file: URL, captureID: UUID, token: String,
                progress: @escaping @MainActor @Sendable (Int64, Int64) -> Void) async throws -> MediaReceipt {
        let prior = try await upload(file: file, token: token)
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        let receipt = MediaReceipt(id: prior.id, status: prior.status, filename: prior.filename, sizeBytes: size, clientCaptureID: captureID)
        progress(10, 10)
        return receipt
    }
    func media(id: UUID, token: String) async throws -> MediaReceipt {
        MediaReceipt(id: id, status: "completed", filename: "pickup.mov", sizeBytes: 10)
    }
    func uploadEpisode(directory: URL, episodeID: UUID, token: String,
                       progress: @escaping @MainActor @Sendable (Int64, Int64) -> Void) async throws -> MediaReceipt {
        episodeUploadCalls += 1
        let names = ["video.mp4", "imu.jsonl", "poses.jsonl", "manifest.json"]
        let total = try names.reduce(Int64(0)) { sum, name in
            let attrs = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)
            return sum + (attrs[.size] as? NSNumber)!.int64Value
        }
        progress(total, total)
        return MediaReceipt(id: UUID(), status: "queued", filename: "video.mp4", sizeBytes: total,
                            clientCaptureID: episodeID, episodeBundleSHA256: try CaptureQueue.episodeDigest(folder: directory))
    }
    func uploaded(captureID: UUID, token: String) async throws -> MediaReceipt {
        guard let receipt = acceptedUploads[captureID] else { throw ClientError.missingMedia }
        return receipt
    }
    func uploadResumableEpisode(directory: URL, episodeID: UUID, token: String, chunkLimit: Int,
                                progress: @escaping @MainActor @Sendable (Int64, Int64) -> Void) async throws -> MediaReceipt {
        resumableChunkLimits[episodeID] = chunkLimit
        try await beforeResumableUpload?(episodeID)
        return try await uploadEpisode(directory: directory, episodeID: episodeID, token: token, progress: progress)
    }
    func deleteSqueeze(squeezeID: UUID, token: String) async throws {
        deletedSqueezeIDs.append(squeezeID)
        if let videoDeleteError { throw videoDeleteError }
    }
    func deleteContinuous(recordingID: UUID, token: String) async throws {
        deletedFullIDs.append(recordingID)
        if let videoDeleteError { throw videoDeleteError }
    }
    func deleteVideo(captureID: UUID, token: String) async throws {
        deletedVideoIDs.append(captureID)
        if let videoDeleteError { throw videoDeleteError }
    }
    func endSession(refreshToken: String) async throws -> EndSessionReceipt {
        endCalls += 1
        await beforeEnd?()
        if let endError { throw endError }
        return EndSessionReceipt(installationID: endID ?? id, revoked: true)
    }
    func availableServers() async throws -> [AvailableServer] {
        if let catalogError { throw catalogError }
        return servers
    }

    func adminReachable() async -> Bool {
        if delayProbe { return await withCheckedContinuation { probeContinuation = $0 } }
        return reachable
    }
}

@MainActor
final class OnboardingTests: XCTestCase {
    private let origin = URL(string: "https://collector.example.test")!
    private func configuration() throws -> APIConfiguration {
        try APIConfiguration(publicURL: origin.absoluteString, privateAdminURL: "https://admin.example.test:8443")
    }
    private func queueDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tmt-tests-\(UUID().uuidString)")
    }
    private func account(_ api: StubAPI, _ vault: MemoryVault, queue: CaptureQueue? = nil) throws -> AccountSession {
        AccountSession(configuration: try configuration(), vault: vault,
                       queue: queue ?? CaptureQueue(directory: queueDirectory()), apiFactory: { _ in api })
    }
    private func seed(_ api: StubAPI, _ vault: MemoryVault, expired: Bool = false) throws {
        var credential = try InstallationCredential(enrollment: api.enrollment)
        if expired { credential.accessExpiresAt = .distantPast }
        vault.values[origin] = credential
    }

    func testEpisodeUploadKeepsAllFilesAndRequiresMatchingBundleDigest() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        api.episodeSupported = true
        try seed(api, vault)
        let queue = CaptureQueue(directory: root)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let owner = try XCTUnwrap(session.captureOwner)
        let id = UUID(), ownerFolder = try queue.recordingDirectory(origin: owner.origin, installationID: owner.installationID)
        let folder = ownerFolder.appendingPathComponent("episode-\(id.uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["video.mp4", "imu.jsonl", "poses.jsonl"] {
            try Data("test".utf8).write(to: folder.appendingPathComponent(name))
        }
        try Data("{\"episode_id\":\"\(id.uuidString)\",\"complete\":false}".utf8).write(to: folder.appendingPathComponent("manifest.json"))
        session.queueEpisode(folder, id: id, owner: owner)
        await session.uploadPending()
        XCTAssertEqual(api.episodeUploadCalls, 1)
        XCTAssertNotNil(queue.captures.first?.receipt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("imu.jsonl").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("poses.jsonl").path))
    }

    func testManualDeleteRemovesOnlySelectedLocalRecording() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try seed(api, vault)
        let queue = CaptureQueue(directory: root)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let owner = try XCTUnwrap(session.captureOwner)
        let id = UUID()
        let ownerFolder = try queue.recordingDirectory(origin: owner.origin, installationID: owner.installationID)
        let episode = ownerFolder.appendingPathComponent("episode-\(id.uuidString.lowercased())")
        try FileManager.default.createDirectory(at: episode, withIntermediateDirectories: true)
        for name in ["video.mp4", "imu.jsonl", "poses.jsonl"] {
            try Data("test".utf8).write(to: episode.appendingPathComponent(name))
        }
        try Data("{\"episode_id\":\"\(id.uuidString)\",\"complete\":false}".utf8).write(to: episode.appendingPathComponent("manifest.json"))
        session.queueEpisode(episode, id: id, owner: owner)
        let otherFile = root.appendingPathComponent("other.mov")
        try Data("test".utf8).write(to: otherFile)
        session.queueCapture(otherFile, owner: owner)

        let deleted = await session.deleteLocalCapture(id)
        XCTAssertTrue(deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: episode.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherFile.path))
        XCTAssertEqual(CaptureQueue(directory: root).captures.map(\.filename), ["other.mov"])
        XCTAssertEqual(api.episodeUploadCalls, 0)
    }

    func testDeveloperDeleteRetainsLocalCopyUntilBackendAcknowledges() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        api.developmentSession = true
        api.developmentVideoDeleteVersion = 1
        try seed(api, vault)
        let queue = CaptureQueue(directory: root), session = try account(api, vault, queue: queue)
        await session.bootstrap()
        XCTAssertTrue(session.supportsBackendVideoDeletion)
        let file = root.appendingPathComponent("owned.mov")
        try Data("test".utf8).write(to: file)
        session.queueCapture(file, owner: try XCTUnwrap(session.captureOwner))
        let capture = try XCTUnwrap(queue.captures.first)
        let unsyncedFailure = await session.deleteCaptureHereAndBackend(capture.id)
        XCTAssertNotNil(unsyncedFailure)
        XCTAssertTrue(api.deletedVideoIDs.isEmpty)
        try queue.record(MediaReceipt(id: UUID(), status: "completed", filename: "owned.mov", sizeBytes: 4,
                                      clientCaptureID: capture.id), for: capture.id)

        api.videoDeleteError = .server
        let failed = await session.deleteCaptureHereAndBackend(capture.id)
        XCTAssertNotNil(failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNotNil(queue.captures.first?.receipt)

        api.videoDeleteError = nil
        let succeeded = await session.deleteCaptureHereAndBackend(capture.id)
        XCTAssertNil(succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(queue.captures.isEmpty)
        XCTAssertEqual(api.deletedVideoIDs, [capture.id, capture.id])
    }

    func testTwoEpisodesShareFourChunkSlotsAndAnUploadConflictDoesNotStopTheQueue() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        api.episodeSupported = true
        api.resumableEpisodeSupported = true
        try seed(api, vault)
        let queue = CaptureQueue(directory: root), session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let owner = try XCTUnwrap(session.captureOwner)
        let ownerFolder = try queue.recordingDirectory(origin: owner.origin, installationID: owner.installationID)
        let episodes = (0..<3).map { _ in UUID() }
        for id in episodes {
            let folder = ownerFolder.appendingPathComponent("episode-\(id.uuidString.lowercased())", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["video.mp4", "imu.jsonl", "poses.jsonl"] {
                try Data("test".utf8).write(to: folder.appendingPathComponent(name))
            }
            try Data("{\"episode_id\":\"\(id.uuidString)\",\"complete\":false}".utf8).write(to: folder.appendingPathComponent("manifest.json"))
            session.queueEpisode(folder, id: id, owner: owner)
        }

        let bothStarted = expectation(description: "Two episodes upload concurrently")
        bothStarted.expectedFulfillmentCount = 2
        var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]
        api.beforeResumableUpload = { id in
            guard id != episodes[2] else { return }
            await withCheckedContinuation { continuation in
                waiting[id] = continuation
                bothStarted.fulfill()
            }
            if id == episodes[0] { throw ClientError.idempotencyConflict }
        }
        let upload = Task { await session.uploadPending() }
        await fulfillment(of: [bothStarted], timeout: 5)
        XCTAssertEqual(Set(session.uploadProgress.keys), Set(episodes.prefix(2)))
        XCTAssertEqual(api.resumableChunkLimits, [episodes[0]: 2, episodes[1]: 2])
        for continuation in waiting.values { continuation.resume() }
        await upload.value
        XCTAssertEqual(api.resumableChunkLimits[episodes[2]], 4)
        XCTAssertNotNil(queue.captures.first(where: { $0.id == episodes[0] })?.uploadBlocked)
        XCTAssertEqual(Set(queue.captures.filter { $0.receipt != nil }.map(\.id)), Set(episodes.dropFirst()))
        XCTAssertTrue(session.uploadProgress.isEmpty)
    }

    func testEpisodeLookupWithMismatchedDigestDoesNotMarkSynced() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        api.episodeSupported = true
        try seed(api, vault)
        let queue = CaptureQueue(directory: root), session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let owner = try XCTUnwrap(session.captureOwner), id = UUID()
        let ownerFolder = try queue.recordingDirectory(origin: owner.origin, installationID: owner.installationID)
        let folder = ownerFolder.appendingPathComponent("episode-\(id.uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["video.mp4", "imu.jsonl", "poses.jsonl"] { try Data("test".utf8).write(to: folder.appendingPathComponent(name)) }
        try Data("{\"episode_id\":\"\(id.uuidString)\",\"complete\":false}".utf8).write(to: folder.appendingPathComponent("manifest.json"))
        session.queueEpisode(folder, id: id, owner: owner)
        let capture = try XCTUnwrap(queue.captures.first)
        api.acceptedUploads[id] = MediaReceipt(id: UUID(), status: "queued", filename: "video.mp4", sizeBytes: try queue.storedSize(for: capture),
                                              clientCaptureID: id, episodeBundleSHA256: String(repeating: "0", count: 64))
        await session.uploadPending()
        XCTAssertNil(queue.captures.first?.receipt)
        XCTAssertNotNil(queue.captures.first?.uploadBlocked)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("video.mp4").path))
    }

    func testNoCredentialDoesNotAuthorizeOrCallMe() async throws {
        let api = StubAPI(), vault = MemoryVault()
        let session = try account(api, vault)
        await session.bootstrap()
        XCTAssertEqual(session.phase, .home)
        XCTAssertEqual(api.meCalls, 0)
        await session.continueLogin()
        XCTAssertEqual(session.phase, .home)
    }

    func testSensorOverlayRequiresValidatedDevelopmentSession() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let session = try account(api, vault)
        XCTAssertFalse(session.showDeveloperSensorOverlay)
        await session.bootstrap()
        XCTAssertFalse(session.showDeveloperSensorOverlay)
        api.developmentSession = true
        await session.continueLogin()
        XCTAssertTrue(session.showDeveloperSensorOverlay)
    }

    func testConfiguringFirstServerUpdatesHomeInstructions() async throws {
        let keys = ["collectorPublicOrigin", "privateAdminOrigin", "simulatorLocalBackend",
                    "adminNetworkCollectorOrigin", "adminNetworkPrivateOrigin"]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        let api = StubAPI(), vault = MemoryVault()
        let session = AccountSession(configuration: nil, vault: vault,
                                     queue: CaptureQueue(directory: queueDirectory()), apiFactory: { _ in api })
        XCTAssertEqual(session.message, "Collector server is not configured. Contact your administrator.")
        await session.configure(try configuration())
        XCTAssertEqual(session.message, "Register with an invite to begin collecting.")
        XCTAssertEqual(session.phase, .home)
        XCTAssertEqual(api.meCalls, 0)
    }

    func testSavedCredentialMustBeValidated() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let session = try account(api, vault)
        XCTAssertEqual(session.phase, .home)
        await session.bootstrap()
        XCTAssertEqual(session.phase, .authorized)
        XCTAssertEqual(api.meCalls, 1)
        XCTAssertEqual(session.installation?.installationID, api.id)
    }

    func testOfflinePreservesCredentialsAndRetrySucceeds() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        api.meErrors = [URLError(.notConnectedToInternet)]
        let session = try account(api, vault)
        await session.bootstrap()
        XCTAssertEqual(session.phase, .retry)
        XCTAssertNotNil(vault.values[origin])
        XCTAssertEqual(vault.saves, 0)
        await session.continueLogin()
        XCTAssertEqual(session.phase, .authorized)
    }

    func testRevokedCredentialDoesNotRefreshOrDelete() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        api.meErrors = [ClientError.unauthorized("access_revoked")]
        let session = try account(api, vault)
        await session.bootstrap()
        XCTAssertEqual(session.phase, .needsInvite)
        XCTAssertEqual(api.refreshCalls, 0)
        XCTAssertNotNil(vault.values[origin])
    }

    func testExpiredAccessRefreshesAndPersistsBeforeValidation() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault, expired: true)
        let session = try account(api, vault)
        await session.bootstrap()
        XCTAssertEqual(session.phase, .authorized)
        XCTAssertEqual(api.refreshCalls, 1)
        XCTAssertEqual(api.tokensSeen, ["test-refreshed"])
        XCTAssertEqual(vault.values[origin]?.accessToken, "test-refreshed")
    }

    func testInvalidRefreshRequiresInviteAndRetainsOriginal() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault, expired: true)
        api.refreshError = ClientError.unauthorized("refresh_invalid")
        let session = try account(api, vault)
        await session.bootstrap()
        XCTAssertEqual(session.phase, .needsInvite)
        XCTAssertEqual(vault.values[origin]?.accessToken, "test-access")
    }

    func testAccessInvalidRefreshesOnceOnly() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        api.meErrors = [ClientError.unauthorized("access_invalid"), ClientError.unauthorized("access_invalid")]
        let session = try account(api, vault)
        await session.bootstrap()
        XCTAssertEqual(api.refreshCalls, 1)
        XCTAssertEqual(api.meCalls, 2)
        XCTAssertEqual(session.phase, .needsInvite)
    }

    func testRefreshNetworkFailureIsRetryable() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault, expired: true)
        api.refreshError = URLError(.timedOut)
        let session = try account(api, vault)
        await session.bootstrap()
        XCTAssertEqual(session.phase, .retry)
        XCTAssertNotNil(vault.values[origin])
    }

    func testSuccessfulEnrollmentStoresAndValidates() async throws {
        let api = StubAPI(), vault = MemoryVault()
        let session = try account(api, vault)
        let result = await session.register(invite: "test-invite", name: "Field iPhone")
        XCTAssertTrue(result)
        XCTAssertEqual(vault.saves, 1)
        XCTAssertEqual(api.meCalls, 1)
        XCTAssertEqual(session.phase, .authorized)
    }

    func testInviteWordsArePassedToBackendForNormalization() async throws {
        let api = StubAPI(), vault = MemoryVault()
        let session = try account(api, vault)
        let result = await session.register(invite: "  Abandon\t  ABILITY\n", name: "")
        XCTAssertTrue(result)
        XCTAssertEqual(api.invitesSeen, ["Abandon\t  ABILITY"])
    }

    func testWhitespaceOnlyInviteDoesNotEnroll() async throws {
        let api = StubAPI(), vault = MemoryVault()
        let session = try account(api, vault)
        let result = await session.register(invite: " \t\n", name: "")
        XCTAssertFalse(result)
        XCTAssertEqual(api.enrollCalls, 0)
        XCTAssertEqual(vault.saves, 0)
    }

    func testInvalidInviteDoesNotStore() async throws {
        let api = StubAPI(), vault = MemoryVault()
        api.enrollError = ClientError.invitationInvalid
        let session = try account(api, vault)
        let result = await session.register(invite: "test-invite", name: "")
        XCTAssertFalse(result)
        XCTAssertEqual(vault.saves, 0)
        XCTAssertEqual(api.meCalls, 0)
        XCTAssertFalse(session.message.contains("may have been consumed"))
    }

    func testLostEnrollmentResponseWarnsAndDoesNotRetry() async throws {
        let api = StubAPI(), vault = MemoryVault()
        api.enrollError = URLError(.networkConnectionLost)
        let session = try account(api, vault)
        let result = await session.register(invite: "test-invite", name: "")
        XCTAssertFalse(result)
        XCTAssertEqual(api.enrollCalls, 1)
        XCTAssertEqual(vault.saves, 0)
        XCTAssertTrue(session.message.contains("may have been consumed"))
    }

    func testFailedKeychainWriteDoesNotAuthorize() async throws {
        let api = StubAPI(), vault = MemoryVault()
        vault.failSave = true
        let session = try account(api, vault)
        let result = await session.register(invite: "test-invite", name: "")
        XCTAssertFalse(result)
        XCTAssertEqual(session.phase, .retry)
        XCTAssertEqual(api.meCalls, 0)
        XCTAssertTrue(session.message.contains("may have consumed"))
    }

    func testKeychainReadFailureIsNotMistakenForMissingCredential() async throws {
        let api = StubAPI(), vault = MemoryVault()
        vault.failLoad = true
        let session = try account(api, vault)
        await session.bootstrap()
        XCTAssertEqual(session.phase, .retry)
        XCTAssertEqual(api.meCalls, 0)
    }

    func testMismatchedInstallationIdentityDoesNotAuthorize() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        api.confirmedID = UUID()
        let session = try account(api, vault)
        await session.bootstrap()
        XCTAssertEqual(session.phase, .retry)
        XCTAssertNil(session.installation)
    }

    func testAdminHiddenUntilPrivateReachabilityAndHiddenOnSuspension() async throws {
        let api = StubAPI(), vault = MemoryVault()
        let session = try account(api, vault)
        XCTAssertFalse(session.adminVisible)
        await session.probeAdmin()
        XCTAssertFalse(session.adminVisible)
        api.reachable = true
        await session.probeAdmin()
        XCTAssertTrue(session.adminVisible)
        session.hideAdmin()
        XCTAssertFalse(session.adminVisible)
        api.reachable = false
        let destination = await session.verifiedAdminURL()
        XCTAssertNil(destination)
    }

    func testDiscoveryRecoversAdminFromStaleSavedOriginWithoutSwitchingSession() async throws {
        let stale = try configuration()
        let offline = StubAPI(), production = StubAPI(), vault = MemoryVault()
        try seed(offline, vault)
        let oldCredential = vault.values[origin]
        production.reachable = true
        production.catalogError = ClientError.network
        let session = AccountSession(configuration: stale, vault: vault,
            queue: CaptureQueue(directory: queueDirectory()), discoverAdminServers: true,
            apiFactory: { $0.privateAdminOrigin == APIConfiguration.productionNetwork.privateAdminOrigin ? production : offline })
        await session.probeAdmin()
        XCTAssertTrue(session.adminVisible)
        XCTAssertEqual(session.configuration, stale)
        XCTAssertEqual(vault.values[origin], oldCredential)
        XCTAssertEqual(vault.saves, 0)
        XCTAssertEqual(offline.enrollCalls, 0)
        XCTAssertEqual(production.enrollCalls, 0)
        let admin = await session.verifiedAdminURL()
        XCTAssertEqual(admin?.absoluteString, APIConfiguration.productionAdminURL)
        XCTAssertEqual(session.availableServers.count, 1)
        production.reachable = false
        await session.probeAdmin()
        XCTAssertFalse(session.adminVisible)
        XCTAssertTrue(session.availableServers.isEmpty)
        XCTAssertEqual(session.configuration, stale)
    }

    func testDiscoveredCandidatesRequireTheirOwnIdentityProbe() async throws {
        let production = StubAPI(), development = StubAPI(), offline = StubAPI()
        production.reachable = true
        production.servers = [.known(.productionNetwork), .known(.developmentNetwork)]
        let session = AccountSession(configuration: .productionNetwork, vault: MemoryVault(),
            queue: CaptureQueue(directory: queueDirectory()), discoverAdminServers: true,
            apiFactory: {
                if $0.privateAdminOrigin == APIConfiguration.productionNetwork.privateAdminOrigin { return production }
                if $0.privateAdminOrigin == APIConfiguration.developmentNetwork.privateAdminOrigin { return development }
                return offline
            })
        await session.refreshServers()
        XCTAssertEqual(session.availableServers.count, 1)
        development.reachable = true
        await session.refreshServers()
        XCTAssertEqual(session.availableServers.count, 2)
        XCTAssertEqual(session.configuration, .productionNetwork)
        session.suspend()
        XCTAssertFalse(session.adminVisible)
        XCTAssertTrue(session.availableServers.isEmpty)
    }

    func testCatalogAddsAnotherCompatibleAppNodeWithoutChangingCollector() async throws {
        let production = StubAPI(), other = StubAPI(), offline = StubAPI()
        production.reachable = true
        other.reachable = true
        let additional = AvailableServer(id: "another-dev", name: "Another developer",
            collectorOrigin: "https://too-much-trash-another-dev.mongoose-bonito.ts.net:10000",
            adminOrigin: "https://too-much-trash-another-dev.mongoose-bonito.ts.net:8443")
        production.servers = [.known(.productionNetwork), additional]
        let session = AccountSession(configuration: .productionNetwork, vault: MemoryVault(),
            queue: CaptureQueue(directory: queueDirectory()), discoverAdminServers: true,
            apiFactory: {
                if $0 == .productionNetwork { return production }
                if $0 == additional.configuration { return other }
                return offline
            })
        await session.refreshServers()
        XCTAssertTrue(session.availableServers.contains(additional))
        XCTAssertEqual(session.configuration, .productionNetwork)
        XCTAssertEqual(other.enrollCalls, 0)
    }

    func testLocalAdminReachabilityCannotGrantNetworkAdminView() async throws {
        guard APIConfiguration.supportsSimulatorLocal else { throw XCTSkip("Debug Simulator only") }
        let local = try APIConfiguration(publicURL: "http://localhost:8082",
            privateAdminURL: "http://localhost:8081", simulatorLocal: true)
        let api = StubAPI(), vault = MemoryVault()
        api.reachable = true
        let session = AccountSession(configuration: local,
                                     vault: vault, queue: CaptureQueue(directory: queueDirectory()),
                                     apiFactory: { _ in api })
        await session.probeAdmin()
        XCTAssertFalse(session.adminVisible)
        let destination = await session.verifiedAdminURL()
        XCTAssertNil(destination)
    }

    func testMixedLocalCollectorUsesHTTPSAdminIdentity() async throws {
        guard let local = APIConfiguration.localCollector else { throw XCTSkip("Debug Simulator only") }
        let api = StubAPI()
        api.reachable = true
        let session = AccountSession(configuration: local, vault: MemoryVault(),
            queue: CaptureQueue(directory: queueDirectory()), apiFactory: { _ in api })
        await session.probeAdmin()
        XCTAssertTrue(session.adminVisible)
        let destination = await session.verifiedAdminURL()
        XCTAssertEqual(destination, local.privateAdminOrigin)
        api.reachable = false
        let denied = await session.verifiedAdminURL()
        XCTAssertNil(denied)
    }

    func testNetworkLossFallsBackWithoutReassigningCredentialsAndRecoversMenus() async throws {
        guard APIConfiguration.supportsSimulatorLocal else { throw XCTSkip("Debug Simulator only") }
        let keys = ["collectorPublicOrigin", "privateAdminOrigin", "simulatorLocalBackend",
                    "adminNetworkCollectorOrigin", "adminNetworkPrivateOrigin"]
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previous) {
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        api.reachable = true
        let remote = try configuration()
        let session = AccountSession(configuration: remote, vault: vault,
                                     queue: CaptureQueue(directory: queueDirectory()),
                                     automaticallyUseLocalCollector: true, apiFactory: { _ in api })
        await session.bootstrap()
        XCTAssertTrue(session.adminVisible)
        api.reachable = false
        await session.probeAdmin()
        XCTAssertFalse(session.adminVisible)
        XCTAssertEqual(session.configuration, remote)
        XCTAssertEqual(session.phase, .authorized)
        XCTAssertNotNil(session.captureOwner)
        XCTAssertNotNil(vault.values[origin])
        XCTAssertEqual(session.adminNetworkConfiguration, remote)
        XCTAssertEqual(APIConfiguration.savedAdminNetwork(), remote)
        api.reachable = true
        await session.probeAdmin()
        XCTAssertTrue(session.adminVisible)
        let destination = await session.verifiedAdminURL()
        XCTAssertEqual(destination, remote.privateAdminOrigin)
        XCTAssertEqual(session.configuration, remote)
    }

    func testLocalAdminHandoffRequiresNetworkAndLocalIdentity() async throws {
        guard let local = APIConfiguration.localCollector else { throw XCTSkip("Debug Simulator only") }
        let networkAPI = StubAPI(), localAPI = StubAPI()
        networkAPI.reachable = true
        let session = AccountSession(configuration: local, vault: MemoryVault(),
                                     queue: CaptureQueue(directory: queueDirectory()),
                                     adminNetworkConfiguration: try configuration(),
                                     apiFactory: { $0.simulatorLocal ? localAPI : networkAPI })
        await session.probeAdmin()
        XCTAssertTrue(session.adminVisible)
        let unavailable = await session.verifiedAdminURL()
        XCTAssertNil(unavailable)
        localAPI.reachable = true
        let destination = await session.verifiedAdminURL()
        XCTAssertEqual(destination, local.privateAdminOrigin)
        XCTAssertTrue(session.adminVisible)
        networkAPI.reachable = false
        let denied = await session.verifiedAdminURL()
        XCTAssertNil(denied)
    }

    func testOfflineUploadRetainsQueueFileAndCredentials() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let directory = queueDirectory()
        let queue = CaptureQueue(directory: directory)
        let file = directory.appendingPathComponent("pickup.mov")
        try Data("test-video".utf8).write(to: file)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        session.queueCapture(file, owner: session.captureOwner)
        api.uploadError = URLError(.notConnectedToInternet)
        await session.uploadPending()
        XCTAssertEqual(session.phase, .authorized)
        XCTAssertEqual(queue.captures.count, 1)
        XCTAssertNil(queue.captures[0].receipt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNotNil(vault.values[origin])
        let restored = CaptureQueue(directory: directory)
        XCTAssertEqual(restored.captures, queue.captures)
    }

    func testSuccessfulUploadIsNotSentAgainAndRetainsLocalFile() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let directory = queueDirectory(), queue = CaptureQueue(directory: directory)
        let file = directory.appendingPathComponent("pickup.mov")
        try Data("test-video".utf8).write(to: file)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        session.queueCapture(file, owner: session.captureOwner)
        await session.uploadPending()
        await session.uploadPending()
        XCTAssertEqual(api.uploadCalls, 1)
        XCTAssertNotNil(queue.captures[0].receipt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        await session.refreshUploadStatus()
        XCTAssertEqual(queue.captures[0].receipt?.status, "completed")
    }

    private func expiredVideo(in root: URL, installationID: UUID) throws -> CaptureQueue {
        let initial = CaptureQueue(directory: root)
        let file = root.appendingPathComponent("expired.mov")
        try Data("test-video".utf8).write(to: file)
        try initial.enqueue(file: file, origin: origin, installationID: installationID)
        var captures = initial.captures
        captures[0].createdAt = Date().addingTimeInterval(-73 * 3600)
        try JSONEncoder().encode(captures).write(to: root.appendingPathComponent("upload-queue.json"))
        return CaptureQueue(directory: root)
    }

    func testRetentionKeepsVideoDuringFinalUploadAndStartsConfirmedWindow() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try seed(api, vault)
        let queue = try expiredVideo(in: root, installationID: api.id)
        let capture = try XCTUnwrap(queue.captures.first)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let started = expectation(description: "Final transfer started")
        var transfer: CheckedContinuation<Void, Never>?
        api.beforeUpload = {
            await withCheckedContinuation {
                transfer = $0
                started.fulfill()
            }
        }

        let cleanup = try XCTUnwrap(session.checkRetention())
        await fulfillment(of: [started], timeout: 5)
        XCTAssertNotNil(session.uploadProgress[capture.id])
        XCTAssertNil(session.checkRetention())
        let deletedDuringUpload = await session.deleteLocalCapture(capture.id)
        XCTAssertFalse(deletedDuringUpload)
        XCTAssertTrue(FileManager.default.fileExists(atPath: queue.file(for: capture).path))
        transfer?.resume()
        await cleanup.value
        XCTAssertEqual(api.uploadCalls, 1)
        let synced = try XCTUnwrap(queue.captures.first)
        XCTAssertNotNil(synced.receipt)
        XCTAssertFalse(synced.isExpired(at: Date()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: queue.file(for: synced).path))
    }

    func testRetentionClearsExpiredVideoAfterFailedFinalAttempt() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try seed(api, vault)
        let queue = try expiredVideo(in: root, installationID: api.id)
        let capture = try XCTUnwrap(queue.captures.first)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        api.uploadError = URLError(.notConnectedToInternet)
        let cleanup = try XCTUnwrap(session.checkRetention())
        await cleanup.value
        XCTAssertEqual(api.uploadCalls, 1)
        XCTAssertTrue(queue.captures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.file(for: capture).path))
    }

    func testOldInstallationAndOriginQueueEntriesAreNeverUploaded() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let directory = queueDirectory(), queue = CaptureQueue(directory: directory)
        let file = directory.appendingPathComponent("pickup.mov")
        try Data("test-video".utf8).write(to: file)
        try queue.enqueue(file: file, origin: origin, installationID: UUID())
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        await session.uploadPending()
        XCTAssertEqual(api.uploadCalls, 0)
        XCTAssertEqual(queue.captures.count, 1)
        XCTAssertTrue(queue.matching(origin: URL(string: "https://other.example.test")!, installationID: api.id).isEmpty)
    }

    func testRejectedVideoDoesNotBlockLaterVideo() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let directory = queueDirectory(), queue = CaptureQueue(directory: directory)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        for name in ["invalid.mov", "valid.mov"] {
            let file = directory.appendingPathComponent(name)
            try Data("video".utf8).write(to: file)
            session.queueCapture(file, owner: session.captureOwner)
        }
        api.uploadError = ClientError.unsupportedMedia
        await session.uploadPending()
        XCTAssertNotNil(queue.captures[0].uploadBlocked)
        XCTAssertNil(queue.captures[1].uploadBlocked)
        api.uploadError = nil
        await session.uploadPending()
        XCTAssertNil(queue.captures[0].receipt)
        XCTAssertNotNil(queue.captures[1].receipt)
        XCTAssertEqual(session.unsyncedVideoCount, 1)
        XCTAssertEqual(session.syncProgress, 0.5)
    }

    func testRateLimitBlocksImmediateEnrollmentRetry() async throws {
        let api = StubAPI(), vault = MemoryVault()
        api.enrollError = ClientError.rateLimited(60)
        let session = try account(api, vault)
        _ = await session.register(invite: "test-invite", name: "")
        XCTAssertNotNil(session.retryNotBefore)
        XCTAssertFalse(session.message.contains("may have been consumed"))
        _ = await session.register(invite: "test-invite", name: "")
        XCTAssertEqual(api.enrollCalls, 1)
        XCTAssertEqual(vault.saves, 0)
    }

    func testInFlightAdminProbeCannotShowButtonAfterSuspension() async throws {
        let api = StubAPI(), vault = MemoryVault()
        api.delayProbe = true
        let session = try account(api, vault)
        let probe = Task { await session.probeAdmin() }
        while api.probeContinuation == nil { await Task.yield() }
        session.suspend()
        api.probeContinuation?.resume(returning: true)
        await probe.value
        XCTAssertFalse(session.adminVisible)
    }

    func testRevokedUploadRetainsQueueAndDoesNotRefresh() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let directory = queueDirectory(), queue = CaptureQueue(directory: directory)
        let file = directory.appendingPathComponent("pickup.mov")
        try Data("test-video".utf8).write(to: file)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        session.queueCapture(file, owner: session.captureOwner)
        api.uploadError = ClientError.unauthorized("access_revoked")
        await session.uploadPending()
        XCTAssertEqual(session.phase, .needsInvite)
        XCTAssertEqual(api.refreshCalls, 0)
        XCTAssertNil(queue.captures[0].receipt)
        XCTAssertNotNil(vault.values[origin])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testLateRecordingCompletionRetainsOriginalOwner() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let directory = queueDirectory(), queue = CaptureQueue(directory: directory)
        let file = directory.appendingPathComponent("pickup.mov")
        try Data("test-video".utf8).write(to: file)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let owner = session.captureOwner
        session.returnHome()
        session.queueCapture(file, owner: owner)
        XCTAssertEqual(queue.captures[0].installationID, api.id)
    }

    func testCorruptQueueIsNotOverwritten() throws {
        let directory = queueDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifest = directory.appendingPathComponent("upload-queue.json")
        let original = Data("invalid-json".utf8)
        try original.write(to: manifest)
        let queue = CaptureQueue(directory: directory)
        let file = directory.appendingPathComponent("pickup.mov")
        try Data("test-video".utf8).write(to: file)
        XCTAssertTrue(queue.storageUnavailable)
        XCTAssertThrowsError(try queue.enqueue(file: file, origin: origin, installationID: UUID()))
        XCTAssertEqual(try Data(contentsOf: manifest), original)
    }

    func testRealKeychainRoundtripUpdateAndOriginIsolation() throws {
        let service = "org.toomuchtrash.tests.\(UUID().uuidString)"
        let vault = KeychainCredentialVault(service: service)
        defer {
            // Delete only this test's unique namespace, never app credentials.
            SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                           kSecAttrService as String: service] as CFDictionary)
        }
        let api = StubAPI()
        var credential = try InstallationCredential(enrollment: api.enrollment)
        XCTAssertNil(try vault.load(origin: origin))
        try vault.save(credential, origin: origin)
        XCTAssertEqual(try KeychainCredentialVault(service: service).load(origin: origin), credential)
        credential.accessToken = "test-updated"
        try vault.save(credential, origin: origin)
        XCTAssertEqual(try vault.load(origin: origin), credential)
        XCTAssertNil(try vault.load(origin: URL(string: "https://other.example.test")!))
        var attributes: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: origin.absoluteString,
            kSecReturnAttributes as String: true
        ] as CFDictionary, &attributes)
        XCTAssertEqual(status, errSecSuccess)
        let result = try XCTUnwrap(attributes as? [String: Any])
        XCTAssertEqual(result[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertNotEqual(result[kSecAttrSynchronizable as String] as? Bool, true)
    }

    func testEndSessionRevokesBeforeDeletingOnlyOwnedFilesAndCredentials() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let directory = queueDirectory(), queue = CaptureQueue(directory: directory)
        let owned = directory.appendingPathComponent("owned.mov")
        let other = directory.appendingPathComponent("other.mov")
        try Data("owned".utf8).write(to: owned)
        try Data("other".utf8).write(to: other)
        try queue.enqueue(file: owned, origin: origin, installationID: api.id)
        try queue.enqueue(file: other, origin: origin, installationID: UUID())
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        XCTAssertTrue(session.endSessionWarning.contains("permanently deletes"))
        let ended = await session.endSession()
        XCTAssertTrue(ended)
        XCTAssertEqual(api.endCalls, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(queue.captures.count, 1)
        XCTAssertNil(vault.values[origin])
        XCTAssertEqual(session.phase, .home)
    }

    func testFailedEndRetainsDataAndRestartRetriesWithoutAutoLogin() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let directory = queueDirectory(), queue = CaptureQueue(directory: directory)
        let file = directory.appendingPathComponent("pickup.mov")
        try Data("video".utf8).write(to: file)
        try queue.enqueue(file: file, origin: origin, installationID: api.id)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        api.endError = URLError(.networkConnectionLost)
        let failed = await session.endSession()
        XCTAssertFalse(failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(vault.values[origin]?.endingSession, true)
        XCTAssertTrue(session.endCleanupPending)
        let previousMeCalls = api.meCalls
        api.endError = nil
        let restarted = try account(api, vault, queue: CaptureQueue(directory: directory))
        await restarted.bootstrap()
        XCTAssertEqual(api.meCalls, previousMeCalls)
        XCTAssertEqual(api.endCalls, 2)
        XCTAssertEqual(restarted.phase, .home)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testUnresponsiveEndTimesOutAndLateAcknowledgementCannotDeleteFiles() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let directory = queueDirectory(), queue = CaptureQueue(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("retained.mov")
        try Data("keep this".utf8).write(to: file)
        try queue.enqueue(file: file, origin: origin, installationID: api.id)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap(); session.endOperationTimeout = 0.25
        var reply: CheckedContinuation<Void, Never>?
        api.beforeEnd = { await withCheckedContinuation { reply = $0 } }
        let ended = await session.endSession()
        XCTAssertFalse(ended)
        XCTAssertFalse(session.busy)
        XCTAssertFalse(session.isEndingSession)
        XCTAssertTrue(session.endCleanupPending)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(vault.values[origin]?.revocationConfirmed)
        let lateReply = try XCTUnwrap(reply)
        reply = nil; lateReply.resume()
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNotNil(vault.values[origin])
    }

    func testMismatchedEndAcknowledgementCannotDeleteVideos() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        api.endID = UUID()
        let directory = queueDirectory(), queue = CaptureQueue(directory: directory)
        let file = directory.appendingPathComponent("pickup.mov")
        try Data("video".utf8).write(to: file)
        try queue.enqueue(file: file, origin: origin, installationID: api.id)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let ended = await session.endSession()
        XCTAssertFalse(ended)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNotNil(vault.values[origin])
    }

    func testCommittedReceiptLookupAvoidsRetransmittingLostResponse() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let directory = queueDirectory(), queue = CaptureQueue(directory: directory)
        let file = directory.appendingPathComponent("pickup.mov")
        try Data("video".utf8).write(to: file)
        try queue.enqueue(file: file, origin: origin, installationID: api.id)
        let capture = queue.captures[0]
        api.acceptedUploads[capture.id] = MediaReceipt(id: UUID(), status: "queued", filename: "pickup.mov", sizeBytes: 5, clientCaptureID: capture.id)
        let session = try account(api, vault, queue: queue)
        await session.bootstrap()
        await session.uploadPending()
        XCTAssertEqual(api.uploadCalls, 0)
        XCTAssertNotNil(queue.captures[0].receipt)
        XCTAssertTrue(session.pendingCaptures.isEmpty)
    }

    func testAutomaticUploadsStartAfterQueueingWithoutManualTap() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let directory = queueDirectory(), queue = CaptureQueue(directory: directory)
        let session = AccountSession(configuration: try configuration(), vault: vault, queue: queue,
                                     automaticUploads: true, apiFactory: { _ in api })
        await session.bootstrap()
        let file = directory.appendingPathComponent("auto.mov")
        try Data("video".utf8).write(to: file)
        session.queueCapture(file, owner: session.captureOwner)
        for _ in 0..<100 {
            if queue.captures.first?.receipt != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(api.uploadCalls, 1)
        XCTAssertNotNil(queue.captures.first?.receipt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testForegroundConnectionLossDoesNotInterruptValidatedCaptureSession() async throws {
        let api = StubAPI(), vault = MemoryVault()
        try seed(api, vault)
        let session = try account(api, vault)
        await session.bootstrap()
        api.meErrors = [URLError(.notConnectedToInternet)]
        await session.continueLogin()
        XCTAssertEqual(session.phase, .authorized)
        XCTAssertNotNil(session.captureOwner)
    }

    func testAutomaticUploadContinuesToNextRecordingAfterAppBecomesInactive() async throws {
        let api = StubAPI(), vault = MemoryVault(), directory = queueDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try seed(api, vault)
        let queue = CaptureQueue(directory: directory)
        let session = AccountSession(configuration: try configuration(), vault: vault, queue: queue,
                                     automaticUploads: true, apiFactory: { _ in api })
        await session.bootstrap()
        api.beforeUpload = { [weak session, weak api] in
            if api?.uploadCalls == 1 { session?.suspend() }
        }
        for name in ["first.mov", "second.mov"] {
            let file = directory.appendingPathComponent(name)
            try Data("video".utf8).write(to: file)
            session.queueCapture(file, owner: session.captureOwner)
        }
        for _ in 0..<200 {
            if session.pendingCaptures.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(api.uploadCalls, 2)
        XCTAssertEqual(queue.captures.compactMap(\.receipt).count, 2)
    }
}


extension OnboardingTests {
    func testFullRecordingStartsOrJoinsWalkAndLocalDeleteKeepsClipsAndWalk() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try seed(api, vault)
        let queue = CaptureQueue(directory: root), session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let walk = try session.ensureCleanupWalkForRecording()
        XCTAssertEqual(try session.ensureCleanupWalkForRecording(), walk)
        let owner = try XCTUnwrap(session.captureOwner)
        let folder = try queue.recordingDirectory(origin: owner.origin, installationID: owner.installationID)
        let full = try ContinuousCapture(owner: folder, start: 10, cleanupSessionID: walk)
        let source = folder.appendingPathComponent("part.mp4")
        try Data([1]).write(to: source)
        try full.segment(.init(url: source, firstTimestamp: 10, lastTimestamp: 14, frameCount: 4, error: nil))
        session.refreshFullRecordings()
        let activeDelete = await session.deleteFullRecording(full.id, fromBackend: false)
        XCTAssertNotNil(activeDelete) // Open journals must never be removed.
        try full.stop(at: 14, pending: [], reason: "user_stop")
        XCTAssertTrue(try full.finishIfReady())
        XCTAssertEqual(session.cleanup.activeID, walk)
        let second = try ContinuousCapture(owner: folder, start: 20, cleanupSessionID: walk)
        let clipID = UUID(), clip = folder.appendingPathComponent("episode-\(clipID.uuidString.lowercased())")
        try FileManager.default.createDirectory(at: clip, withIntermediateDirectories: true)
        for name in ["video.mp4", "imu.jsonl", "poses.jsonl"] { try Data([1]).write(to: clip.appendingPathComponent(name)) }
        let manifest: [String: Any] = ["episode_id": clipID.uuidString, "complete": false,
            "full_session_recording_id": full.id.uuidString, "cleanup_session_id": walk.uuidString, "timing": ["press": 11]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: clip.appendingPathComponent("manifest.json"))
        session.queueEpisode(clip, id: clipID, owner: owner)
        session.refreshFullRecordings()
        let row = try XCTUnwrap(session.fullRecordings.first { $0.id == full.id })
        XCTAssertEqual(session.squeezeRecordings(in: row).map(\.id), [clipID])
        let other = try XCTUnwrap(session.fullRecordings.first { $0.id == second.id })
        XCTAssertTrue(session.squeezeRecordings(in: other).isEmpty)
        let failure = await session.deleteFullRecording(full.id, fromBackend: false)
        XCTAssertNil(failure)
        XCTAssertTrue(FileManager.default.fileExists(atPath: clip.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.directory.path))
        XCTAssertEqual(queue.captures.map(\.id), [clipID])
        XCTAssertEqual(session.cleanup.activeID, walk)
    }

    func testDeveloperFullDeletionWaitsForMatchingReceiptAndBackendAcknowledgement() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        api.developmentSession = true; api.developmentContinuousDeleteVersion = 1
        try seed(api, vault)
        let queue = CaptureQueue(directory: root), session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let owner = try XCTUnwrap(session.captureOwner)
        let folder = try queue.recordingDirectory(origin: owner.origin, installationID: owner.installationID)
        let full = try ContinuousCapture(owner: folder, start: 1)
        try full.stop(at: 2, pending: [], reason: "test")
        XCTAssertTrue(try full.finishIfReady())
        let unacknowledged = await session.deleteFullRecording(full.id, fromBackend: true)
        XCTAssertNotNil(unacknowledged); XCTAssertTrue(api.deletedFullIDs.isEmpty)
        let ack = ContinuousReceipt(recording_id: full.id, bundle_sha256: "test", size_bytes: 1, complete: true)
        try JSONEncoder().encode(ack).write(to: full.directory.appendingPathComponent("uploaded.json"))
        api.videoDeleteError = .network
        let failed = await session.deleteFullRecording(full.id, fromBackend: true)
        XCTAssertNotNil(failed); XCTAssertTrue(FileManager.default.fileExists(atPath: full.directory.path))
        api.videoDeleteError = nil
        let succeeded = await session.deleteFullRecording(full.id, fromBackend: true)
        XCTAssertNil(succeeded); XCTAssertFalse(FileManager.default.fileExists(atPath: full.directory.path))
        XCTAssertEqual(api.deletedFullIDs, [full.id, full.id])
    }
}


extension OnboardingTests {
    func testDerivedSqueezeUsesParentReceiptAndLocalDeletionKeepsRawSource() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try seed(api, vault)
        let queue = CaptureQueue(directory: root), session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let owner = try XCTUnwrap(session.sourceOwnerDirectory)
        let source = try ContinuousCapture(owner: owner, start: 7)
        try source.reference(source: "primary", phase: "press", time: 10)
        try source.reference(source: "primary", phase: "release", time: 12)
        try source.stop(at: 15, pending: [], reason: "test")
        XCTAssertTrue(try source.finishIfReady())
        session.refreshFullRecordings()
        let id = source.squeezes[0].id
        XCTAssertEqual(session.currentCaptures.map(\.id), [id])
        XCTAssertEqual(session.pendingCaptures.map(\.id), [id])
        XCTAssertTrue(queue.captures.isEmpty) // No duplicate video upload queue.
        let receipt = ContinuousReceipt(recording_id: source.id, bundle_sha256: "test", size_bytes: 1, complete: true)
        try JSONEncoder().encode(receipt).write(to: source.directory.appendingPathComponent("uploaded.json"))
        session.refreshFullRecordings()
        XCTAssertTrue(session.currentCaptures[0].isSynced)
        XCTAssertTrue(session.pendingCaptures.isEmpty)
        let raw = try Data(contentsOf: source.directory.appendingPathComponent("references.jsonl"))
        let deleted = await session.deleteLocalCapture(id)
        XCTAssertTrue(deleted)
        XCTAssertTrue(session.currentCaptures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source.directory.appendingPathComponent("references.jsonl")), raw)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.directory.path))
        session.refreshFullRecordings()
        XCTAssertTrue(session.currentCaptures.isEmpty)
        XCTAssertTrue(try SqueezeReferenceFiles.load(owner)[0].local_hidden)
    }

    func testDerivedBackendExclusionRetainsSourceAndWaitsForAcknowledgement() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        api.developmentSession = true; api.developmentVideoDeleteVersion = 1; api.squeezeReferenceContractVersion = 1
        try seed(api, vault)
        let queue = CaptureQueue(directory: root), session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let owner = try XCTUnwrap(session.sourceOwnerDirectory), source = try ContinuousCapture(owner: owner, start: 7)
        try source.reference(source: "primary", phase: "press", time: 10)
        try source.reference(source: "primary", phase: "release", time: 12)
        try source.stop(at: 15, pending: [], reason: "test"); XCTAssertTrue(try source.finishIfReady())
        let id = source.squeezes[0].id
        let receipt = ContinuousReceipt(recording_id: source.id, bundle_sha256: "test", size_bytes: 1, complete: true)
        try JSONEncoder().encode(receipt).write(to: source.directory.appendingPathComponent("uploaded.json"))
        session.refreshFullRecordings()
        api.videoDeleteError = .network
        let failed = await session.deleteCaptureHereAndBackend(id)
        XCTAssertNotNil(failed); XCTAssertEqual(session.currentCaptures.count, 1)
        api.videoDeleteError = nil
        let deleted = await session.deleteCaptureHereAndBackend(id)
        XCTAssertNil(deleted); XCTAssertTrue(session.currentCaptures.isEmpty)
        let stored = try XCTUnwrap(SqueezeReferenceFiles.load(owner).first)
        XCTAssertTrue(stored.backend_excluded); XCTAssertTrue(stored.local_hidden)
        XCTAssertEqual(api.deletedSqueezeIDs, [id, id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.directory.appendingPathComponent("references.jsonl").path))
    }

    func testFailedDependentMaterializationRetainsFullSource() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try seed(api, vault)
        let queue = CaptureQueue(directory: root), session = try account(api, vault, queue: queue)
        await session.bootstrap()
        let owner = try XCTUnwrap(session.sourceOwnerDirectory), source = try ContinuousCapture(owner: owner, start: 7)
        try source.reference(source: "primary", phase: "press", time: 10)
        try source.reference(source: "primary", phase: "release", time: 12)
        try source.stop(at: 15, pending: [], reason: "test"); XCTAssertTrue(try source.finishIfReady())
        session.refreshFullRecordings()
        let failure = await session.deleteFullRecording(source.id, fromBackend: false)
        XCTAssertNotNil(failure)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.directory.path))
        XCTAssertTrue(api.deletedFullIDs.isEmpty)
    }
}


extension OnboardingTests {
    func testRetentionRetriesRemovingAlreadyHiddenDerivedCache() async throws {
        let api = StubAPI(), vault = MemoryVault(), root = queueDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try seed(api, vault)
        let session = try account(api, vault, queue: CaptureQueue(directory: root))
        await session.bootstrap()
        let owner = try XCTUnwrap(session.sourceOwnerDirectory)
        let ref = SqueezeReference(id: UUID(), recording_id: UUID(), cleanup_session_id: nil,
            source: "primary", created_at: 1000, press: 10, release: 11, start: 7, end: 14, reason: nil)
        try SqueezeReferenceFiles.save(StoredSqueeze(reference: ref, local_hidden: true, materialized: true), owner: owner)
        let cache = SqueezeReferenceFiles.materialized(owner, ref.id)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data([1]).write(to: cache.appendingPathComponent("video.mp4"))
        session.refreshFullRecordings(); session.resume()
        let cleanup = try XCTUnwrap(session.checkRetention())
        await cleanup.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        XCTAssertTrue(try SqueezeReferenceFiles.load(owner)[0].local_hidden)
        XCTAssertEqual(api.uploadCalls, 0)
    }
}
