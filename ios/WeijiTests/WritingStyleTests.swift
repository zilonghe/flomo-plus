import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import Weiji

@MainActor
final class WritingStyleTests: XCTestCase {
    private let path = "/api/ai/writing-style"
    private var generationPath: String { path + "/generate" }
    private var testPath: String { path + "/blind-test" }

    private let original = #"{"id":"old","createdAt":"2026-11-28","excerpt":"原句"}"#
    private let suggested = #"{"id":"suggested","createdAt":"2026-11-29","excerpt":"推荐"}"#
    private let candidates = #"[{"slot":"A","variant":"styled","text":"甲"},{"slot":"B","variant":"baseline","text":"乙"}]"#
    private let empty = #"{"style":null}"#
    private let openAI = AIOptions(provider: .openai, model: "custom", apiKey: "test")
    private let codex = AIOptions(provider: .codex, model: "gateway-model", apiKey: "unused")

    private func style(_ rules: String, ids: String = #"["old"]"#, anchors: String? = nil, ready: Bool = true) -> String {
        let resolved = anchors ?? "[\(original)]"
        let missing = ids != "[]" && resolved == "[]" ? 1 : 0
        return #"{"rules":"\#(rules)","anchorNoteIds":\#(ids),"anchors":\#(resolved),"missingAnchorCount":\#(missing),"scope":{"range":"all","tzOffsetMinutes":0,"tags":[],"tagMode":"any"},"noteCount":12,"updatedAt":"2026-11-29","ready":\#(ready)}"#
    }

    private func envelope(_ value: String) -> String { #"{"style":\#(value)}"# }
    private func generated(_ rules: String) -> String {
        let result = #"{"style":\#(style(rules)),"suggestedAnchors":[\#(suggested)]}"#
        return frame("done", result)
    }
    private func frame(_ event: String, _ data: String) -> String { "event: \(event)\ndata: \(data)\n\n" }
    private func blind(source: String = #"{"kind":"topic","text":"散步"}"#) -> String {
        #"{"source":\#(source),"candidates":\#(candidates)}"#
    }

    func testOriginalWritingAndStrictEnvelope() async throws {
        let decoder = JSONDecoder()
        XCTAssertNil(try decoder.decode(WritingStyleResponse.self, from: Data(empty.utf8)).style)
        XCTAssertThrowsError(try decoder.decode(WritingStyleResponse.self, from: Data("{}".utf8)))
        XCTAssertThrowsError(try decoder.decode(WritingStyleResponse.self, from: Data(#"{"style":{}}"#.utf8)))
        var note = Note(id: "note", body: "  原创\n", createdAt: "2026-11-28", revision: 1)
        XCTAssertEqual(Note.extractOriginalWriting(from: note), "原创")
        note.body = " \n"
        XCTAssertNil(Note.extractOriginalWriting(from: note))
        note.reading = Reading(bookTitle: "书")
        note.body = "未标来源"
        XCTAssertNil(Note.extractOriginalWriting(from: note))
        note.body = " \n\n原文：书摘"
        XCTAssertNil(Note.extractOriginalWriting(from: note))
        note.body = "  我的想法\n\n原文：书摘"
        XCTAssertEqual(Note.extractOriginalWriting(from: note), "我的想法")
    }

    func testColdLoadFailureBlocksEditsUntilExplicitEmptyResponse() async throws {
        let wire = try StyleHTTP()
        defer { wire.close() }
        let api = wire.api()
        let store = WritingStyleStore()
        for (status, body) in [(503, #"{"error":"暂时不可用"}"#), (200, "{}"), (200, #"{"style":{"rules":"损坏"}}"#)] {
            wire.reply(path, status: status, body: body)
            await store.load(api: api)
            XCTAssertFalse(store.loaded)
            XCTAssertNotNil(store.loadError)
            XCTAssertNil(store.saveRules("文本", api: api))
            XCTAssertNil(store.addAnchor("note", api: api))
            XCTAssertNil(store.pendingAnchorIDs)
        }
        XCTAssertTrue(wire.requests(path, method: "POST").isEmpty)

        wire.reply(path, body: empty)
        await store.load(api: api)
        XCTAssertTrue(store.loaded)
        XCTAssertNil(store.style)
        XCTAssertNil(store.loadError)

        let tooLong = String(repeating: "🙂", count: 751)
        XCTAssertNil(store.saveRules(tooLong, api: api))
        XCTAssertTrue(wire.requests(path, method: "POST").isEmpty)
        let draft = String(repeating: "🙂", count: 750)
        wire.reply(path, method: "POST", status: 503, body: #"{"error":"稍后重试"}"#)
        try await expectSave(store.saveRules(draft, api: api), succeeds: false)
        XCTAssertEqual(store.rules, "")
        XCTAssertEqual(store.error, "稍后重试")

        wire.reply(path, status: 503, body: #"{"error":"刷新失败"}"#)
        await store.load(api: api)
        XCTAssertEqual(store.loadError, "刷新失败")
        XCTAssertEqual(store.error, "稍后重试")
        wire.reply(path, body: empty)
        await store.load(api: api)
        XCTAssertNil(store.loadError)
        XCTAssertEqual(store.error, "稍后重试")

        wire.reply(path, method: "POST", body: envelope(style(draft, ids: "[]", anchors: "[]")))
        try await expectSave(store.saveRules(draft, api: api), succeeds: true)
        let writes = wire.requests(path, method: "POST")
        XCTAssertEqual(writes.count, 2)
        XCTAssertTrue(writes.allSatisfy { $0.keys.sorted() == ["rules"] && $0["rules"] as? String == draft })
        XCTAssertEqual(store.rules, draft)
        XCTAssertNil(store.error)
    }

    func testColdLoadBlocksGenerationUntilExplicitEmptyResponse() async throws {
        let wire = try StyleHTTP()
        defer { wire.close() }
        let api = wire.api()
        let store = WritingStyleStore()
        wire.reply(generationPath, body: generated("新提炼"), stream: true)

        func expectBlocked() async {
            let task = store.generate(api: api, options: openAI, codexMode: nil)
            XCTAssertNil(task)
            await task?.value
            XCTAssertTrue(wire.requests(generationPath).isEmpty)
        }

        let first = Task { await store.load(api: api) }
        try await wait { wire.waiting(path) == 1 }
        XCTAssertTrue(store.loading)
        await expectBlocked()
        XCTAssertTrue(store.loading)
        try XCTUnwrap(wire.take(path)).complete(status: 503, body: #"{"error":"暂时不可用"}"#)
        await first.value
        await expectBlocked()

        for body in ["{}", #"{"style":{"rules":"损坏"}}"#] {
            wire.reply(path, body: body)
            await store.load(api: api)
            XCTAssertFalse(store.loaded)
            await expectBlocked()
        }

        wire.reply(path, body: empty)
        await store.load(api: api)
        XCTAssertTrue(store.loaded)
        XCTAssertNil(store.style)
        let extraction = try XCTUnwrap(store.generate(api: api, options: openAI, codexMode: nil))
        await extraction.value
        XCTAssertEqual(wire.requests(generationPath).count, 1)
        XCTAssertEqual(store.rules, "新提炼")
    }

    func testAnchorWritesKeepExistingIDsAndRejectedSelectionUntilExplicitRemoval() async throws {
        let wire = try StyleHTTP()
        defer { wire.close() }
        let api = wire.api()
        let store = WritingStyleStore()
        wire.reply(path, body: envelope(style("旧规则")))
        await store.load(api: api)
        XCTAssertNil(store.saveAnchors((1...6).map { "\($0)" }, api: api))
        XCTAssertTrue(wire.requests(path, method: "POST").isEmpty)

        wire.reply(path, method: "POST", status: 400, body: #"{"error":"所选锚点笔记不存在或已删除。"}"#)
        try await expectSave(store.addAnchor("new", api: api), succeeds: false)
        XCTAssertEqual(wire.requests(path, method: "POST").last?["anchorNoteIds"] as? [String], ["old", "new"])
        XCTAssertEqual(store.style?.anchorNoteIds, ["old"])
        XCTAssertEqual(store.pendingAnchorIDs, ["old", "new"])
        XCTAssertEqual(store.anchorError, "所选锚点笔记不存在或已删除。")

        wire.reply(path, body: envelope(style("旧规则", anchors: "[]")))
        await store.load(api: api)
        XCTAssertEqual(store.missingAnchorIDs, ["old"])
        XCTAssertEqual(store.pendingAnchorIDs, ["old", "new"])
        wire.reply(path, method: "POST", body: envelope(style("旧规则", ids: #"["new"]"#, anchors: "[]")))
        try await expectSave(store.removeMissingAnchors(api: api), succeeds: true)
        XCTAssertEqual(wire.requests(path, method: "POST").last?["anchorNoteIds"] as? [String], ["new"])
        XCTAssertNil(store.pendingAnchorIDs)
        XCTAssertNil(store.anchorError)

        wire.reply(generationPath, body: generated("新规则"), stream: true)
        try await XCTUnwrap(store.generate(api: api, options: openAI, codexMode: nil)).value
        XCTAssertEqual(store.suggestedAnchorIDs, ["suggested"])
        wire.reply(path, method: "POST", body: envelope(style("新规则", ids: #"["old","suggested"]"#, anchors: "[\(original),\(suggested)]")))
        try await expectSave(store.applySuggestions(api: api), succeeds: true)
        let request = try XCTUnwrap(wire.requests(path, method: "POST").last)
        XCTAssertEqual(request.keys.sorted(), ["anchorNoteIds"])
        XCTAssertEqual(request["anchorNoteIds"] as? [String], ["old", "suggested"])
        XCTAssertEqual(store.anchorIDs, ["old", "suggested"])
    }

    func testLoadIsSharedAcrossViewCancellationAndLateGetCannotReplaceSave() async throws {
        let wire = try StyleHTTP()
        defer { wire.close() }
        let api = wire.api()
        let store = WritingStyleStore()
        let first = Task { await store.load(api: api) }
        try await wait { wire.waiting(path) == 1 }
        let response = try XCTUnwrap(wire.take(path))
        first.cancel()
        var reentered = false
        let second = Task {
            reentered = true
            await store.load(api: api)
        }
        try await wait { reentered }
        response.complete(body: envelope(style("旧规则")))
        await first.value
        wire.reply(path, body: envelope(style("旧规则")))
        wire.take(path)?.complete(body: envelope(style("旧规则")))
        await second.value
        XCTAssertEqual(wire.requests(path).count, 1)
        XCTAssertEqual(store.rules, "旧规则")

        wire.hold(path)
        let read = Task { await store.load(api: api) }
        try await wait { wire.waiting(path) == 1 }
        let delayed = try XCTUnwrap(wire.take(path))
        wire.reply(path, method: "POST", body: envelope(style("新规则")))
        try await expectSave(store.saveRules("新规则", api: api), succeeds: true)
        delayed.complete(body: envelope(style("旧规则")))
        await read.value
        XCTAssertFalse(store.loading)
        XCTAssertEqual(store.rules, "新规则")
    }

    func testRelayOnlyBlocksCodexGenerationAndRequestsMatchProvider() async throws {
        let wire = try StyleHTTP()
        defer { wire.close() }
        let api = wire.api()
        let store = WritingStyleStore()
        wire.reply(path, body: envelope(style("旧规则")))
        await store.load(api: api)
        XCTAssertNil(store.generate(api: api, options: codex, codexMode: "relay"))
        XCTAssertNil(store.runTest(api: api, options: codex, codexMode: "relay", topic: ""))
        XCTAssertTrue(wire.requests(generationPath).isEmpty)
        XCTAssertTrue(wire.requests(testPath).isEmpty)
        wire.reply(path, method: "POST", body: envelope(style("手动编辑")))
        try await expectSave(store.saveRules("手动编辑", api: api), succeeds: true)

        store.scope = InsightScope(range: "custom", startDate: "2026-11-01", endDate: "2026-11-29")
        wire.reply(generationPath, body: generated("提炼的新规则"), stream: true)
        wire.reply(testPath, body: blind())
        for (options, mode) in [(openAI, "relay"), (codex, "gateway")] {
            try await XCTUnwrap(store.generate(api: api, options: options, codexMode: mode)).value
            try await XCTUnwrap(store.runTest(api: api, options: options, codexMode: mode, topic: "散步")).value
            let generation = try XCTUnwrap(wire.requests(generationPath).last)
            let test = try XCTUnwrap(wire.requests(testPath).last)
            for request in [generation, test] {
                XCTAssertEqual(request["provider"] as? String, options.provider.rawValue)
                XCTAssertEqual(request["model"] as? String, options.model)
                XCTAssertEqual(request["apiKey"] as? String, options.provider == .openai ? options.apiKey : nil)
            }
            XCTAssertEqual(generation["stream"] as? Bool, true)
            XCTAssertEqual((generation["scope"] as? [String: Any])?["range"] as? String, "custom")
            XCTAssertEqual((generation["scope"] as? [String: Any])?["startDate"] as? String, "2026-11-01")
            XCTAssertEqual((generation["scope"] as? [String: Any])?["endDate"] as? String, "2026-11-29")
            XCTAssertNil(test["stream"])
            XCTAssertEqual(store.rules, "提炼的新规则")
            XCTAssertEqual(store.suggestions.map(\.id), ["suggested"])
            XCTAssertNotNil(store.testResult)
        }
    }

    func testBlindTestGuardsPayloadAndReveal() async throws {
        let wire = try StyleHTTP()
        defer { wire.close() }
        let api = wire.api()
        let store = WritingStyleStore()
        XCTAssertNil(store.runTest(api: api, options: openAI, codexMode: nil, topic: ""))
        wire.reply(path, body: envelope(style("", ids: "[]", anchors: "[]", ready: false)))
        await store.load(api: api)
        XCTAssertNil(store.runTest(api: api, options: openAI, codexMode: nil, topic: ""))
        wire.reply(path, body: envelope(style("旧规则")))
        await store.load(api: api)
        let saving = try XCTUnwrap(store.saveRules("暂未保存", api: api))
        try await wait { wire.waiting(path, method: "POST") == 1 }
        XCTAssertNil(store.runTest(api: api, options: openAI, codexMode: nil, topic: ""))
        try XCTUnwrap(wire.take(path, method: "POST")).complete(body: envelope(style("新规则")))
        try await expectSave(saving, succeeds: true)
        let extraction = try XCTUnwrap(store.generate(api: api, options: openAI, codexMode: nil))
        try await wait { wire.waiting(generationPath) == 1 }
        XCTAssertNil(store.runTest(api: api, options: openAI, codexMode: nil, topic: ""))
        XCTAssertTrue(wire.requests(testPath).isEmpty)
        try XCTUnwrap(wire.take(generationPath)).complete(body: generated("提炼规则"), stream: true)
        await extraction.value

        wire.reply(testPath, body: blind())
        for vote in ["A", "B", "tie"] {
            let topic = String(repeating: "🪴", count: 251)
            try await XCTUnwrap(store.runTest(api: api, options: openAI, codexMode: nil, topic: topic)).value
            let request = try XCTUnwrap(wire.requests(testPath).last)
            XCTAssertEqual((request["prompt"] as? String)?.utf16.count, 500)
            XCTAssertNil(request["stream"])
            let results = try XCTUnwrap(store.testResult).candidates
            XCTAssertEqual(results.map(store.candidateTitle), ["版本 A", "版本 B"])
            XCTAssertNil(store.vote)
            store.submitVote(vote)
            XCTAssertEqual(results.map(store.candidateTitle), ["版本 A · 写作风格", "版本 B · 基准"])
            XCTAssertEqual(store.vote, vote)
            store.submitVote(vote == "A" ? "B" : "A")
            XCTAssertEqual(store.vote, vote)
        }

        wire.reply(testPath, body: blind(source: #"{"kind":"note","noteId":"holdout","text":"留出原句"}"#))
        try await XCTUnwrap(store.runTest(api: api, options: openAI, codexMode: nil, topic: " \n ")).value
        XCTAssertNil(wire.requests(testPath).last?["prompt"])
        XCTAssertEqual(store.testResult?.source.noteId, "holdout")
        XCTAssertNil(store.vote)
    }

    func testExtractionFailureAndStopRevertStreamedRules() async throws {
        let wire = try StyleHTTP()
        defer { wire.close() }
        let api = wire.api()
        let store = WritingStyleStore()
        wire.reply(path, body: envelope(style("旧规则")))
        await store.load(api: api)
        let partial = frame("status", #"{"message":"正在提炼"}"#) + frame("delta", #"{"text":"部分规则"}"#)
        wire.reply(generationPath, body: partial + frame("error", #"{"message":"提炼失败"}"#), stream: true)
        try await XCTUnwrap(store.generate(api: api, options: openAI, codexMode: nil)).value
        XCTAssertEqual(store.rules, "旧规则")
        XCTAssertNotNil(store.error)

        wire.hold(generationPath)
        let extraction = try XCTUnwrap(store.generate(api: api, options: openAI, codexMode: nil))
        try await wait { wire.waiting(generationPath) == 1 }
        let response = try XCTUnwrap(wire.take(generationPath))
        #if !os(Linux)
        response.begin(stream: true)
        response.write(partial + ": " + String(repeating: " ", count: 8192) + "\n\n")
        try await wait { store.status == "正在提炼" && store.rules == "部分规则" }
        #endif
        store.stopGeneration()
        #if !os(Linux)
        response.write(generated("已取消"))
        response.finish()
        #else
        response.complete(body: generated("已取消"), stream: true)
        #endif
        await extraction.value
        XCTAssertFalse(store.generating)
        XCTAssertNil(store.status)
        XCTAssertEqual(store.rules, "旧规则")
        XCTAssertTrue(store.suggestions.isEmpty)
    }

    func testInsightsResetDiscardsPreviousAccountGenerationAndTests() async throws {
        let old = try StyleHTTP()
        let next = try StyleHTTP()
        defer { old.close(); next.close() }
        let oldAPI = old.api()
        let newAPI = next.api()
        let insights = InsightsStore()
        let store = insights.writingStyle
        old.reply(path, body: envelope(style("旧账号")))
        next.reply(path, body: envelope(style("新账号")))
        await store.load(api: oldAPI)
        let extraction = try XCTUnwrap(store.generate(api: oldAPI, options: openAI, codexMode: nil))
        try await wait { old.waiting(generationPath) == 1 }
        let lateStyle = try XCTUnwrap(old.take(generationPath))

        insights.reset()
        await store.load(api: newAPI)
        lateStyle.complete(body: generated("迟到的旧规则"), stream: true)
        await extraction.value
        XCTAssertEqual(store.rules, "新账号")
        XCTAssertTrue(store.suggestions.isEmpty)

        let cancelledTest = try XCTUnwrap(store.runTest(api: newAPI, options: openAI, codexMode: nil, topic: ""))
        try await wait { next.waiting(testPath) == 1 }
        let cancelled = try XCTUnwrap(next.take(testPath))
        store.stopTest()
        cancelled.complete(body: blind())
        await cancelledTest.value
        XCTAssertNil(store.testResult)
        XCTAssertNil(store.vote)

        insights.reset()
        await store.load(api: oldAPI)
        let test = try XCTUnwrap(store.runTest(api: oldAPI, options: openAI, codexMode: nil, topic: ""))
        try await wait { old.waiting(testPath) == 1 }
        let lateTest = try XCTUnwrap(old.take(testPath))
        insights.reset()
        await store.load(api: newAPI)
        lateTest.complete(body: blind())
        await test.value
        XCTAssertEqual(store.rules, "新账号")
        XCTAssertFalse(store.busy)
        XCTAssertNil(store.testResult)
        XCTAssertNil(store.vote)
        XCTAssertNil(store.testError)
    }

    private func expectSave(_ task: Task<Bool, Never>?, succeeds: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let task = try XCTUnwrap(task, file: file, line: line)
        let saved = await task.value
        XCTAssertEqual(saved, succeeds, file: file, line: line)
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let clock = ContinuousClock()
        let limit = clock.now + .seconds(3)
        while !condition(), clock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        guard condition() else {
            XCTFail("Timed out waiting for the request", file: file, line: line)
            throw WeijiAPIError.interrupted
        }
    }
}
// Asynchronous holds let a save overtake a GET and let a test observe individual SSE frames.
private final class StyleHTTP: @unchecked Sendable {
    private typealias Handler = (StyleProtocol) -> Void
    let config: ServerConfiguration
    private let host = UUID().uuidString.lowercased() + ".example"
    private let lock = NSLock()
    private var routes: [String: Handler] = [:]
    private var pending: [String: [StyleProtocol]] = [:]
    private var bodies: [String: [[String: Any]]] = [:]
    private var transports: [URLSession] = []

    init() throws {
        config = try ServerConfiguration(address: "http://" + host, token: "test-token")
        StyleProtocol.register(host) { [weak self] request in self?.receive(request) }
    }

    func transport() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StyleProtocol.self]
        let transport = URLSession(configuration: configuration)
        lock.withLock { transports.append(transport) }
        return transport
    }

    func api() -> WeijiAPIClient { WeijiAPIClient(configuration: config, transport: transport()) }
    func close() {
        StyleProtocol.register(host, handler: nil)
        for transport in lock.withLock({ transports }) { transport.invalidateAndCancel() }
    }

    func reply(_ path: String, method: String? = nil, status: Int = 200, body: String, stream: Bool = false) {
        let key = route(path, method ?? defaultMethod(path))
        lock.withLock { routes[key] = { $0.complete(status: status, body: body, stream: stream) } }
    }

    func hold(_ path: String, method: String? = nil) {
        let key = route(path, method ?? defaultMethod(path))
        lock.withLock { routes[key] = nil }
    }

    func waiting(_ path: String, method: String? = nil) -> Int {
        lock.withLock { pending[route(path, method ?? defaultMethod(path))]?.count ?? 0 }
    }

    func take(_ path: String, method: String? = nil) -> StyleProtocol? {
        lock.withLock {
            let key = route(path, method ?? defaultMethod(path))
            guard let first = pending[key]?.first else { return nil }
            pending[key]?.removeFirst()
            return first
        }
    }

    func requests(_ path: String, method: String? = nil) -> [[String: Any]] {
        lock.withLock { bodies[route(path, method ?? defaultMethod(path))] ?? [] }
    }

    private func receive(_ call: StyleProtocol) {
        let request = call.request
        let key = route(request.url?.path ?? "", request.httpMethod ?? "GET")
        let body = styleRequestBody(request) ?? [:]
        let handler = lock.withLock { () -> Handler? in
            bodies[key, default: []].append(body)
            if let route = routes[key] { return route }
            pending[key, default: []].append(call)
            return nil
        }
        handler?(call)
    }

    private func route(_ path: String, _ method: String) -> String { method + " " + path }
    private func defaultMethod(_ path: String) -> String {
        path.hasSuffix("/generate") || path.hasSuffix("/blind-test") ? "POST" : "GET"
    }
}

private final class StyleProtocol: URLProtocol, @unchecked Sendable {
    private static let registryLock = NSLock()
    private static var handlers: [String: (StyleProtocol) -> Void] = [:]
    private static let deliveryKey = DispatchSpecificKey<Bool>()
    private static let deliveryQueue: DispatchQueue = {
        let queue = DispatchQueue(label: "weiji.tests.writing-style-protocol")
        queue.setSpecific(key: deliveryKey, value: true)
        return queue
    }()
    private var stopped = false

    static func register(_ host: String, handler: ((StyleProtocol) -> Void)?) {
        registryLock.withLock { handlers[host] = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let handler = Self.registryLock.withLock { Self.handlers[request.url?.host ?? ""] }
        if let handler { handler(self) }
        else { complete(status: 500, body: "Unexpected request") }
    }
    override func stopLoading() { onDeliveryQueue { stopped = true } }

    private func onDeliveryQueue<T>(_ action: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.deliveryKey) == true { return action() }
        return Self.deliveryQueue.sync(execute: action)
    }

    private func deliver(_ event: (URLProtocolClient) -> Void) {
        onDeliveryQueue {
            if !stopped, let client { event(client) }
        }
    }

    func begin(status: Int = 200, stream: Bool) {
        guard let url = request.url else { return }
        let headers = ["Content-Type": stream ? "text/event-stream" : "application/json"]
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else { return }
        deliver { $0.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
    }

    func write(_ body: String) {
        deliver { $0.urlProtocol(self, didLoad: Data(body.utf8)) }
    }

    func finish() {
        deliver { $0.urlProtocolDidFinishLoading(self) }
    }

    func complete(status: Int = 200, body: String, stream: Bool = false) {
        begin(status: status, stream: stream)
        write(body)
        finish()
    }
}
private func styleRequestBody(_ request: URLRequest) -> [String: Any]? {
    let data: Data
    if let body = request.httpBody {
        data = body
    } else if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 2_048)
        var body = Data()
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            body.append(contentsOf: buffer.prefix(count))
        }
        data = body
    } else {
        return nil
    }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}
