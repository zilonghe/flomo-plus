import Foundation
import SwiftUI

struct WritingStyleWorkspaceView: View {
    private enum Sheet: String, Identifiable {
        case rules, anchors, start, end
        var id: Self { self }
        var dateTitle: String { self == .start ? "起始日期" : "结束日期" }
    }

    let store: AppStore
    let accountAPI: WeijiAPIClient?
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var sheet: Sheet?
    @State private var rules = ""
    @State private var topic = ""
    @State private var date = Date.now

    private var style: WritingStyleStore { store.insights.writingStyle }
    private var blocked: Bool { WritingStyleStore.blocksGeneration(store.options, codexMode: store.identity?.codexMode) }
    private var api: WeijiAPIClient? { store.api === accountAPI ? accountAPI : nil }
    private var busy: Bool { style.busy || api == nil }
    private var canEdit: Bool { style.loaded && !busy }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                InlineError(message: style.loadError ?? style.error ?? (blocked ? WritingStyleStore.relayMessage : nil))
                if !style.loading && !busy && style.loadError != nil {
                    Button("重新加载") {
                        Task { if let api { await style.load(api: api) } }
                    }
                    .buttonStyle(.weijiSecondary)
                    .accessibilityIdentifier("style-retry-load-button")
                }
                rulesSection
                anchorsSection
                blindTestSection
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(Theme.canvas)
        .tint(Theme.inverseBg)
        .task {
            if let api { await style.load(api: api) }
        }
        .sheet(item: $sheet) { item in
            Group {
                switch item {
                case .rules: rulesSheet
                case .anchors: WritingStyleAnchorPickerSheet(store: store, ids: style.anchorIDs, onPick: addAnchor)
                case .start, .end: dateSheet(item)
                }
            }
            .presentationDetents([.medium, .large])
            .tint(Theme.inverseBg)
        }
    }

    private var rulesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            let layout = dynamicType.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                rangeMenu
                Button(style.generating ? "停止提炼" : "提炼风格") {
                    guard let api else { return }
                    if style.generating { style.stopGeneration() }
                    else {
                        style.generate(api: api, options: store.options, codexMode: store.identity?.codexMode)
                    }
                }
                .buttonStyle(.weijiPrimary)
                .disabled(api == nil || (!style.generating && (!canEdit || blocked)))
                .accessibilityIdentifier("style-generate-button")
            }
            if style.scope.range == "custom" {
                layout {
                    dateButton(.start, day: style.scope.startDate)
                    dateButton(.end, day: style.scope.endDate)
                }
            }
            SectionLabel("写作规则")
            if let status = style.status {
                ProgressView(status).font(Theme.TypeScale.body).foregroundStyle(Theme.ink2)
            } else if style.loading {
                ProgressView("正在载入写作风格")
            }
            if !style.rules.isEmpty {
                MarkdownBlockView(text: style.rules)
            } else if style.loaded && !style.generating && !style.loading {
                Text("暂无写作规则").font(Theme.TypeScale.body).foregroundStyle(Theme.ink2)
            }
            Button("编辑规则") { rules = style.rules; sheet = .rules }
                .buttonStyle(.weijiSecondary)
                .disabled(!canEdit)
                .accessibilityIdentifier("style-edit-button")
        }
    }

    private static let ranges = ["all", "7d", "week", "month", "custom"]
    private func rangeTitle(_ range: String) -> String {
        switch range {
        case "7d": "近 7 天"
        case "week": "本周"
        case "month": "本月"
        case "custom": "自定义日期"
        default: "全部笔记"
        }
    }

    private var rangeMenu: some View {
        Menu {
            Picker("提炼范围", selection: Binding(get: { style.scope.range }, set: selectRange)) {
                ForEach(Self.ranges, id: \.self) { range in Text(rangeTitle(range)).tag(range) }
            }
        } label: {
            Label(rangeTitle(style.scope.range), systemImage: "chevron.down")
                .foregroundStyle(Theme.ink).padding(.horizontal, 12).minTouchTarget()
        }
        .accessibilityLabel("提炼范围")
        .accessibilityValue(rangeTitle(style.scope.range))
        .disabled(busy)
    }

    private func selectRange(_ range: String) {
        style.scope.range = range
        let today = Self.dayFormatter.string(from: .now)
        style.scope.startDate = range == "custom" ? today : nil
        style.scope.endDate = range == "custom" ? today : nil
    }

    private func dateButton(_ item: Sheet, day: String?) -> some View {
        Button {
            date = day.flatMap { Self.dayFormatter.date(from: $0) } ?? .now
            sheet = item
        } label: {
            Text(day ?? item.dateTitle)
        }
        .buttonStyle(.weijiSecondary)
        .disabled(busy)
        .accessibilityLabel(item.dateTitle)
        .accessibilityValue(day ?? "未设置")
    }

    private func dateSheet(_ item: Sheet) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    DatePicker(item.dateTitle, selection: $date, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                    Button("完成") {
                        guard api != nil else { return }
                        let day = Self.dayFormatter.string(from: date)
                        if item == .start {
                            style.scope.startDate = day
                            style.scope.endDate = max(day, style.scope.endDate ?? day)
                        } else {
                            style.scope.endDate = day
                            style.scope.startDate = min(day, style.scope.startDate ?? day)
                        }
                        sheet = nil
                    }
                    .buttonStyle(.weijiPrimary)
                    Button("取消") { sheet = nil }.buttonStyle(.weijiSecondary)
                }
                .padding(.horizontal, 16)
            }
            .weijiSheetBackground()
            .navigationTitle(item.dateTitle)
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var rulesSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("写作规则", text: $rules, axis: .vertical)
                        .accessibilityIdentifier("style-rules-editor-field")
                        .lineLimit(5...)
                        .font(Theme.TypeScale.body)
                        .foregroundStyle(Theme.ink)
                        .onChange(of: rules) { _, value in
                            let clipped = clippedUTF16(value, to: WritingStyleStore.maxRules)
                            if clipped != value { rules = clipped }
                        }
                        .disabled(style.saving)
                    Text("\(rules.utf16.count)/\(WritingStyleStore.maxRules)")
                        .font(Theme.TypeScale.meta.monospacedDigit()).foregroundStyle(Theme.ink2)
                    InlineError(message: style.error)
                    Button("保存") {
                        guard let api, let task = style.saveRules(rules, api: api) else { return }
                        Task { if await task.value { sheet = nil } }
                    }
                    .buttonStyle(.weijiPrimary)
                    .disabled(!canEdit || rules.utf16.count > WritingStyleStore.maxRules)
                    Button("取消") { sheet = nil }
                        .buttonStyle(.weijiSecondary)
                        .disabled(style.saving)
                }
                .padding(16)
            }
            .weijiSheetBackground()
            .navigationTitle("编辑规则")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled(style.saving)
    }

    private var anchorsSection: some View {
        let ids = style.anchorIDs
        let anchors = style.style?.anchors ?? []
        let missing = style.missingAnchorIDs
        return VStack(alignment: .leading, spacing: 8) {
            SectionLabel("原句 · \(ids.count)/\(WritingStyleStore.maxAnchors)")
            ForEach(ids, id: \.self) { id in
                let excerpt = anchors.first { $0.id == id }?.excerpt
                    ?? store.notesById[id].flatMap { Note.extractOriginalWriting(from: $0) }
                    ?? style.suggestions.first { $0.id == id }?.excerpt
                HStack(spacing: 8) {
                    Text(missing.contains(id) ? "原句已不可用" : excerpt ?? "原句不可用")
                        .font(Theme.TypeScale.body).foregroundStyle(Theme.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    IconAction(symbol: "minus.circle", label: "移除原句：\(excerpt ?? id)", id: "style-remove-anchor-\(id)") {
                        saveAnchors(ids.filter { $0 != id })
                    }
                    .disabled(!canEdit)
                }
            }
            InlineError(message: style.anchorError)
            if let pending = style.pendingAnchorIDs, !style.saving {
                Text("原句选择尚未保存").font(Theme.TypeScale.meta).foregroundStyle(Theme.ink2)
                Button("重试保存原句") { saveAnchors(pending) }
                    .buttonStyle(.weijiSecondary).disabled(!canEdit)
                Button("核对不可用原句") {
                    if let api { Task { await style.load(api: api) } }
                }
                .buttonStyle(.weijiSecondary).disabled(busy || style.loading)
            }
            if !missing.isEmpty {
                Button("移除不可用原句") {
                    if let api { style.removeMissingAnchors(api: api) }
                }
                    .buttonStyle(.weijiSecondary).disabled(!canEdit)
            }
            if ids.count < WritingStyleStore.maxAnchors {
                Button("添加原句") { sheet = .anchors }
                    .buttonStyle(.weijiSecondary).disabled(!canEdit)
                    .accessibilityIdentifier("style-add-anchor-button")
                if !style.suggestedAnchorIDs.isEmpty {
                    Button("采纳推荐原句") {
                        if let api { style.applySuggestions(api: api) }
                    }
                    .buttonStyle(.weijiSecondary).disabled(!canEdit)
                }
            }
        }
    }

    private func addAnchor(_ id: String) {
        if let api { style.addAnchor(id, api: api) }
    }

    private func saveAnchors(_ ids: [String]) {
        if let api { style.saveAnchors(ids, api: api) }
    }

    private var blindTestSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("盲测")
            TextField("主题（选填）", text: $topic, axis: .vertical)
                .font(Theme.TypeScale.body).foregroundStyle(Theme.ink)
                .padding(.horizontal, 10).minTapHeight()
                .background(Theme.subtle, in: .rect(cornerRadius: 10))
                .onChange(of: topic) { _, value in
                    let clipped = clippedUTF16(value, to: WritingStyleStore.maxTopic)
                    if clipped != value { topic = clipped }
                }
                .disabled(style.testing)
            Button(style.testing ? "停止盲测" : "开始盲测") {
                guard let api else { return }
                if style.testing { style.stopTest() }
                else {
                    style.runTest(api: api, options: store.options, codexMode: store.identity?.codexMode, topic: topic)
                }
            }
            .buttonStyle(.weijiPrimary)
            .disabled(api == nil || (!style.testing && (busy || blocked || style.style?.ready != true)))
            .accessibilityIdentifier("style-blind-test-button")
            InlineError(message: style.testError)
            if let result = style.testResult {
                SectionLabel(result.source.kind == "topic" ? "主题" : "留出笔记")
                Text(result.source.text).font(Theme.TypeScale.body).foregroundStyle(Theme.ink2)
                ForEach(result.candidates, id: \.slot) { candidate in
                    SectionLabel(style.candidateTitle(candidate))
                    MarkdownBlockView(text: candidate.text)
                }
                if let vote = style.vote {
                    Text(vote == "tie" ? "已选：差不多" : "已选：版本 \(vote)")
                        .font(Theme.TypeScale.meta).foregroundStyle(Theme.ink2)
                } else {
                    let layout = dynamicType.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                        : AnyLayout(HStackLayout(spacing: 6))
                    layout {
                        Button("选 A") { style.submitVote("A") }.buttonStyle(.weijiSecondary)
                        Button("选 B") { style.submitVote("B") }.buttonStyle(.weijiSecondary)
                        Button("差不多") { style.submitVote("tie") }.buttonStyle(.weijiSecondary)
                    }
                }
            }
        }
    }

    private static var dayFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = Calendar.current.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }
}

private struct WritingStyleAnchorPickerSheet: View {
    let store: AppStore
    let ids: [String]
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [Note] = []
    @State private var displayCount = 50

    var body: some View {
        NavigationStack {
            List(results.prefix(displayCount)) { note in
                if let text = Note.extractOriginalWriting(from: note) {
                    Button {
                        onPick(note.id)
                        dismiss()
                    } label: {
                        Text(text).font(Theme.TypeScale.body).foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .minTapHeight()
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Theme.paper)
                    .onAppear {
                        if results.prefix(displayCount).last?.id == note.id { displayCount += 50 }
                    }
                }
            }
            .weijiSheetBackground()
            .searchable(text: $query, prompt: "搜索原创笔记")
            .navigationTitle("添加原句 · \(ids.count)/\(WritingStyleStore.maxAnchors)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("取消").foregroundStyle(Theme.ink).minTouchTarget() }
                        .buttonStyle(.plain)
                }
            }
            .task(id: query) {
                let index = store.index
                let text = query
                let selected = Set(ids)
                let found = await Task.detached {
                    index.search(text).filter { !selected.contains($0.id) && Note.extractOriginalWriting(from: $0) != nil }
                }.value
                guard !Task.isCancelled else { return }
                results = found
                displayCount = 50
            }
        }
    }
}
