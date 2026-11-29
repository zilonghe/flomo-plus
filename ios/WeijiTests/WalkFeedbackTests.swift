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
        let a = #"{"id":"a","body":"原文","createdAt":"2026-11-29","revision":1,"turns":[]}"#
        let b = #"{"id":"b","body":"条目 #工作/日报","createdAt":"2026-11-29","revision":1,"turns":[]}"#
        let c = #"{"id":"c","body":"摘录","reading":{"bookTitle":" 旧书 "},"createdAt":"2026-11-29","revision":1,"turns":[]}"#
        let d = #"{"id":"d","body":"健康笔记","createdAt":"2026-11-29","revision":1,"turns":[]}"#
        let notes = #"{"notes":[\#(a),\#(b),\#(c),\#(d)],"deleted":[]}"#
        let related = zip(["a", "b", "c"], [a, b, c]).map { id, note in
            #"{"id":"\#(id)","score":0.5,"relevancePercent":50,"sharedTags":[],"note":\#(note)}"#
        }.joined(separator: ",")
        let dRanking = #"{"focus":\#(d),"mode":"lexical","indexed":0,"total":4,"related":[\#(related)]}"#
        let (config, transport) = try StubProtocol.make { request in
            switch request.url?.path {
            case "/api/session": return .init(status: 200, body: session)
            case "/api/notes": return .init(status: 200, body: notes)
            case "/api/notes/d/related": return .init(status: 200, body: dRanking)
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
        XCTAssertEqual(app.walk.result?.focus.id, "d")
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
        let visit = UUID()
        walk.beginReaderVisit(visit)
        await walk.dismissRelated(relatedItem("a"), focusNoteId: "f", api: api, visit: visit)
        await walk.loadFeedback(api: api)
        XCTAssertEqual(walk.feedbackStatus, .unavailable)
        XCTAssertFalse(walk.canWriteFeedback(api: api))
        await walk.clearFeedback(api: api)
        await walk.dismissRelated(relatedItem("a"), focusNoteId: "f", api: api, visit: visit)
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
        let visit = UUID()
        walk.beginReaderVisit(visit)
        let write = Task { await walk.dismissRelated(relatedItem("a"), focusNoteId: "f", api: api, visit: visit) }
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
            let visit = UUID(), otherVisit = UUID()
            walk.beginReaderVisit(visit)
            await walk.dismissRelated(relatedItem("a", tags: ["tag"]), focusNoteId: "f", api: api, visit: visit)
            XCTAssertEqual(walk.feedback.map(\.id), ["r1"])
            XCTAssertEqual(walk.feedbackNotice(for: visit)?.undoId, created ? "r1" : nil)
            XCTAssertEqual(walk.feedbackNotice(for: visit)?.upgrade?.target, created ? "tag" : nil)
            await walk.upgradeFeedback(api: api, visit: otherVisit)
            XCTAssertEqual(walk.feedback.map(\.id), ["r1"])
            await walk.upgradeFeedback(api: api, visit: visit)
            XCTAssertEqual(walk.feedback.map(\.id), [created ? "r2" : "r1"])
            XCTAssertEqual(walk.feedbackNotice(for: visit)?.undoId, upgradeCreated ? "r2" : nil)
            await walk.undoFeedback(api: api, visit: otherVisit)
            XCTAssertTrue(deletes.withLock { $0.isEmpty })
            await walk.undoFeedback(api: api, visit: visit)
            XCTAssertEqual(deletes.withLock { $0 }, upgradeCreated ? ["\(path)/r2"] : [])
            XCTAssertEqual(walk.feedback.map(\.id), upgradeCreated ? [] : [created ? "r2" : "r1"])
        }
    }

    func testResetAndAccountSwitchDiscardOldReadAndWrite() async throws {
        let old = try FeedbackWire(), fresh = try FeedbackWire()
        defer { old.close(); fresh.close() }
        let walk = WalkStore()
        walk.bindFeedback(api: old.api, sessionItems: [], startMutationEpoch: 0)
        let visit = UUID()
        walk.beginReaderVisit(visit)
        let read = Task { await walk.loadFeedback(api: old.api) }
        let write = Task { await walk.dismissRelated(relatedItem("a", tags: ["x"]), focusNoteId: "f", api: old.api, visit: visit) }
        try await wait { old.count("GET \(path)") == 1 && old.count("POST \(path)") == 1 }
        walk.reset()
        XCTAssertEqual(walk.feedbackStatus, .unloaded)
        XCTAssertFalse(walk.feedbackWriting)
        XCTAssertNil(walk.feedbackNotice(for: visit))
        let b = try decode(WalkFeedbackItem.self, ruleJSON("b", "note", "b"))
        walk.bindFeedback(api: fresh.api, sessionItems: [b], startMutationEpoch: walk.feedbackMutationEpoch)
        let newVisit = UUID()
        walk.beginReaderVisit(newVisit)
        old.reply("POST \(path)", receipt(ruleJSON("r1", "note", "a")))
        old.reply("GET \(path)", #"{"items":[]}"#)
        await read.value
        await write.value
        XCTAssertEqual(walk.feedback, [b])
        XCTAssertNil(walk.feedbackNotice(for: visit))
        XCTAssertNil(walk.feedbackNotice(for: newVisit))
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

    func testLateReaderFailureStaysOutOfTheNextVisit() async throws {
        let wire = try FeedbackWire()
        defer { wire.close() }
        let api = wire.api, walk = WalkStore(), aVisit = UUID(), bVisit = UUID()
        let post = "POST \(path)"
        walk.bindFeedback(api: api, sessionItems: [], startMutationEpoch: 0)
        walk.beginReaderVisit(aVisit)
        let first = Task { await walk.dismissRelated(relatedItem("x"), focusNoteId: "a", api: api, visit: aVisit) }
        try await wait { wire.count(post) == 1 }
        walk.beginReaderVisit(bVisit)
        walk.endReaderVisit(aVisit)
        let pivot = walk.pivot(to: "b", api: api)
        try await wait { wire.count("GET /api/notes/b/related") == 1 }
        wire.reply("GET /api/notes/b/related", ranking("b", ["x"]))
        await pivot?.value
        wire.reply(post, #"{"error":"A 写入失败"}"#, status: 500)
        await first.value
        XCTAssertEqual(walk.result?.focus.id, "b")
        XCTAssertEqual(walk.result?.related.map(\.id), ["x"])
        XCTAssertNil(walk.feedbackNotice(for: bVisit))
        XCTAssertNil(walk.feedbackError)
        XCTAssertTrue(walk.feedback.isEmpty)

        let second = Task { await walk.dismissRelated(relatedItem("x"), focusNoteId: "b", api: api, visit: bVisit) }
        try await wait { wire.count(post) == 1 }
        wire.reply(post, #"{"error":"B 的笔记已不存在"}"#, status: 404)
        await second.value
        XCTAssertEqual(walk.feedbackNotice(for: bVisit)?.error, "B 的笔记已不存在")
        XCTAssertNil(walk.feedbackNotice(for: bVisit)?.undoId)
        XCTAssertNil(walk.feedbackError)
        XCTAssertTrue(walk.feedbackLoaded, "POST 404 is not the old-server GET 404")
    }

    func testLateSuccessAfterReopeningSameNoteStillInstallsRuleAndRefreshes() async throws {
        let wire = try FeedbackWire()
        defer { wire.close() }
        let api = wire.api, walk = WalkStore(), firstVisit = UUID(), reopenedVisit = UUID()
        let post = "POST \(path)", rankingPath = "GET /api/notes/a/related"
        walk.bindFeedback(api: api, sessionItems: [], startMutationEpoch: 0)
        walk.beginReaderVisit(firstVisit)
        let pivot = walk.pivot(to: "a", api: api)
        try await wait { wire.count(rankingPath) == 1 }
        wire.reply(rankingPath, ranking("a", ["x", "y"]))
        await pivot?.value
        let write = Task { await walk.dismissRelated(relatedItem("x", tags: ["工作"]), focusNoteId: "a", api: api, visit: firstVisit) }
        try await wait { wire.count(post) == 1 }
        walk.endReaderVisit(firstVisit)
        XCTAssertTrue(walk.feedbackWriting, "closing the reader did not cancel the write")
        walk.beginReaderVisit(reopenedVisit)
        walk.pivot(to: "a", api: api)
        wire.reply(post, receipt(ruleJSON("r1", "note", "x")))
        await write.value
        XCTAssertEqual(walk.feedback.map(\.id), ["r1"])
        XCTAssertEqual(walk.feedbackMutationEpoch, 1)
        XCTAssertNil(walk.feedbackNotice(for: firstVisit))
        XCTAssertNil(walk.feedbackNotice(for: reopenedVisit), "old receipt has no undo or upgrade on the same note reopened")
        try await wait { wire.count(rankingPath) == 1 }
        wire.reply(rankingPath, ranking("a", ["y", "z"]))
        try await wait { !walk.loading }
        XCTAssertEqual(walk.result?.related.map(\.id), ["y", "z"])
    }

    func testRemove404DropsStaleRuleAndReconcilesWithoutAnOlderReadRollingItBack() async throws {
        let wire = try FeedbackWire()
        defer { wire.close() }
        let api = wire.api, walk = WalkStore()
        let aJSON = ruleJSON("r1", "note", "a"), bJSON = ruleJSON("r2", "tag", "b"), cJSON = ruleJSON("r3", "tag", "c")
        let a = try decode(WalkFeedbackItem.self, aJSON), b = try decode(WalkFeedbackItem.self, bJSON)
        let get = "GET \(path)", delete = "DELETE \(path)/\(a.id)", rankingPath = "GET /api/notes/f/related"
        walk.bindFeedback(api: api, sessionItems: [a, b], startMutationEpoch: 0)
        let pivot = walk.pivot(to: "f", api: api)
        try await wait { wire.count(rankingPath) == 1 }
        wire.reply(rankingPath, ranking("f", ["b"]))
        await pivot?.value
        let oldRead = Task { await walk.loadFeedback(api: api) }
        try await wait { wire.count(get) == 1 }
        let remove = Task { await walk.removeFeedback(a.id, api: api) }
        try await wait { wire.count(delete) == 1 }
        wire.reply(delete, #"{"error":"找不到这条漫步偏好。"}"#, status: 404)
        await remove.value
        XCTAssertEqual(walk.feedback, [b], "stale rule is gone before reconciliation responds")
        XCTAssertEqual(walk.feedbackMutationEpoch, 1)
        XCTAssertTrue(walk.feedbackLoaded)
        XCTAssertNil(walk.feedbackError)
        let index = NoteIndex([Note(id: "a", body: "a", createdAt: "2026-11-29", revision: 1)])
        XCTAssertEqual(walk.randomNote(in: index)?.id, "a")
        try await wait { wire.count(get) == 2 && wire.count(rankingPath) == 1 }
        wire.reply(rankingPath, ranking("f", ["a", "b"]))
        try await wait { !walk.loading }
        XCTAssertEqual(walk.result?.related.map(\.id), ["a", "b"])

        wire.reply(get, #"{"items":[\#(bJSON),\#(cJSON)]}"#, index: 1)
        try await wait { walk.feedback.map(\.id) == ["r2", "r3"] }
        wire.reply(get, #"{"items":[\#(aJSON),\#(bJSON)]}"#)
        await oldRead.value
        XCTAssertEqual(walk.feedback.map(\.id), ["r2", "r3"])
        XCTAssertEqual(walk.randomNote(in: index)?.id, "a")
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
