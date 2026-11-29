import Foundation
import Observation

@Observable @MainActor
final class InsightsStore {
    let writingStyle = WritingStyleStore()
    struct ReportRecipe: Decodable, Sendable {
        let lensId: String
        let scope: InsightScope
        let useProfile: Bool?
    }

    private struct RoutedReportResponse: Decodable, Sendable {
        let report: InsightReport
        let recipe: ReportRecipe?

        private enum CodingKeys: String, CodingKey { case report }

        init(from decoder: Decoder) throws {
            let payload = try decoder.container(keyedBy: CodingKeys.self).superDecoder(forKey: .report)
            report = try InsightReport(from: payload)
            recipe = try? ReportRecipe(from: payload)
        }
    }

    var scope = InsightScope()
    private(set) var lenses: [InsightLens] = []
    var lensId = "builtin:default"
    var useProfile = false
    private(set) var stats: InsightStats?
    private(set) var reports: [InsightReport] = []
    private(set) var running = false
    private(set) var runningLensName: String?
    private(set) var liveReport: InsightReport?
    private(set) var liveReportText = ""
    private(set) var liveReportError: String?
    private(set) var loadingReport = false
    private(set) var viewedReport: InsightReport?
    private(set) var viewedReportRecipe: ReportRecipe?
    private(set) var viewedReportText = ""
    private(set) var viewedReportError: String?
    private(set) var deletingReport = false
    private(set) var error: String?

    private(set) var profile: Profile?
    private(set) var profileText = ""
    private(set) var generatingProfile = false
    private(set) var savingProfile = false
    private(set) var profileError: String?
    @ObservationIgnored private var profileSaveError: Error?
    @ObservationIgnored private var profileSaveTask: Task<Bool, Never>?
    @ObservationIgnored private var profileTask: Task<Void, Never>?
    @ObservationIgnored private var profileGeneration = 0
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var runGeneration = 0
    @ObservationIgnored private var viewReportTask: Task<Void, Never>?
    @ObservationIgnored private var viewReportGeneration = 0
    private(set) var viewedReportID: String?
    @ObservationIgnored private var reportsGeneration = 0
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var previewGeneration = 0
    @ObservationIgnored private var contextGeneration = 0

    var selectedLens: InsightLens? { lenses.first { $0.id == lensId } }

    func prepareRecipe(_ lens: InsightLens, api: WeijiAPIClient?) {
        lensId = lens.id
        let suggested = lens.suggestedRange ?? "7d"
        var next = scope
        next.range = ["7d", "week", "month", "all"].contains(suggested) ? suggested : "7d"
        next.startDate = nil
        next.endDate = nil
        next.tags = []
        scope = next
        if let api { preview(api: api) }
    }

    func applyCustomDateRange(start: String, end: String, api: WeijiAPIClient?) {
        var next = scope
        next.range = "custom"
        next.startDate = start
        next.endDate = max(start, end)
        scope = next
        if let api { preview(api: api) }
    }

    static func filteredLenses(_ lenses: [InsightLens], category: String?) -> [InsightLens] {
        guard let category else { return lenses }
        return lenses.filter { category == "我的" ? !$0.builtin : $0.category == category }
    }

    static func resolvedCategory(_ selected: String?, for lenses: [InsightLens]) -> String? {
        if selected == "我的", !lenses.contains(where: { !$0.builtin }) { return nil }
        return selected
    }

    func reset() {
        writingStyle.reset()
        contextGeneration += 1
        previewGeneration += 1
        profileGeneration += 1
        previewTask?.cancel()
        profileTask?.cancel()
        profileSaveTask?.cancel()
        profileSaveTask = nil
        profileSaveError = nil
        savingProfile = false
        generatingProfile = false
        profile = nil
        profileText = ""
        profileError = nil
        stopReport()
        deletingReport = false
        runningLensName = nil
        liveReport = nil
        liveReportText = ""
        liveReportError = nil
        clearViewedReport()
        error = nil
        scope = InsightScope()
        lensId = "builtin:default"
        useProfile = false
        lenses = []
        reports = []
        stats = nil
    }

    func loadLibrary(api: WeijiAPIClient) async {
        let stamp = contextGeneration
        let reportsStamp = reportsGeneration
        do {
            async let available: LensList = api.get("/api/insights/lenses")
            async let recent: ReportList = api.get("/api/insights/reports")
            let (lenses, reports) = try await (available, recent)
            guard stamp == contextGeneration, !Task.isCancelled else { return }
            self.lenses = lenses.lenses
            if !lenses.lenses.contains(where: { $0.id == lensId }) { lensId = lenses.lenses.first?.id ?? "builtin:default" }
            if reportsStamp == reportsGeneration { self.reports = reports.reports }
        } catch is CancellationError {
        } catch {
            if stamp == contextGeneration { self.error = error.localizedDescription }
        }
    }

    func preview(api: WeijiAPIClient) {
        previewTask?.cancel()
        previewGeneration += 1
        let stamp = previewGeneration
        let scope = self.scope
        stats = nil
        error = nil
        previewTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(150))
                let current: InsightStats = try await api.post("/api/insights/preview", ["scope": .scope(scope)] as [String: JSONValue])
                if stamp == previewGeneration, !Task.isCancelled { stats = current }
            } catch is CancellationError {
            } catch {
                if stamp == previewGeneration { self.error = error.localizedDescription }
            }
        }
    }

    func saveLens(_ input: LensEdit, api: WeijiAPIClient) async throws {
        let stamp = contextGeneration
        let response: LensResponse = try await api.post("/api/insights/lenses", input)
        guard stamp == contextGeneration, !Task.isCancelled else { throw CancellationError() }
        lenses.removeAll { $0.id == response.lens.id }
        lenses.append(response.lens)
        lensId = response.lens.id
    }

    func deleteLens(_ id: String, api: WeijiAPIClient) async throws {
        let stamp = contextGeneration
        let _: DeletedResponse = try await api.delete("/api/insights/lenses/\(id)")
        guard stamp == contextGeneration, !Task.isCancelled else { throw CancellationError() }
        lenses.removeAll { $0.id == id }
        if lensId == id { lensId = "builtin:default" }
    }

    func stopReport() {
        runGeneration += 1
        runTask?.cancel()
        runTask = nil
        running = false
    }

    func run(api: WeijiAPIClient, options: AIOptions) {
        guard !running else { return }
        runGeneration += 1
        let stamp = runGeneration
        liveReport = nil
        liveReportText = ""
        liveReportError = nil
        runningLensName = selectedLens?.name
        running = true
        let useProfile = self.useProfile
        var fields = options.fields
        fields["scope"] = .scope(scope)
        fields["lensId"] = .string(lensId)
        fields["useProfile"] = .bool(useProfile)
        fields["clientRequestId"] = .string(UUID().uuidString.lowercased())
        runTask = Task {
            defer { if stamp == runGeneration { running = false } }
            do {
                if useProfile { try await awaitProfileSave() }
                let result: ReportResponse = try await api.stream("/api/insights/run", fields) { [weak self] frame in
                    await self?.receiveReport(frame, generation: stamp)
                }
                guard stamp == runGeneration, !Task.isCancelled else { return }
                liveReport = result.report
                liveReportText = result.report.content ?? ""
                reportsGeneration += 1
                reports.removeAll { $0.id == result.report.id }
                reports.insert(result.report, at: 0)
            } catch is CancellationError {
            } catch {
                if stamp == runGeneration { liveReportError = error.localizedDescription }
            }
        }
    }

    private func receiveReport(_ frame: SSEParser.Frame, generation stamp: Int) {
        guard stamp == runGeneration, frame.event == "delta",
              let delta = try? JSONDecoder().decode(StreamDelta.self, from: Data(frame.data.utf8)) else { return }
        liveReportText += delta.text
    }

    private func clearViewedReport() {
        viewReportGeneration += 1
        viewReportTask?.cancel()
        viewReportTask = nil
        viewedReportID = nil
        loadingReport = false
        viewedReport = nil
        viewedReportRecipe = nil
        viewedReportText = ""
        viewedReportError = nil
    }

    func openReport(_ summary: InsightReport, api: WeijiAPIClient) {
        clearViewedReport()
        let stamp = viewReportGeneration
        viewedReportID = summary.id
        loadingReport = true
        viewReportTask = Task {
            defer { if stamp == viewReportGeneration { loadingReport = false } }
            do {
                let response: RoutedReportResponse = try await api.get("/api/insights/reports/\(summary.id)")
                guard stamp == viewReportGeneration, !Task.isCancelled else { return }
                viewedReport = response.report
                viewedReportRecipe = response.recipe
                viewedReportText = response.report.content ?? ""
            } catch is CancellationError {
            } catch {
                if stamp == viewReportGeneration { viewedReportError = error.localizedDescription }
            }
        }
    }

    func deleteReport(_ id: String, api: WeijiAPIClient) async -> Bool {
        guard !deletingReport else { return false }
        let context = contextGeneration
        deletingReport = true
        if liveReport?.id == id { liveReportError = nil }
        if viewedReportID == id { viewedReportError = nil }
        defer { if context == contextGeneration { deletingReport = false } }
        do {
            let _: DeletedResponse = try await api.delete("/api/insights/reports/\(id)")
            guard context == contextGeneration, !Task.isCancelled else { return false }
            reportsGeneration += 1
            reports.removeAll { $0.id == id }
            if liveReport?.id == id {
                liveReport = nil
                liveReportText = ""
                liveReportError = nil
            }
            if viewedReportID == id { clearViewedReport() }
            return true
        } catch is CancellationError {
        } catch {
            if context == contextGeneration {
                if liveReport?.id == id { liveReportError = error.localizedDescription }
                if viewedReportID == id { viewedReportError = error.localizedDescription }
            }
        }
        return false
    }

    func loadProfile(api: WeijiAPIClient) async {
        guard !generatingProfile, !savingProfile else { return }
        let stamp = profileGeneration
        do {
            let response: ProfileResponse = try await api.get("/api/ai/profile")
            guard stamp == profileGeneration, !Task.isCancelled else { return }
            profile = response.profile
            profileText = response.profile?.content ?? ""
        } catch is CancellationError {
        } catch {
            if stamp == profileGeneration { profileError = error.localizedDescription }
        }
    }

    @discardableResult
    func saveProfile(_ input: ProfileEdit, api: WeijiAPIClient) -> Task<Bool, Never>? {
        guard !savingProfile, !generatingProfile else { return nil }
        profileGeneration += 1
        let stamp = profileGeneration
        savingProfile = true
        profileError = nil
        profileSaveError = nil
        let task = Task {
            defer { if stamp == profileGeneration { savingProfile = false } }
            do {
                let response: ProfileResponse = try await api.post("/api/ai/profile", input)
                guard stamp == profileGeneration, !Task.isCancelled else { return false }
                profile = response.profile
                profileText = response.profile?.content ?? ""
                return true
            } catch is CancellationError {
                return false
            } catch {
                if stamp == profileGeneration {
                    profileSaveError = error
                    profileError = error.localizedDescription
                }
                return false
            }
        }
        profileSaveTask = task
        return task
    }

    func awaitProfileSave() async throws {
        if let task = profileSaveTask { _ = await task.value }
        try Task.checkCancellation()
        if profileSaveError != nil {
            throw WeijiAPIError(status: 0, message: "个人画像保存失败。请重新保存画像后再发送。")
        }
    }

    func stopProfile() {
        guard generatingProfile else { return }
        profileGeneration += 1
        profileTask?.cancel()
        generatingProfile = false
        profileText = profile?.content ?? ""
    }

    func generateProfile(api: WeijiAPIClient, options: AIOptions) {
        guard !savingProfile, !generatingProfile else { return }
        profileGeneration += 1
        let stamp = profileGeneration
        generatingProfile = true
        profileText = ""
        profileError = nil
        profileTask = Task {
            defer { if stamp == profileGeneration { generatingProfile = false } }
            do {
                let response: ProfileResponse = try await api.stream("/api/ai/profile/generate", options.fields) { [weak self] frame in
                    await self?.receiveProfile(frame, generation: stamp)
                }
                guard stamp == profileGeneration, !Task.isCancelled else { return }
                profile = response.profile
                profileText = response.profile?.content ?? ""
                profileSaveError = nil
            } catch is CancellationError {
            } catch {
                if stamp == profileGeneration {
                    profileText = profile?.content ?? ""
                    profileError = error.localizedDescription
                }
            }
        }
    }

    private func receiveProfile(_ frame: SSEParser.Frame, generation stamp: Int) {
        guard stamp == profileGeneration, frame.event == "delta",
              let delta = try? JSONDecoder().decode(StreamDelta.self, from: Data(frame.data.utf8)) else { return }
        profileText += delta.text
    }
}
