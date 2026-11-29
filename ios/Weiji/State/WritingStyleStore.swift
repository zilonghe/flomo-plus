import Foundation
import Observation

@Observable @MainActor
final class WritingStyleStore {
    static let maxRules = 1500
    static let maxAnchors = 5
    static let maxTopic = 500
    static let relayMessage = "Codex Relay 不支持提炼和盲测，可切换至 OpenAI。"
    private static let path = "/api/ai/writing-style"

    private(set) var style: WritingStyle?
    private(set) var loaded = false
    private(set) var loading = false
    private(set) var saving = false
    private(set) var generating = false
    private(set) var testing = false
    private(set) var error: String?
    private(set) var anchorError: String?
    private(set) var testError: String?
    private(set) var status: String?
    private(set) var suggestions: [WritingStyleAnchor] = []
    private(set) var pendingAnchorIDs: [String]?
    private(set) var testResult: BlindTestResponse?
    private(set) var vote: String?
    var scope = InsightScope()

    private var streamedRules = ""
    var rules: String { generating ? streamedRules : style?.rules ?? "" }
    var anchorIDs: [String] { pendingAnchorIDs ?? style?.anchorNoteIds ?? [] }
    var missingAnchorIDs: Set<String> {
        guard let style else { return [] }
        return Set(style.anchorNoteIds).subtracting(style.anchors.map(\.id)).intersection(anchorIDs)
    }
    var suggestedAnchorIDs: [String] { suggestions.map(\.id).filter { !anchorIDs.contains($0) } }
    var busy: Bool { saving || generating || testing }

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Bool, Never>?

    func reset() {
        invalidateLoad()
        work?.cancel()
        saveTask?.cancel()
        work = nil
        saveTask = nil
        style = nil
        loaded = false
        saving = false
        generating = false
        testing = false
        error = nil
        anchorError = nil
        testError = nil
        status = nil
        streamedRules = ""
        suggestions = []
        pendingAnchorIDs = nil
        testResult = nil
        vote = nil
        scope = InsightScope()
    }

    func load(api: WeijiAPIClient) async {
        guard !Task.isCancelled, !busy else { return }
        if let loadTask { await loadTask.value; return }

        let stamp = generation
        let initialScope = scope
        loading = true
        let task = Task {
            defer {
                if stamp == generation {
                    loading = false
                    loadTask = nil
                }
            }
            do {
                try Task.checkCancellation()
                let response: WritingStyleResponse = try await api.get(Self.path)
                guard current(stamp) else { return }
                if !loaded {
                    if scope == initialScope { scope = response.style?.scope ?? InsightScope() }
                    error = nil
                }
                style = response.style
                loaded = true
            } catch {
                if current(stamp) { self.error = error.localizedDescription }
            }
        }
        loadTask = task
        await task.value
    }

    @discardableResult
    func saveRules(_ rules: String, api: WeijiAPIClient) -> Task<Bool, Never>? {
        guard rules.utf16.count <= Self.maxRules else {
            error = "写作规则最多 1500 字。"
            return nil
        }
        return save(.init(rules: rules), api: api)
    }

    @discardableResult
    func addAnchor(_ id: String, api: WeijiAPIClient) -> Task<Bool, Never>? {
        guard !anchorIDs.contains(id) else { return nil }
        return saveAnchors(anchorIDs + [id], api: api)
    }

    @discardableResult
    func saveAnchors(_ ids: [String], api: WeijiAPIClient) -> Task<Bool, Never>? {
        guard ids.count <= Self.maxAnchors else {
            anchorError = "最多选择 5 条原句。"
            return nil
        }
        return save(.init(anchorNoteIds: ids), api: api)
    }

    @discardableResult
    func applySuggestions(api: WeijiAPIClient) -> Task<Bool, Never>? {
        guard !suggestedAnchorIDs.isEmpty, anchorIDs.count < Self.maxAnchors else { return nil }
        return saveAnchors(Array((anchorIDs + suggestedAnchorIDs).prefix(Self.maxAnchors)), api: api)
    }

    @discardableResult
    func removeMissingAnchors(api: WeijiAPIClient) -> Task<Bool, Never>? {
        guard !missingAnchorIDs.isEmpty else { return nil }
        return saveAnchors(anchorIDs.filter { !missingAnchorIDs.contains($0) }, api: api)
    }

    private func save(_ input: WritingStyleEdit, api: WeijiAPIClient) -> Task<Bool, Never>? {
        guard loaded, !busy else { return nil }
        invalidateLoad()
        let stamp = generation
        saving = true
        if let ids = input.anchorNoteIds {
            pendingAnchorIDs = ids
            anchorError = nil
        } else {
            error = nil
        }

        let task = Task {
            defer {
                if stamp == generation {
                    saving = false
                    saveTask = nil
                }
            }
            do {
                try Task.checkCancellation()
                let response: WritingStyleResponse = try await api.post(Self.path, input)
                guard current(stamp) else { return false }
                style = response.style
                if input.anchorNoteIds != nil { pendingAnchorIDs = nil }
                return true
            } catch {
                if current(stamp) {
                    if input.anchorNoteIds != nil { anchorError = error.localizedDescription }
                    else { self.error = error.localizedDescription }
                }
                return false
            }
        }
        saveTask = task
        return task
    }

    @discardableResult
    func generate(api: WeijiAPIClient, options: AIOptions, codexMode: String?) -> Task<Void, Never>? {
        guard !busy else { return nil }
        guard !Self.blocksGeneration(options, codexMode: codexMode) else {
            error = Self.relayMessage
            return nil
        }
        invalidateLoad()
        let stamp = generation
        generating = true
        error = nil
        streamedRules = ""
        var fields = options.fields
        fields["scope"] = .scope(scope)

        let task = Task {
            defer {
                if stamp == generation {
                    generating = false
                    status = nil
                    streamedRules = ""
                    work = nil
                }
            }
            do {
                try Task.checkCancellation()
                let response: WritingStyleGenerateResponse = try await api.stream(Self.path + "/generate", fields) { [weak self] frame in
                    await self?.receive(frame, stamp: stamp)
                }
                guard current(stamp) else { return }
                style = response.style
                loaded = true
                suggestions = response.suggestedAnchors
            } catch {
                if current(stamp) { self.error = error.localizedDescription }
            }
        }
        work = task
        return task
    }

    func stopGeneration() {
        guard generating else { return }
        stopWork()
        generating = false
        streamedRules = ""
        status = nil
    }

    @discardableResult
    func runTest(api: WeijiAPIClient, options: AIOptions, codexMode: String?, topic: String) -> Task<Void, Never>? {
        guard !busy, loaded, style?.ready == true else { return nil }
        guard !Self.blocksGeneration(options, codexMode: codexMode) else {
            testError = Self.relayMessage
            return nil
        }
        invalidateLoad()
        let stamp = generation
        testing = true
        testError = nil
        testResult = nil
        vote = nil
        var fields = options.nonStreamingFields
        let prompt = clippedUTF16(topic.trimmingCharacters(in: .whitespacesAndNewlines), to: Self.maxTopic)
        if !prompt.isEmpty { fields["prompt"] = .string(prompt) }

        let task = Task {
            defer {
                if stamp == generation {
                    testing = false
                    work = nil
                }
            }
            do {
                try Task.checkCancellation()
                let result: BlindTestResponse = try await api.post(Self.path + "/blind-test", fields)
                guard current(stamp) else { return }
                testResult = result
            } catch {
                if current(stamp) { testError = error.localizedDescription }
            }
        }
        work = task
        return task
    }

    func stopTest() {
        guard testing else { return }
        stopWork()
        testing = false
    }

    func submitVote(_ choice: String) {
        guard testResult != nil, vote == nil, ["A", "B", "tie"].contains(choice) else { return }
        vote = choice
    }

    func candidateTitle(_ candidate: BlindTestCandidate) -> String {
        let title = "版本 \(candidate.slot)"
        guard vote != nil else { return title }
        return title + (candidate.variant == "styled" ? " · 写作风格" : " · 基准")
    }

    static func blocksGeneration(_ options: AIOptions, codexMode: String?) -> Bool {
        options.provider == .codex && codexMode == "relay"
    }

    private func receive(_ frame: SSEParser.Frame, stamp: Int) {
        guard current(stamp) else { return }
        let data = Data(frame.data.utf8)
        if frame.event == "status" {
            status = (try? JSONDecoder().decode(StreamStatus.self, from: data))?.message
        } else if frame.event == "delta", let delta = try? JSONDecoder().decode(StreamDelta.self, from: data) {
            streamedRules = clippedUTF16(streamedRules + delta.text, to: Self.maxRules)
        }
    }

    private func current(_ stamp: Int) -> Bool { stamp == generation && !Task.isCancelled }

    // A view can leave while a shared GET is in flight. A write or reset retires that GET.
    private func invalidateLoad() {
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        loading = false
    }

    private func stopWork() {
        invalidateLoad()
        work?.cancel()
        work = nil
    }
}
