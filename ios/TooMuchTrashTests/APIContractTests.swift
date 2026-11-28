import XCTest
@testable import TooMuchTrash

@MainActor
private final class ScriptedTransport: HTTPTransport {
    struct Reply { let status: Int; let json: String; var type = "application/json"; var url: URL?; var retryAfter: String? }
    var replies: [Reply] = []
    var dataErrors: [Error] = []
    var connectionResets = 0
    func resetConnection() { connectionResets += 1 }
    var requests: [URLRequest] = []
    var stagedUpload: Data?
    var overlapUploads = false
    private var activeUploads = 0
    private var activeVideoUploads = 0
    private(set) var peakUploads = 0
    private(set) var sidecarOverlappedVideo = false
    private(set) var stagedSizes: [String: Int] = [:]
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        if !dataErrors.isEmpty { throw dataErrors.removeFirst() }
        let reply = replies.removeFirst()
        var headers = ["Content-Type": reply.type]
        if let retryAfter = reply.retryAfter { headers["Retry-After"] = retryAfter }
        let response = HTTPURLResponse(url: reply.url ?? request.url!, statusCode: reply.status,
                                       httpVersion: nil, headerFields: headers)!
        return (Data(reply.json.utf8), response)
    }
    func upload(for request: URLRequest, from file: URL) async throws -> (Data, HTTPURLResponse) {
        let body = try Data(contentsOf: file)
        stagedUpload = body
        guard overlapUploads, let path = request.url?.path else { return try await data(for: request) }
        stagedSizes[path] = body.count
        activeUploads += 1
        peakUploads = max(peakUploads, activeUploads)
        let isVideo = path.contains("/video/")
        if isVideo { activeVideoUploads += 1 }
        else if activeVideoUploads > 0 { sidecarOverlappedVideo = true }
        defer {
            activeUploads -= 1
            if isVideo { activeVideoUploads -= 1 }
        }
        if isVideo { try await Task.sleep(for: .milliseconds(path.hasSuffix("/video/1") ? 500 : 250)) }
        return try await data(for: request)
    }
}

@MainActor
final class APIContractTests: XCTestCase {
    func testFullRecordingDeleteUsesOwnedRouteAndRejectsWrongAcknowledgement() async throws {
        let id = UUID(), transport = ScriptedTransport()
        let live = try api(transport)
        transport.replies = [.init(status: 200, json: "{\"recording_id\":\"\(UUID())\",\"deleted\":true}")]
        do { try await live.deleteContinuous(recordingID: id, token: "test-access"); XCTFail("Mismatched ID accepted") }
        catch { XCTAssertEqual(error as? ClientError, .invalidResponse) }
        transport.replies = [.init(status: 200, json: "{\"recording_id\":\"\(id)\",\"deleted\":true}")]
        try await live.deleteContinuous(recordingID: id, token: "test-access")
        XCTAssertEqual(transport.requests.last?.httpMethod, "DELETE")
        XCTAssertEqual(transport.requests.last?.url?.path, "/api/v1/continuous/\(id.uuidString)")
        XCTAssertEqual(transport.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer test-access")
    }

    func testFullDeletionRetriesTransientConnectionWithFreshPoolButNotServerFailure() async throws {
        let id = UUID(), transport = ScriptedTransport()
        let client = try api(transport)
        transport.dataErrors = [URLError(.networkConnectionLost)]
        transport.replies = [.init(status: 200, json: "{\"recording_id\":\"\(id)\",\"deleted\":true}")]
        try await client.deleteContinuous(recordingID: id, token: "test-access")
        XCTAssertEqual(transport.connectionResets, 1)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(transport.requests[0], transport.requests[1])
        transport.replies = [.init(status: 503, json: "{}")]
        do { try await client.deleteContinuous(recordingID: id, token: "test-access"); XCTFail("Server error accepted") }
        catch { XCTAssertEqual(error as? ClientError, .server) }
        XCTAssertEqual(transport.requests.count, 3)
        XCTAssertEqual(transport.connectionResets, 1)
    }

    func testParentDeletePollsPreservationAndVerifiesFinalIdentity() async throws {
        let transport = ScriptedTransport(), id = UUID()
        let live = try api(transport)
        transport.replies = [
            .init(status: 202, json: "{\"recording_id\":\"\(id)\",\"preserving\":true,\"deleted\":false}"),
            .init(status: 200, json: "{\"recording_id\":\"\(id)\",\"deleted\":true}")]
        try await live.deleteContinuous(recordingID: id, token: "test-access")
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertTrue(transport.requests.allSatisfy { $0.httpMethod == "DELETE" })
    }

    func testSqueezeExclusionRequiresMatchingAcknowledgement() async throws {
        let transport = ScriptedTransport(), id = UUID()
        let client = try api(transport)
        transport.replies = [.init(status: 200, json: "{\"squeeze_id\":\"\(UUID())\",\"excluded\":true}")]
        do { try await client.deleteSqueeze(squeezeID: id, token: "test-access"); XCTFail("Wrong squeeze accepted") }
        catch { XCTAssertEqual(error as? ClientError, .invalidResponse) }
        transport.replies = [.init(status: 200, json: "{\"squeeze_id\":\"\(id)\",\"excluded\":true}")]
        try await client.deleteSqueeze(squeezeID: id, token: "test-access")
        XCTAssertEqual(transport.requests.last?.url?.path, "/api/v1/squeezes/\(id.uuidString)")
    }

    func testContinuousUploadResumesAndHandlesEmptySensorJournals() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let part = base.appendingPathComponent("part.mp4")
        try Data([1, 2, 3]).write(to: part)
        let journal = try ContinuousCapture(owner: base, start: 1)
        try journal.segment(.init(url: part, firstTimestamp: 1, lastTimestamp: 2, frameCount: 2, error: nil))
        try journal.stop(at: 2, pending: [], reason: "test")
        XCTAssertTrue(try journal.finishIfReady())
        let id = UUID(uuidString: String(journal.directory.lastPathComponent.dropFirst(11)))!
        let names = try ContinuousCapture.fileNames(journal.directory)
        let chunks = Dictionary(uniqueKeysWithValues: names.map { ($0, $0 == "part.mp4" ? [0] : []) })
        let response = try JSONSerialization.data(withJSONObject: ["complete": false, "chunk_size": 4194304, "chunks": chunks])
        let (digest, size) = try LiveCollectorAPI.continuousDigest(journal.directory)
        let receipt = try JSONEncoder().encode(ContinuousReceipt(recording_id: id, bundle_sha256: digest, size_bytes: size, complete: true))
        let transport = ScriptedTransport()
        transport.replies = [.init(status: 200, json: String(decoding: response, as: UTF8.self)),
            .init(status: 200, json: "{\"accepted\":true}"), .init(status: 200, json: "{\"accepted\":true}"),
            .init(status: 202, json: String(decoding: receipt, as: UTF8.self))]
        let final = try await api(transport).uploadContinuous(directory: journal.directory, recordingID: id, token: "test-access", progress: { _, _ in })
        XCTAssertTrue(final.complete)
        XCTAssertEqual(transport.requests.filter { $0.httpMethod == "PUT" }.count, 2) // diagnostics + manifest; empty streams need no chunk
        XCTAssertFalse(transport.requests.contains { $0.url!.path.hasSuffix("/part.mp4/0") })
        transport.replies = [.init(status: 200, json: "{\"complete\":true,\"chunk_size\":4194304,\"chunks\":{}}"),
                             .init(status: 202, json: String(decoding: receipt, as: UTF8.self))]
        let again = try await api(transport).uploadContinuous(directory: journal.directory, recordingID: id, token: "test-access", progress: { _, _ in })
        XCTAssertEqual(again.bundle_sha256, digest)
    }

    func testResumableEpisodeSkipsPreviouslyAcknowledgedChunks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["video.mp4", "imu.jsonl", "poses.jsonl", "manifest.json"] {
            try Data("test-\(name)".utf8).write(to: directory.appendingPathComponent(name))
        }
        let id = UUID(), transport = ScriptedTransport()
        let empty = "{\"complete\":false,\"chunk_size\":1048576,\"chunks\":{\"video\":[],\"imu\":[],\"poses\":[],\"manifest\":[]}}"
        let resumed = "{\"complete\":false,\"chunk_size\":1048576,\"chunks\":{\"video\":[0],\"imu\":[],\"poses\":[],\"manifest\":[]}}"
        transport.replies = [.init(status: 200, json: empty), .init(status: 200, json: "{\"accepted\":true}"),
            .init(status: 503, json: ""), .init(status: 200, json: resumed),
            .init(status: 200, json: "{\"accepted\":true}"), .init(status: 200, json: "{\"accepted\":true}"),
            .init(status: 200, json: "{\"accepted\":true}"),
            .init(status: 202, json: "{\"id\":\"\(UUID())\",\"status\":\"queued\",\"filename\":\"video.mp4\",\"size_bytes\":40,\"client_capture_id\":\"\(id)\"}")]
        let client = try api(transport)
        do { _ = try await client.uploadResumableEpisode(directory: directory, episodeID: id, token: "test-access", progress: { _, _ in }); XCTFail("Expected interruption") }
        catch { XCTAssertEqual(error as? ClientError, .server) }
        let receipt = try await client.uploadResumableEpisode(directory: directory, episodeID: id, token: "test-access", progress: { _, _ in })
        XCTAssertEqual(receipt.clientCaptureID, id)
        let paths = transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths.filter { $0.hasSuffix("/video/0") }.count, 1)
        XCTAssertEqual(paths.filter { $0.hasSuffix("/imu/0") }.count, 2)
        XCTAssertTrue(transport.requests.filter { $0.httpMethod == "PUT" }.allSatisfy { $0.value(forHTTPHeaderField: "Idempotency-Key") == id.uuidString })
        XCTAssertTrue(transport.requests.filter { $0.httpMethod == "PUT" }.allSatisfy { $0.value(forHTTPHeaderField: "X-TMT-Chunk-Size") == nil })
    }

    func testLargerChunksOverlapAndResumeFromTheStoredLayout() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chunkSize = 4 * 1024 * 1024
        try Data(repeating: 1, count: 4 * chunkSize + 5).write(to: directory.appendingPathComponent("video.mp4"))
        for name in ["imu.jsonl", "poses.jsonl", "manifest.json"] {
            try Data([1]).write(to: directory.appendingPathComponent(name))
        }
        let id = UUID(), transport = ScriptedTransport()
        transport.overlapUploads = true
        transport.replies = [.init(status: 200, json: """
            {"complete":false,"chunk_size":4194304,"chunks":{"video":[0],"imu":[],"poses":[],"manifest":[]}}
            """)]
        transport.replies += Array(repeating: .init(status: 200, json: "{\"accepted\":true}"), count: 7)
        transport.replies.append(.init(status: 202, json: """
            {"id":"\(UUID())","status":"queued","filename":"video.mp4","size_bytes":\(4 * chunkSize + 8),"client_capture_id":"\(id)"}
            """))
        var reportedBytes: [Int64] = []
        let receipt = try await api(transport).uploadResumableEpisode(directory: directory, episodeID: id,
                                                                     token: "test-access") { sent, _ in
            reportedBytes.append(sent)
        }
        let path = "/api/v1/episodes/\(id)/transfer"
        XCTAssertEqual(receipt.clientCaptureID, id)
        XCTAssertEqual(transport.peakUploads, 4)
        XCTAssertTrue(transport.sidecarOverlappedVideo)
        XCTAssertEqual(reportedBytes, reportedBytes.sorted())
        XCTAssertEqual(reportedBytes.first, Int64(chunkSize))
        XCTAssertEqual(reportedBytes.last, Int64(4 * chunkSize + 8))
        XCTAssertNil(transport.stagedSizes[path + "/video/0"])
        XCTAssertEqual(transport.stagedSizes[path + "/video/1"], chunkSize)
        XCTAssertEqual(transport.stagedSizes[path + "/video/4"], 5)
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "X-TMT-Chunk-Size"), String(chunkSize))
        XCTAssertTrue(transport.requests.filter { $0.httpMethod == "PUT" }.allSatisfy {
            $0.value(forHTTPHeaderField: "X-TMT-Chunk-Size") == String(chunkSize)
        })
        XCTAssertEqual(transport.requests.last?.url?.path, path + "/finish")
    }
    func testEpisodeUploadStagesAllFourFilesWithStableIdentity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["video.mp4", "imu.jsonl", "poses.jsonl", "manifest.json"] {
            try Data("test-\(name)".utf8).write(to: directory.appendingPathComponent(name))
        }
        XCTAssertEqual(try CaptureQueue.episodeDigest(folder: directory), "24c074780c375e5b7434dbaeb62b6d709200f20252e6a0d54a924aaa33f5356a")
        let id = UUID(), transport = ScriptedTransport()
        transport.replies = [.init(status: 202, json: "{\"id\":\"\(UUID())\",\"status\":\"queued\",\"filename\":\"video.mp4\",\"size_bytes\":40,\"client_capture_id\":\"\(id)\"}")]
        let client = try api(transport)
        let receipt = try await client.uploadEpisode(directory: directory, episodeID: id, token: "test-access", progress: { _, _ in })
        XCTAssertEqual(receipt.clientCaptureID, id)
        XCTAssertEqual(transport.requests.first?.url?.path, "/api/v1/episodes")
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "Idempotency-Key"), id.uuidString)
        let body = String(decoding: try XCTUnwrap(transport.stagedUpload), as: UTF8.self)
        for name in ["video", "imu", "poses", "manifest"] { XCTAssertTrue(body.contains("name=\"\(name)\"")) }
    }
    func testDevelopmentSessionIsOptionalForOlderServers() throws {
        let template = """
        {"installation_id":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE","installation_name":"Test","quota_bytes":100,"quota_uploads":1,"used_bytes":0,"used_uploads":0%@}
        """
        let legacy = try JSONDecoder().decode(Installation.self, from: Data(String(format: template, "").utf8))
        let development = try JSONDecoder().decode(Installation.self, from: Data(String(format: template, ",\"development_session\":true").utf8))
        XCTAssertNil(legacy.developmentSession)
        XCTAssertNil(legacy.developmentVideoDeleteVersion)
        XCTAssertEqual(development.developmentSession, true)
    }

    func testBackendVideoDeletionRequiresMatchingAcknowledgment() async throws {
        let id = UUID(), transport = ScriptedTransport()
        transport.replies = [
            .init(status: 200, json: "{\"client_capture_id\":\"\(UUID())\",\"deleted\":true}"),
            .init(status: 200, json: "{\"client_capture_id\":\"\(id)\",\"deleted\":true}")
        ]
        let client = try api(transport)
        do {
            try await client.deleteVideo(captureID: id, token: "test-access")
            XCTFail("Mismatched acknowledgement must retain the local video")
        } catch { XCTAssertEqual(error as? ClientError, .invalidResponse) }
        try await client.deleteVideo(captureID: id, token: "test-access")
        let request = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(request.url?.path, "/api/v1/media/by-client/\(id.uuidString)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-access")
    }
    func testDevelopmentEnrollmentUsesOnlyThePrivateDevelopmentOrigin() async throws {
        let transport = ScriptedTransport()
        transport.replies = [.init(status: 201, json: """
            {"installation_id":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE","access_token":"test-access","refresh_token":"test-refresh","token_type":"Bearer","expires_in":900,"refresh_expires_in":2592000}
            """)]
        let client = LiveCollectorAPI(configuration: .developmentNetwork, transport: transport)
        _ = try await client.developmentEnroll(key: "test-development-key")
        XCTAssertEqual(transport.requests.first?.url?.absoluteString, APIConfiguration.developmentAdminURL + "/api/v1/admin/development-enroll")
        XCTAssertEqual(transport.requests.first?.httpMethod, "POST")
        let production = LiveCollectorAPI(configuration: .productionNetwork, transport: transport)
        do { _ = try await production.developmentEnroll(key: "test-development-key"); XCTFail("Production must reject development enrollment") }
        catch { XCTAssertEqual(transport.requests.count, 1) }
    }
    func testFreshDefaultsAreProductionAndSavedOriginsStillWin() throws {
        let suite = "test.initial.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(APIConfiguration.initial(defaults: defaults), .productionNetwork)
        APIConfiguration.developmentNetwork.save(defaults: defaults)
        XCTAssertEqual(APIConfiguration.initial(defaults: defaults), .developmentNetwork)
    }

    func testPrivateServerCatalogRejectsUntrustedAndMalformedDestinations() async throws {
        let origin = APIConfiguration.productionCollectorURL
        func catalog(host: String, admin: String? = nil, version: Int = 1) -> String {
            """
            {"service":"too-much-trash-admin","version":\(version),"servers":[{"id":"production","name":"Production","collector_origin":"\(host)","admin_origin":"\(admin ?? (host + ":8443"))"}]}
            """
        }
        let transport = ScriptedTransport()
        transport.replies = [
            .init(status: 200, json: catalog(host: origin)),
            .init(status: 200, json: catalog(host: "https://too-much-trash.other-tailnet.ts.net")),
            .init(status: 200, json: catalog(host: "https://unrelated.mongoose-bonito.ts.net")),
            .init(status: 200, json: catalog(host: origin, admin: origin + ":443")),
            .init(status: 200, json: catalog(host: origin, admin: APIConfiguration.developmentAdminURL)),
            .init(status: 200, json: catalog(host: origin, version: 2)),
            .init(status: 200, json: catalog(host: origin), type: "text/html"),
            .init(status: 302, json: catalog(host: origin)),
            .init(status: 200, json: catalog(host: origin), url: URL(string: "https://elsewhere.test"))
        ]
        let client = LiveCollectorAPI(configuration: .productionNetwork, transport: transport)
        let servers = try await client.availableServers()
        XCTAssertEqual(servers.first?.configuration, .productionNetwork)
        for _ in 0..<8 {
            do { _ = try await client.availableServers(); XCTFail("Untrusted catalog was accepted") }
            catch { }
        }
        XCTAssertTrue(transport.requests.allSatisfy { request in
            request.url?.absoluteString == APIConfiguration.productionAdminURL + "/api/v1/admin/servers" &&
            request.value(forHTTPHeaderField: "Authorization") == nil
        })
    }

    func testHTTPSOriginPolicy() throws {
        let rejected = ["http://localhost", "https://user:password@example.test", "https://example.test/api",
                        "https://example.test?token=secret", "https://example.test#token", "file:///tmp/a"]
        for address in rejected { XCTAssertThrowsError(try APIConfiguration(publicURL: address)) }
        XCTAssertThrowsError(try APIConfiguration(publicURL: "https://node.example.test/",
                                                  privateAdminURL: "https://node.example.test:443"))
        let configuration = try APIConfiguration(publicURL: "https://NODE.example.test:10000/",
                                                  privateAdminURL: "https://node.example.test:8443")
        XCTAssertEqual(configuration.endpoint("api/v1/auth/me").absoluteString,
                       "https://node.example.test:10000/api/v1/auth/me")
    }

    func testProductionWebsiteOriginAlsoServesCollectorOnStandardHTTPS() throws {
        let origin = "https://too-much-trash.mongoose-bonito.ts.net"
        let configuration = try APIConfiguration(publicURL: origin + ":443/",
            privateAdminURL: origin + ":8443")
        XCTAssertEqual(configuration.publicOrigin.absoluteString, origin)
        XCTAssertEqual(configuration.endpoint("api/v1/auth/enroll").absoluteString,
            origin + "/api/v1/auth/enroll")
        XCTAssertEqual(configuration.privateAdminOrigin?.absoluteString, origin + ":8443")
        XCTAssertFalse(configuration.simulatorLocal)
        XCTAssertThrowsError(try APIConfiguration(publicURL: origin,
            privateAdminURL: origin + ":443/"))
    }

    private func api(_ transport: ScriptedTransport, privateURL: String = "https://private.example.test:8443") throws -> LiveCollectorAPI {
        LiveCollectorAPI(configuration: try APIConfiguration(publicURL: "https://public.example.test",
                                                             privateAdminURL: privateURL), transport: transport)
    }

    func testSimulatorLocalModeIsExplicitAndLocalhostOnly() throws {
        XCTAssertThrowsError(try APIConfiguration(publicURL: "http://localhost:8082"))
        #if DEBUG && targetEnvironment(simulator)
        XCTAssertTrue(APIConfiguration.supportsSimulatorLocal)
        let local = try APIConfiguration(publicURL: "http://LOCALHOST:8082/",
                                         privateAdminURL: "http://localhost:8081", simulatorLocal: true)
        XCTAssertEqual(local.publicOrigin.absoluteString, "http://localhost:8082")
        XCTAssertTrue(local.simulatorLocal)
        let mixed = try APIConfiguration(publicURL: "http://localhost:8082",
            privateAdminURL: APIConfiguration.developmentAdminURL, simulatorLocal: true)
        XCTAssertEqual(mixed.privateAdminOrigin?.scheme, "https")
        XCTAssertEqual(APIConfiguration.localCollector?.publicOrigin.absoluteString, "http://localhost:8082")
        XCTAssertEqual(APIConfiguration.developmentNetwork.publicOrigin.scheme, "https")
        for origin in ["http://192.168.1.2:8082", "http://example.test", "http://localhost.example.test",
                       "http://user:secret@localhost:8082", "http://localhost:8082/api",
                       "http://localhost:8082?secret=x", "https://localhost:8082"] {
            XCTAssertThrowsError(try APIConfiguration(publicURL: origin, simulatorLocal: true))
        }
        XCTAssertThrowsError(try APIConfiguration(publicURL: "http://localhost:8082",
                                                  privateAdminURL: "http://example.test", simulatorLocal: true))
        #else
        XCTAssertFalse(APIConfiguration.supportsSimulatorLocal)
        XCTAssertThrowsError(try APIConfiguration(publicURL: "http://localhost:8082", simulatorLocal: true))
        #endif
    }

    func testSimulatorATSExceptionIsNarrowlyScoped() throws {
        let ats = Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any]
        #if DEBUG && targetEnvironment(simulator)
        XCTAssertEqual(ats?["NSAllowsLocalNetworking"] as? Bool, true)
        let domains = try XCTUnwrap(ats?["NSExceptionDomains"] as? [String: Any])
        XCTAssertEqual(Set(domains.keys), ["localhost"])
        XCTAssertNil(ats?["NSAllowsArbitraryLoads"])
        #else
        XCTAssertNil(ats)
        #endif
    }

    func testAdminRequiresExactIdentityAndJSONAndDoesNotUsePublicHealth() async throws {
        let transport = ScriptedTransport()
        transport.replies = [
            .init(status: 200, json: "{\"service\":\"too-much-trash-admin\",\"version\":1}"),
            .init(status: 200, json: "{\"service\":\"other-service\",\"version\":1}"),
            .init(status: 200, json: "{\"service\":\"too-much-trash-admin\",\"version\":2}"),
            .init(status: 200, json: "{\"service\":\"too-much-trash-admin\",\"version\":1}", type: "text/html"),
            .init(status: 302, json: ""),
            .init(status: 200, json: "{\"service\":\"too-much-trash-admin\",\"version\":1}", url: URL(string: "https://portal.example.test"))
        ]
        let client = try api(transport)
        let matched = await client.adminReachable()
        XCTAssertTrue(matched)
        for _ in 0..<5 {
            let visible = await client.adminReachable()
            XCTAssertFalse(visible)
        }
        for request in transport.requests {
            XCTAssertEqual(request.url?.absoluteString, "https://private.example.test:8443/api/v1/admin/reachability")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        }
    }

    func testNoPrivateOriginMeansNoAdminRequest() async throws {
        let transport = ScriptedTransport(), client = try api(transport, privateURL: "")
        let visible = await client.adminReachable()
        XCTAssertFalse(visible)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testStructuredErrorsAndValidationArrayAreHandled() async throws {
        let transport = ScriptedTransport()
        transport.replies = [
            .init(status: 401, json: "{\"detail\":{\"code\":\"access_revoked\",\"message\":\"Revoked\"}}"),
            .init(status: 422, json: "{\"detail\":[{\"loc\":[\"body\"],\"msg\":\"Invalid\"}]}"),
            .init(status: 503, json: "")
        ]
        let client = try api(transport)
        do { _ = try await client.me(token: "test-access"); XCTFail("Expected revoked") }
        catch { XCTAssertEqual(error as? ClientError, .unauthorized("access_revoked")) }
        do { _ = try await client.enroll(invite: "test-invite", name: nil); XCTFail("Expected validation") }
        catch { XCTAssertEqual(error as? ClientError, .validation) }
        do { _ = try await client.me(token: "test-access"); XCTFail("Expected server failure") }
        catch { XCTAssertEqual(error as? ClientError, .server) }
    }

    func testEnrollmentContractAndSecretPlacement() async throws {
        let transport = ScriptedTransport()
        transport.replies = [.init(status: 201, json: "{\"installation_id\":\"00000000-0000-0000-0000-000000000001\",\"access_token\":\"test-access\",\"refresh_token\":\"test-refresh\",\"token_type\":\"Bearer\",\"expires_in\":900,\"refresh_expires_in\":2592000}")]
        let response = try await api(transport).enroll(invite: "test-invite", name: "Test iPhone")
        XCTAssertEqual(response.expiresIn, 900)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/v1/auth/enroll")
        XCTAssertFalse(request.url!.absoluteString.contains("test-invite"))
        let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(body["invite_code"], "test-invite")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testRetryAfterIsDecodedWithoutRetryingRequest() async throws {
        let transport = ScriptedTransport()
        transport.replies = [.init(status: 429, json: "{\"detail\":{\"code\":\"rate_limited\"}}", retryAfter: "60")]
        do { _ = try await api(transport).enroll(invite: "test-invite", name: nil); XCTFail("Expected throttling") }
        catch { XCTAssertEqual(error as? ClientError, .rateLimited(60)) }
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testUnexpectedResponseOriginCannotAuthorize() async throws {
        let transport = ScriptedTransport()
        transport.replies = [.init(status: 200, json: "{}", url: URL(string: "https://other.example.test/api/v1/auth/me"))]
        do { _ = try await api(transport).me(token: "test-access"); XCTFail("Expected origin rejection") }
        catch { XCTAssertEqual(error as? ClientError, .invalidResponse) }
    }

    func testMultipartUploadUsesBearerAndMOVContentType() async throws {
        let transport = ScriptedTransport()
        transport.replies = [.init(status: 202, json: "{\"id\":\"00000000-0000-0000-0000-000000000002\",\"status\":\"queued\",\"filename\":\"pickup.mov\",\"size_bytes\":10}")]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        try Data("test-video".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let receipt = try await api(transport).upload(file: file, token: "test-access")
        XCTAssertEqual(receipt.status, "queued")
        XCTAssertEqual(transport.requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer test-access")
        let body = String(decoding: try XCTUnwrap(transport.stagedUpload), as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"file\""))
        XCTAssertTrue(body.contains("Content-Type: video/quicktime"))
        XCTAssertTrue(body.contains("test-video"))
        XCTAssertFalse(body.contains("test-access"))
    }

    func testKeyedUploadsReuseStableBodyAndHeaderAndDecodeEcho() async throws {
        let transport = ScriptedTransport(), id = UUID()
        let json = "{\"id\":\"00000000-0000-0000-0000-000000000002\",\"status\":\"queued\",\"filename\":\"pickup.mov\",\"size_bytes\":5,\"client_capture_id\":\"\(id.uuidString)\"}"
        transport.replies = [.init(status: 202, json: json), .init(status: 202, json: json)]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        try Data("video".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let client = try api(transport)
        let first = try await client.upload(file: file, captureID: id, token: "test-access", progress: { _, _ in })
        let body = transport.stagedUpload
        let repeated = try await client.upload(file: file, captureID: id, token: "test-access", progress: { _, _ in })
        XCTAssertEqual(first.clientCaptureID, id)
        XCTAssertEqual(first.id, repeated.id)
        XCTAssertEqual(body, transport.stagedUpload)
        XCTAssertTrue(transport.requests.allSatisfy { $0.value(forHTTPHeaderField: "Idempotency-Key") == id.uuidString })
    }

    func testEndSessionUsesRefreshProofNotAdminOrBearerAndChecksJSON() async throws {
        let transport = ScriptedTransport(), id = UUID()
        transport.replies = [.init(status: 200, json: "{\"installation_id\":\"\(id)\",\"revoked\":true}")]
        let result = try await api(transport).endSession(refreshToken: "test-refresh")
        XCTAssertEqual(result.installationID, id)
        XCTAssertTrue(result.revoked)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.path, "/api/v1/auth/end-session")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-TMT-Admin"))
        let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(body, ["refresh_token": "test-refresh"])
        XCTAssertFalse(request.url!.absoluteString.contains("test-refresh"))
    }

    func testLookupAndConflictContracts() async throws {
        let transport = ScriptedTransport(), id = UUID()
        transport.replies = [.init(status: 200, json: "{\"id\":\"\(UUID())\",\"status\":\"failed\",\"filename\":\"pickup.mov\",\"size_bytes\":5,\"client_capture_id\":\"\(id)\"}"),
                             .init(status: 409, json: "{\"detail\":{\"code\":\"idempotency_conflict\"}}")]
        let client = try api(transport)
        let receipt = try await client.uploaded(captureID: id, token: "test-access")
        XCTAssertEqual(receipt.clientCaptureID, id)
        XCTAssertEqual(transport.requests[0].url?.path, "/api/v1/media/by-client/\(id.uuidString)")
        do { _ = try await client.uploaded(captureID: id, token: "test-access"); XCTFail("Expected conflict") }
        catch { XCTAssertEqual(error as? ClientError, .idempotencyConflict) }
    }

    func testOlderBackendCapabilityIsNotAssumed() throws {
        let json = "{\"installation_id\":\"\(UUID())\",\"quota_bytes\":1,\"quota_uploads\":1,\"used_bytes\":0,\"used_uploads\":0}"
        XCTAssertNil(try JSONDecoder().decode(Installation.self, from: Data(json.utf8)).mediaContractVersion)
    }
}
