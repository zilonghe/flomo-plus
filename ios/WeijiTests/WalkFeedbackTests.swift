import Foundation
import os
import XCTest
@testable import Weiji

@MainActor
final class WalkFeedbackTests: XCTestCase {
    private let path = "/api/walk/feedback"

    func testUpgradePriority() {
        XCTAssertEqual(WalkFeedbackUpgrade.suggest(for: relatedItem("a", body: "#正文", book: "  书名  ", tags: ["共享", "其他"])),
                       .init(kind: .tag, target: "共享"))
        XCTAssertEqual(WalkFeedbackUpgrade.suggest(for: relatedItem("a", body: "#正文", book: "  书名  ")),
                       .init(kind: .book, target: "书名"))
        XCTAssertEqual(WalkFeedbackUpgrade.suggest(for: relatedItem("a", body: "#正文 #其他", book: " ")),
                       .init(kind: .tag, target: "正文"))
        XCTAssertNil(WalkFeedbackUpgrade.suggest(for: relatedItem("a", body: "原文")))
    }

    func testSessionWarmupAndRandomHardRulesWithoutExtraStartupRequest() async throws {
        let session = #"{"user":{"id":"A","name":"A"},"codexAvailable":false,"walkFeedback":[\#(ruleJSON("r1", "note", "a")),\#(ruleJSON("r2", "tag", "工作")),\#(ruleJSON("r3", "book", "旧书"))]}"#
        let notes = #"{"notes":[{"id":"a","body":"原文","createdAt":"2026-11-29","revision":1,"turns":[]},{"id":"b","body":"条目 #工作/日报","createdAt":"2026-11-29","revision":1,"turns":[]},{"id":"c","body":"摘录","reading":{"bookTitle":" 旧书 "},"createdAt":"2026-11-29","revision":1,"turns":[]},{"id":"d","body":"健康笔记","createdAt":"2026-11-29","revision":1,"turns":[]}],"deleted":[]}"#
        let (config, transport) = try StubProtocol.make { request in
            switch request.url?.path {
            case "/api/session": return .init(status: 200, body: session)
            case "/api/notes": return .init(status: 200, body: notes)
            case "/api/notes/d/related": return .init(status: 200, body: ranking("d", ["a", "b", "c"]))
            default:
                XCTFail("Unexpected startup request: \(String(describing: request.url))")
                return .init(status: 404, body: "{}")
            }
        }
        defer { transport.invalidateAndCancel(); StubProtocol.remove(config) }
        let app = AppStore(initial: config, temporary: true, reset: true, makeTransport: StubProtocol.transport)
        app.start()
        try await wait { !app.syncing && app.notesById.count == 4 }
        XCTAssertTrue(app.walk.feedbackLoaded)
        for id in ["a", "b", "c"] { XCTAssertTrue(app.walk.isSuppressed(try XCTUnwrap(app.notesById[id]))) }
        XCTAssertFalse(app.walk.isSuppressed(try XCTUnwrap(app.notesById["d"])))
        XCTAssertEqual(app.walk.randomNote(in: app.index)?.id, "d")
        XCTAssertNil(app.walk.randomNote(in: app.index, excluding: "d"))
        app.openRandomRead()
        XCTAssertEqual(app.detail?.id, "d")
        try await wait { !app.walk.loading }
        XCTAssertEqual(app.walk.result?.related.map(\.id), [])
    }

    func testConfirmedAccountWarmsPreferencesAfterDiscardingOtherAccountsOfflineSnapshot() async throws {
        let releaseSession = DispatchSemaphore(value: 0)
        let sessionStarted = OSAllocatedUnfairLock(initialState: false)
        let (config, transport) = try StubProtocol.make { request in
            switch request.url?.path {
            case "/api/session":
                sessionStarted.withLock { $0 = true }
                XCTAssertEqual(releaseSession.wait(timeout: .now() + 8), .success)
                return .init(status: 200, body: #"{"user":{"id":"B","name":"B"},"codexAvailable":false,"walkFeedback":[\#(ruleJSON("b-rule", "note", "blocked"))]}"#)
            case "/api/notes":
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Journal-Account"), "B")
                XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
                return .init(status: 200, body: #"{"notes":[{"id":"blocked","body":"屏蔽","createdAt":"2026-11-29","revision":1,"turns":[]},{"id":"allowed","body":"保留","createdAt":"2026-11-29","revision":1,"turns":[]}],"deleted":[]}"#)
            case "/api/notes/allowed/related":
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Journal-Account"), "B")
                return .init(status: 200, body: ranking("allowed", ["blocked"]))
            default:
                XCTFail("Unexpected endpoint: \(String(describing: request.url))")
                return .init(status: 404, body: "{}")
            }
        }
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            releaseSession.signal()
            transport.invalidateAndCancel()
            StubProtocol.remove(config)
            try? FileManager.default.removeItem(at: dir)
        }
        let cache = NoteCacheStore(directory: dir)
        let cached = Note(id: "offline-a", body: "A 的离线笔记", createdAt: "2026-11-29", revision: 1)
        try await cache.save([cached], etag: "a-etag", for: .init(origin: config.origin, userId: "A"))
        try await cache.bind(config, userId: "A")
        let app = AppStore(initial: config, temporary: true, cache: cache, makeTransport: StubProtocol.transport)
        app.start()
        try await wait { sessionStarted.withLock { $0 } && app.notesById[cached.id] != nil }
        XCTAssertTrue(app.isOffline)
        XCTAssertNil(app.api)
        releaseSession.signal()

        try await wait { !app.syncing && app.notesById.count == 2 }
        XCTAssertEqual(app.identity?.user.id, "B")
        XCTAssertFalse(app.isOffline)
        XCTAssertNil(app.notesById[cached.id])
        XCTAssertTrue(app.walk.feedbackLoaded)
        XCTAssertEqual(app.walk.feedback.map(\.id), ["b-rule"])
        XCTAssertNil(app.walk.randomNote(in: app.index, excluding: "allowed"))
        app.openRandomRead()
        XCTAssertEqual(app.detail?.id, "allowed")
        try await wait { !app.walk.loading }
        XCTAssertEqual(app.walk.result?.focus.id, "allowed")
        XCTAssertEqual(app.walk.result?.related.map(\.id), [])
    }

    func testColdAndOldServerNeverWrite() async throws {
        let session = try decode(SessionInfo.self, #"{"user":{"id":"A","name":"A"},"codexAvailable":false}"#)
        XCTAssertNil(session.walkFeedback)
        let (config, transport) = try StubProtocol.make { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/walk/feedback")
            return .init(status: 404, body: "{}")
        }
        defer { transport.invalidateAndCancel(); StubProtocol.remove(config) }
        let api = WeijiAPIClient(configuration: config, transport: transport)
        let walk = WalkStore()
        XCTAssertFalse(walk.canWriteFeedback(api: nil))
        walk.bindFeedback(api: api, sessionItems: session.walkFeedback, startMutationEpoch: walk.feedbackMutationEpoch)
        XCTAssertEqual(walk.feedbackStatus, .unloaded)
        await walk.dismissRelated(relatedItem("a"), focusNoteId: "f", api: api)
        await walk.loadFeedback(api: api)
        XCTAssertEqual(walk.feedbackStatus, .unavailable)
        XCTAssertFalse(walk.canWriteFeedback(api: api))
        await walk.clearFeedback(api: api)
        await walk.dismissRelated(relatedItem("a"), focusNoteId: "f", api: api)
        XCTAssertTrue(walk.feedback.isEmpty)
    }

    func testDismissRejectsOldRankingAndSlowPreferences() async throws {
        let wire = try FeedbackWire()
        defer { wire.close() }
        let walk = WalkStore(), api = wire.api
        walk.bindFeedback(api: api, sessionItems: [], startMutationEpoch: 0)
        let initial = walk.pivot(to: "old", api: api)
        try await wait { wire.count("GET /api/notes/old/related") == 1 }
        wire.reply("GET /api/notes/old/related", ranking("old", ["a"]))
        await initial?.value
        let current = walk.pivot(to: "f", api: api)
        try await wait { wire.count("GET /api/notes/f/related") == 1 }
        wire.reply("GET /api/notes/f/related", ranking("f", ["a", "b"]))
        await current?.value
        XCTAssertEqual(walk.previousFocus?.id, "old")
        let outdated = walk.pivot(to: "f", api: api, force: true)
        try await wait { wire.count("GET /api/notes/f/related") == 1 }
        let read = Task { await walk.loadFeedback(api: api) }
        try await wait { wire.count("GET \(path)") == 1 }
        let write = Task { await walk.dismissRelated(relatedItem("a"), focusNoteId: "f", api: api) }
        try await wait { wire.count("POST \(path)") == 1 }
        XCTAssertEqual(walk.result?.related.map(\.id), ["b"])
        XCTAssertTrue(walk.feedback.isEmpty)
        XCTAssertEqual(wire.body("POST \(path)")?["focusNoteId"] as? String, "f")
        wire.reply("POST \(path)", receipt(ruleJSON("r1", "note", "a")))
        await write.value
        try await wait { wire.count("GET /api/notes/f/related") == 2 }
        XCTAssertNil(walk.previousFocus)
        wire.reply("GET /api/notes/f/related", ranking("f", ["b", "c"]), index: 1)
        try await wait { !walk.loading }
        wire.reply("GET /api/notes/f/related", ranking("f", ["a", "old"]))
        await outdated?.value
        wire.reply("GET \(path)", #"{"items":[]}"#)
        await read.value
        XCTAssertEqual(walk.result?.related.map(\.id), ["b", "c"])
        XCTAssertEqual(walk.feedback.map(\.id), ["r1"])
        XCTAssertNil(walk.randomNote(in: NoteIndex([Note(id: "a", body: "a", createdAt: "2026-11-29", revision: 1)])))
    }

    func testLatestFeedbackReadWinsAgainstOlderSuccessAndFailure() async throws {
        let wire = try FeedbackWire()
        defer { wire.close() }
        let note = Note(id: "a", body: "a", createdAt: "2026-11-29", revision: 1)
        let index = NoteIndex([note])
        let path = "GET \(self.path)"
        for status in [200, 404, 500] {
            let walk = WalkStore()
            walk.bindFeedback(api: wire.api, sessionItems: [], startMutationEpoch: 0)
            let old = Task { await walk.loadFeedback(api: wire.api) }
            try await wait { wire.count(path) == 1 }
            let latest = Task { await walk.loadFeedback(api: wire.api) }
            try await wait { wire.count(path) == 2 }
            wire.reply(path, #"{"items":[\#(ruleJSON("r1", "note", "a"))]}"#, index: 1)
            await latest.value
            wire.reply(path, status == 200 ? #"{"items":[]}"# : #"{"error":"old request failed"}"#, status: status)
            await old.value
            XCTAssertEqual(walk.feedback.map(\.id), ["r1"], "Older HTTP \(status)")
            XCTAssertTrue(walk.feedbackLoaded)
            XCTAssertNil(walk.feedbackError)
            XCTAssertNil(walk.randomNote(in: index))
        }
    }

    func testUpgradeUndoAndExistingOwnership() async throws {
        for (created, upgradeCreated) in [(true, true), (true, false), (false, false)] {
            let path = self.path
            let deletes = OSAllocatedUnfairLock(initialState: [String]())
            let (config, transport) = try StubProtocol.make { request in
                guard let route = request.url?.path else { return .init(status: 400, body: "{}") }
                if request.httpMethod == "DELETE" {
                    deletes.withLock { $0.append(route) }
                    XCTAssertEqual(route, "\(path)/r2")
                    return .init(status: 200, body: #"{"deleted":"r2"}"#)
                }
                let body = jsonBody(request)
                if body?["kind"] as? String == "note" {
                    XCTAssertNil(body?["replaceId"])
                    return .init(status: 200, body: receipt(ruleJSON("r1", "note", "a"), created: created))
                }
                XCTAssertEqual(body?["replaceId"] as? String, "r1")
                XCTAssertEqual(body?["target"] as? String, "tag")
                return .init(status: 200, body: receipt(ruleJSON("r2", "tag", "tag"), created: upgradeCreated, replacing: "r1"))
            }
            defer { transport.invalidateAndCancel(); StubProtocol.remove(config) }
            let api = WeijiAPIClient(configuration: config, transport: transport)
            let walk = WalkStore()
            walk.bindFeedback(api: api, sessionItems: [], startMutationEpoch: 0)
            await walk.dismissRelated(relatedItem("a", tags: ["tag"]), focusNoteId: "f", api: api)
            XCTAssertEqual(walk.feedback.map(\.id), ["r1"])
            XCTAssertEqual(walk.feedbackNotice?.undoId, created ? "r1" : nil)
            XCTAssertEqual(walk.feedbackNotice?.upgrade?.target, created ? "tag" : nil)
            await walk.upgradeFeedback(api: api)
            XCTAssertEqual(walk.feedback.map(\.id), [created ? "r2" : "r1"])
            XCTAssertEqual(walk.feedbackNotice?.undoId, upgradeCreated ? "r2" : nil)
            await walk.undoFeedback(api: api)
            XCTAssertEqual(deletes.withLock { $0 }, upgradeCreated ? ["\(path)/r2"] : [])
            XCTAssertEqual(walk.feedback.map(\.id), upgradeCreated ? [] : [created ? "r2" : "r1"])
        }
    }

    func testResetAndAccountSwitchDiscardOldReadAndWrite() async throws {
        let old = try FeedbackWire(), fresh = try FeedbackWire()
        defer { old.close(); fresh.close() }
        let walk = WalkStore()
        walk.bindFeedback(api: old.api, sessionItems: [], startMutationEpoch: 0)
        let read = Task { await walk.loadFeedback(api: old.api) }
        let write = Task { await walk.dismissRelated(relatedItem("a", tags: ["x"]), focusNoteId: "f", api: old.api) }
        try await wait { old.count("GET \(path)") == 1 && old.count("POST \(path)") == 1 }
        walk.reset()
        XCTAssertEqual(walk.feedbackStatus, .unloaded)
        XCTAssertFalse(walk.feedbackWriting)
        XCTAssertNil(walk.feedbackNotice)
        let b = try decode(WalkFeedbackItem.self, ruleJSON("b", "note", "b"))
        walk.bindFeedback(api: fresh.api, sessionItems: [b], startMutationEpoch: walk.feedbackMutationEpoch)
        old.reply("POST \(path)", receipt(ruleJSON("r1", "note", "a")))
        old.reply("GET \(path)", #"{"items":[]}"#)
        await read.value
        await write.value
        XCTAssertEqual(walk.feedback, [b])
        XCTAssertNil(walk.feedbackNotice)
        XCTAssertFalse(walk.canWriteFeedback(api: old.api))
        XCTAssertTrue(walk.canWriteFeedback(api: fresh.api))
    }

    func testRemoveAndClearAdvanceMutationEpoch() async throws {
        let (config, transport) = try StubProtocol.make { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            switch request.url?.path {
            case "/api/walk/feedback/r1": return .init(status: 200, body: #"{"deleted":"r1"}"#)
            case "/api/walk/feedback": return .init(status: 200, body: #"{"cleared":1}"#)
            default: XCTFail("Unexpected DELETE"); return .init(status: 404, body: "{}")
            }
        }
        defer { transport.invalidateAndCancel(); StubProtocol.remove(config) }
        let api = WeijiAPIClient(configuration: config, transport: transport), walk = WalkStore()
        let a = try decode(WalkFeedbackItem.self, ruleJSON("r1", "note", "a"))
        let b = try decode(WalkFeedbackItem.self, ruleJSON("r2", "tag", "b"))
        walk.bindFeedback(api: api, sessionItems: [a, b], startMutationEpoch: 0)
        await walk.removeFeedback(a.id, api: api)
        XCTAssertEqual(walk.feedback, [b])
        XCTAssertEqual(walk.feedbackMutationEpoch, 1)
        await walk.clearFeedback(api: api)
        XCTAssertTrue(walk.feedback.isEmpty)
        XCTAssertEqual(walk.feedbackMutationEpoch, 2)
    }

    private func wait(_ ready: () -> Bool) async throws {
        for _ in 0..<200 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "WalkFeedbackTests timed out", code: 1)
    }
}

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

private func relatedItem(_ id: String, body: String = "内容", book: String? = nil, tags: [String] = []) -> RelatedNotes.Item {
    .init(id: id, score: 0.5, relevancePercent: 50, sharedTags: tags,
          note: .init(id: id, body: body, createdAt: "2026-11-29", reading: book.map { Reading(bookTitle: $0) }))
}

private func ruleJSON(_ id: String, _ kind: String, _ target: String) -> String {
    #"{"id":"\#(id)","kind":"\#(kind)","target":"\#(target)","label":"\#(target)","focusNoteId":null,"createdAt":"2026-11-29"}"#
}

private func receipt(_ item: String, created: Bool = true, replacing: String? = nil) -> String {
    let replace = replacing.map { "\"\($0)\"" } ?? "null"
    return #"{"item":\#(item),"created":\#(created),"replacedId":\#(replace)}"#
}

private func ranking(_ focus: String, _ ids: [String]) -> String {
    let entries = ids.map { #"{"id":"\#($0)","score":0.5,"relevancePercent":50,"sharedTags":[],"note":{"id":"\#($0)","body":"内容","createdAt":"2026-11-29"}}"# }.joined(separator: ",")
    return #"{"focus":{"id":"\#(focus)","body":"焦点","createdAt":"2026-11-29"},"mode":"lexical","indexed":0,"total":5,"related":[\#(entries)]}"#
}

// Unlike StubProtocol, withhold completion without blocking URLProtocol's delegate queue.
private final class FeedbackWireProtocol: URLProtocol, @unchecked Sendable {
    static let requests = OSAllocatedUnfairLock(initialState: [String: [String: [FeedbackWireProtocol]]]())
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        Self.requests.withLock { $0[host, default: [:]]["\(request.httpMethod ?? "GET") \(url.path)", default: []].append(self) }
    }
    override func stopLoading() { stopped.withLock { $0 = true } }

    func reply(_ body: String, status: Int) {
        guard !stopped.withLock({ $0 }), let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private struct FeedbackWire {
    let host = UUID().uuidString.lowercased() + ".example"
    let transport: URLSession
    let api: WeijiAPIClient

    init() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FeedbackWireProtocol.self]
        transport = URLSession(configuration: config)
        api = WeijiAPIClient(configuration: try ServerConfiguration(address: "http://\(host):5173", token: "test-token"), transport: transport)
    }

    func count(_ path: String) -> Int {
        FeedbackWireProtocol.requests.withLock { $0[host]?[path]?.count ?? 0 }
    }

    func body(_ path: String) -> [String: Any]? {
        FeedbackWireProtocol.requests.withLock { $0[host]?[path]?.last }.flatMap { jsonBody($0.request) }
    }

    func reply(_ path: String, _ body: String, index: Int = 0, status: Int = 200) {
        let request = FeedbackWireProtocol.requests.withLock { $0[host]?[path]?.remove(at: index) }
        request?.reply(body, status: status)
    }

    func close() {
        transport.invalidateAndCancel()
        FeedbackWireProtocol.requests.withLock { $0[host] = nil }
    }
}
