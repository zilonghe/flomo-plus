import Foundation
import Observation

struct WalkCardBadge: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case tag(root: String), book }

    let text: String
    let kind: Kind

    static func accent(for kind: Kind) -> ThemeAccent {
        guard case let .tag(root) = kind else { return .graphite }
        var h: UInt32 = 2_166_136_261
        for byte in root.lowercased().utf8 {
            h = (h ^ UInt32(byte)) &* 16_777_619
        }
        return [ThemeAccent.pine, .indigo, .clay, .plum][Int(h % 4)]
    }

    static func badges(for item: RelatedNotes.Item) -> [Self] {
        let bodyTags = TagParser.tags(in: item.note.body)
        let bodyTagSet = Set(bodyTags)
        let shared = item.sharedTags.lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        var badges: [Self] = []
        if let tag = shared.first(where: bodyTagSet.contains) ?? bodyTags.first {
            let root = String(tag.split(separator: "/").first ?? Substring(tag))
            badges.append(Self(text: "#" + tag, kind: .tag(root: root)))
        }
        if let book = item.note.reading?.bookTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !book.isEmpty {
            badges.append(Self(text: book, kind: .book))
        }
        return badges
    }
}

@Observable @MainActor
final class WalkStore {
    enum FeedbackStatus { case unloaded, loaded, unavailable }

    struct FeedbackNotice {
        var text: String? = nil
        var undoId: String? = nil
        var upgrade: WalkFeedbackUpgrade? = nil
        var focusNoteId: String? = nil
        var error: String? = nil
    }

    private struct FeedbackList: Decodable, Sendable { let items: [WalkFeedbackItem] }
    private struct FeedbackWrite: Encodable, Sendable {
        let kind: WalkFeedbackKind
        let target: String
        let focusNoteId: String?
        var replaceId: String? = nil
    }
    private struct FeedbackReceipt: Decodable, Sendable {
        let item: WalkFeedbackItem
        let created: Bool
        let replacedId: String?
    }
    private struct FeedbackDelete: Decodable, Sendable { let deleted: String?; let cleared: Int? }
    private static let feedbackPath = "/api/walk/feedback"

    private(set) var feedbackStatus = FeedbackStatus.unloaded
    private(set) var feedback: [WalkFeedbackItem] = []
    private var readerVisit: UUID?
    private var readerNotice: FeedbackNotice?
    private(set) var feedbackError: String?
    private(set) var feedbackWriting = false
    var feedbackLoaded: Bool { feedbackStatus == .loaded }
    private(set) var feedbackMutationEpoch = 0
    @ObservationIgnored private var sessionEpoch = 0
    @ObservationIgnored private var feedbackReadEpoch = 0
    @ObservationIgnored private var feedbackClient: ObjectIdentifier?
    private var pendingNoteId: String?

    private var rawResult: RelatedNotes?
    var result: RelatedNotes? { rawResult.flatMap(validResult) }
    private(set) var loading = false
    private(set) var error: String?
    private var history: [RelatedNotes] = []
    var previousFocus: RelatedNoteSummary? { history.last?.focus }
    @ObservationIgnored private var validNoteIds: Set<String>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var requestedNoteID: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    func reset() {
        generation += 1
        task?.cancel()
        task = nil
        requestedNoteID = nil
        rawResult = nil
        history = []
        sessionEpoch += 1
        feedbackMutationEpoch += 1
        feedbackClient = nil
        feedbackStatus = .unloaded
        feedback = []
        readerVisit = nil
        readerNotice = nil
        feedbackError = nil
        feedbackWriting = false
        pendingNoteId = nil
        validNoteIds = nil
        loading = false
        error = nil
    }

    func previous() {
        guard let previous = history.popLast() else { return }
        generation += 1
        task?.cancel()
        loading = false
        error = nil
        requestedNoteID = previous.focus.id
        rawResult = previous
    }

    func syncValidIds(_ ids: Set<String>) {
        validNoteIds = ids
        history = history.compactMap(liveResult)
        if let rawResult { self.rawResult = liveResult(rawResult) ?? history.popLast() }
    }

    private func liveResult(_ value: RelatedNotes) -> RelatedNotes? {
        guard let validNoteIds else { return value }
        guard validNoteIds.contains(value.focus.id) else { return nil }
        return RelatedNotes(focus: value.focus, mode: value.mode, indexed: value.indexed, total: value.total,
                            related: value.related.filter { validNoteIds.contains($0.id) })
    }

    private func validResult(_ value: RelatedNotes) -> RelatedNotes? {
        guard let value = liveResult(value) else { return nil }
        return RelatedNotes(focus: value.focus, mode: value.mode, indexed: value.indexed, total: value.total,
                            related: value.related.filter { !isSuppressed(id: $0.id, body: $0.note.body, reading: $0.note.reading) })
    }

    func isSuppressed(_ note: Note) -> Bool {
        isSuppressed(id: note.id, body: note.body, reading: note.reading)
    }

    private func isSuppressed(id: String, body: String, reading: Reading?) -> Bool {
        if id == pendingNoteId { return true }
        guard !feedback.isEmpty else { return false }
        let tags = TagParser.tags(in: body)
        let book = reading?.bookTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return feedback.contains { rule in
            switch rule.kind {
            case .note: id == rule.target
            case .tag: tags.contains { $0 == rule.target || $0.hasPrefix(rule.target + "/") }
            case .book: book == rule.target
            }
        }
    }

    func randomNote(in index: NoteIndex, excluding id: String? = nil) -> Note? {
        index.entries.lazy.filter { $0.note.id != id && !self.isSuppressed($0.note) }.randomElement()?.note
    }

    @discardableResult
    func shuffle(notes: [Note], api: WeijiAPIClient) -> Task<Void, Never>? {
        let current = result?.focus.id
        guard let note = notes.lazy.filter({ $0.id != current && !self.isSuppressed($0) }).randomElement() else { return nil }
        return pivot(to: note.id, api: api)
    }

    @discardableResult
    func pivot(to noteId: String, api: WeijiAPIClient, keepHistory: Bool = true, force: Bool = false) -> Task<Void, Never>? {
        if !force, noteId == rawResult?.focus.id {
            requestedNoteID = noteId
            generation += 1
            task?.cancel()
            loading = false
            error = nil
            return nil
        }
        if !force, loading && requestedNoteID == noteId { return task }
        requestedNoteID = noteId
        generation += 1
        let stamp = generation
        task?.cancel()
        loading = true
        error = nil
        let currentTask = Task {
            defer { if stamp == generation { loading = false } }
            do {
                let next: RelatedNotes = try await api.get("/api/notes/\(noteId)/related?limit=10")
                commitResponse(next, generation: stamp, keepHistory: keepHistory && !force)
            } catch is CancellationError {
            } catch {
                if stamp == generation, !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        task = currentTask
        return currentTask
    }

    private func commitResponse(_ next: RelatedNotes, generation stamp: Int, keepHistory: Bool) {
        guard stamp == generation, !Task.isCancelled, let sanitized = liveResult(next) else { return }
        if keepHistory, let rawResult, let previous = liveResult(rawResult) { history.append(previous) }
        rawResult = sanitized
    }

    func bindFeedback(api: WeijiAPIClient, sessionItems: [WalkFeedbackItem]?, startMutationEpoch: Int) {
        feedbackClient = ObjectIdentifier(api)
        if startMutationEpoch == feedbackMutationEpoch, let sessionItems {
            feedback = sessionItems
            feedbackStatus = .loaded
        }
    }

    private func isCurrent(_ api: WeijiAPIClient, _ epoch: Int) -> Bool {
        sessionEpoch == epoch && feedbackClient == ObjectIdentifier(api)
    }

    func canWriteFeedback(api: WeijiAPIClient?) -> Bool {
        guard let api else { return false }
        return feedbackLoaded && !feedbackWriting && feedbackClient == ObjectIdentifier(api)
    }

    func loadFeedback(api: WeijiAPIClient) async {
        let epoch = sessionEpoch, mutation = feedbackMutationEpoch
        guard isCurrent(api, epoch), !Task.isCancelled else { return }
        feedbackReadEpoch += 1
        let read = feedbackReadEpoch
        func isLatestRead() -> Bool {
            isCurrent(api, epoch) && read == feedbackReadEpoch && mutation == feedbackMutationEpoch && !Task.isCancelled
        }
        feedbackError = nil
        do {
            let response: FeedbackList = try await api.get(Self.feedbackPath)
            guard isLatestRead() else { return }
            let changed = Set(response.items.map(\.id)) != Set(feedback.map(\.id))
            feedback = response.items
            feedbackStatus = .loaded
            if changed { refreshRelated(api: api) }
        } catch {
            guard isLatestRead() else { return }
            if (error as? WeijiAPIError)?.status == 404 { feedbackStatus = .unavailable }
            else if !(error is CancellationError) { feedbackError = error.localizedDescription }
        }
    }

    func beginReaderVisit(_ visit: UUID) {
        guard readerVisit != visit else { return }
        readerVisit = visit
        readerNotice = nil
    }

    func endReaderVisit(_ visit: UUID) {
        guard readerVisit == visit else { return }
        readerVisit = nil
        readerNotice = nil
    }

    func feedbackNotice(for visit: UUID) -> FeedbackNotice? {
        readerVisit == visit ? readerNotice : nil
    }

    func dismissRelated(_ item: RelatedNotes.Item, focusNoteId: String, api: WeijiAPIClient, visit: UUID) async {
        await mutateFeedback(api: api, body: FeedbackWrite(kind: .note, target: item.id, focusNoteId: focusNoteId),
                             suggestion: WalkFeedbackUpgrade.suggest(for: item), visit: visit)
    }

    func upgradeFeedback(api: WeijiAPIClient, visit: UUID) async {
        guard let notice = feedbackNotice(for: visit), let upgrade = notice.upgrade, let id = notice.undoId else { return }
        await mutateFeedback(api: api, body: FeedbackWrite(kind: upgrade.kind, target: upgrade.target,
                             focusNoteId: notice.focusNoteId, replaceId: id), suggestion: upgrade, visit: visit)
    }

    func undoFeedback(api: WeijiAPIClient, visit: UUID) async {
        guard let id = feedbackNotice(for: visit)?.undoId else { return }
        await mutateFeedback(api: api, removeId: id, visit: visit)
    }

    func removeFeedback(_ id: String, api: WeijiAPIClient) async {
        await mutateFeedback(api: api, removeId: id)
    }

    func clearFeedback(api: WeijiAPIClient) async {
        guard !feedback.isEmpty else { return }
        await mutateFeedback(api: api)
    }

    private func mutateFeedback(api: WeijiAPIClient, body: FeedbackWrite? = nil, removeId: String? = nil,
                                suggestion: WalkFeedbackUpgrade? = nil, visit: UUID? = nil) async {
        guard canWriteFeedback(api: api), visit == nil || readerVisit == visit else { return }
        let epoch = sessionEpoch
        feedbackWriting = true
        if visit == nil { feedbackError = nil }
        else { readerNotice?.error = nil }
        pendingNoteId = body?.kind == .note ? body?.target : nil
        defer {
            if isCurrent(api, epoch) {
                pendingNoteId = nil
                feedbackWriting = false
            }
        }
        var alreadyRemoved = false
        do {
            if let body {
                let receipt: FeedbackReceipt = try await api.post(Self.feedbackPath, body)
                guard isCurrent(api, epoch) else { return }
                feedback.removeAll { $0.id == receipt.replacedId || $0.id == receipt.item.id }
                feedback.insert(receipt.item, at: 0)
                if let visit, readerVisit == visit {
                    let text = body.kind == .note
                        ? (receipt.created ? "已减少此类联想" : "已在漫步偏好中")
                        : (receipt.created ? "已屏蔽" : "已合并至既有") + " " + (suggestion?.display ?? receipt.item.label)
                    readerNotice = FeedbackNotice(text: text, undoId: receipt.created ? receipt.item.id : nil,
                        upgrade: receipt.created && body.kind == .note ? suggestion : nil, focusNoteId: body.focusNoteId)
                }
            } else {
                do {
                    let _: FeedbackDelete = try await api.delete(removeId.map { "\(Self.feedbackPath)/\($0)" } ?? Self.feedbackPath)
                } catch let failure as WeijiAPIError where removeId != nil && failure.status == 404 {
                    alreadyRemoved = true
                }
                guard isCurrent(api, epoch) else { return }
                feedback.removeAll { removeId == nil || $0.id == removeId }
                if let visit {
                    if readerVisit == visit { readerNotice = nil }
                } else if removeId == nil || readerNotice?.undoId == removeId {
                    readerNotice = nil
                }
            }
            feedbackMutationEpoch += 1
            feedbackStatus = .loaded
            refreshRelated(api: api)
            if alreadyRemoved {
                Task { if isCurrent(api, epoch) { await loadFeedback(api: api) } }
            }
        } catch is CancellationError {
        } catch {
            guard isCurrent(api, epoch) else { return }
            if let visit {
                guard readerVisit == visit else { return }
                var notice = readerNotice ?? FeedbackNotice()
                notice.error = error.localizedDescription
                readerNotice = notice
            } else {
                feedbackError = error.localizedDescription
            }
        }
    }

    private func refreshRelated(api: WeijiAPIClient) {
        history = []
        if let focus = requestedNoteID ?? rawResult?.focus.id { pivot(to: focus, api: api, force: true) }
    }
}
