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
                    .buttonStyle(.weijiSecondaryWide)
                    .accessibilityIdentifier("style-retry-load-button")
                }
                rulesSection
                anchorsSection
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.top, 18)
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
        let actionsLayout = dynamicType.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text("写作规则")
                    .font(.caption.weight(.medium))
                    .tracking(0.5)
                    .foregroundStyle(Theme.ink2)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                rangeMenu
            }
            .padding(.horizontal, 4)

            if style.scope.range == "custom" {
                actionsLayout {
                    dateButton(.start, day: style.scope.startDate)
                    dateButton(.end, day: style.scope.endDate)
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                WeijiHairline()
                Group {
                    if let status = style.status {
                        ProgressView(status)
                            .font(Theme.TypeScale.body)
                            .foregroundStyle(Theme.ink2)
                    } else if style.loading {
                        ProgressView("正在载入写作风格")
                    } else if !style.rules.isEmpty {
                        MarkdownBlockView(text: style.rules)
                    } else if style.loaded && !style.generating {
                        Text("暂无写作规则")
                            .font(Theme.TypeScale.body)
                            .foregroundStyle(Theme.ink2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 14)
                WeijiHairline()
            }

            actionsLayout {
                Button("编辑规则") { rules = style.rules; sheet = .rules }
                    .buttonStyle(.weijiSecondaryWide)
                    .disabled(!canEdit)
                    .accessibilityIdentifier("style-edit-button")

                Button(style.generating ? "停止提炼" : "提炼风格") {
                    guard let api else { return }
                    if style.generating { style.stopGeneration() }
                    else {
                        style.generate(api: api, options: store.options, codexMode: store.identity?.codexMode)
                    }
                }
                .buttonStyle(.weijiPrimaryWide)
                .disabled(api == nil || (!style.generating && (!canEdit || blocked)))
                .accessibilityIdentifier("style-generate-button")
            }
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
            HStack(spacing: 4) {
                Text(rangeTitle(style.scope.range))
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.medium))
                    .accessibilityHidden(true)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(Theme.ink2)
            .minTouchTarget()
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
        .buttonStyle(.weijiSecondaryWide)
        .disabled(busy)
        .accessibilityLabel(item.dateTitle)
        .accessibilityValue(day ?? "未设置")
    }

    private func dateSheet(_ item: Sheet) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    DatePicker(item.dateTitle, selection: $date, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                    HStack(spacing: 8) {
                        Button("取消") { sheet = nil }.buttonStyle(.weijiSecondaryWide)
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
                        .buttonStyle(.weijiPrimaryWide)
                    }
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
                VStack(alignment: .leading, spacing: 12) {
                    WeijiFieldBox {
                        TextField("写作规则", text: $rules, axis: .vertical)
                            .accessibilityIdentifier("style-rules-editor-field")
                            .lineLimit(6...)
                            .font(Theme.TypeScale.body)
                            .foregroundStyle(Theme.ink)
                            .onChange(of: rules) { _, value in
                                let clipped = clippedUTF16(value, to: WritingStyleStore.maxRules)
                                if clipped != value { rules = clipped }
                            }
                            .disabled(style.saving)
                    }
                    Text("\(rules.utf16.count)/\(WritingStyleStore.maxRules)")
                        .font(Theme.TypeScale.meta.monospacedDigit())
                        .foregroundStyle(Theme.ink2)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    InlineError(message: style.error)
                    HStack(spacing: 8) {
                        Button("取消") { sheet = nil }
                            .buttonStyle(.weijiSecondaryWide)
                            .disabled(style.saving)
                        Button("保存") {
                            guard let api, let task = style.saveRules(rules, api: api) else { return }
                            Task { if await task.value { sheet = nil } }
                        }
                        .buttonStyle(.weijiPrimaryWide)
                        .disabled(!canEdit || rules.utf16.count > WritingStyleStore.maxRules)
                    }
                }
                .padding(20)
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
        return VStack(alignment: .leading, spacing: 12) {
            WeijiSectionKicker("原句", trailing: "\(ids.count) / \(WritingStyleStore.maxAnchors)")

            if !ids.isEmpty {
                WeijiInsetGroup {
                    ForEach(Array(ids.enumerated()), id: \.element) { idx, id in
                        let excerpt = anchors.first { $0.id == id }?.excerpt
                            ?? store.notesById[id].flatMap { Note.extractOriginalWriting(from: $0) }
                            ?? style.suggestions.first { $0.id == id }?.excerpt
                        if idx > 0 { WeijiHairline(leadingInset: 14) }
                        HStack(alignment: .center, spacing: 10) {
                            Rectangle()
                                .fill(Theme.quoteBar)
                                .frame(width: 1.5)
                                .padding(.vertical, 4)
                                .accessibilityHidden(true)
                            Text(missing.contains(id) ? "原句已不可用" : excerpt ?? "原句不可用")
                                .font(Theme.TypeScale.body)
                                .foregroundStyle(missing.contains(id) ? Theme.ink2 : Theme.ink)
                                .lineSpacing(4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            IconAction(symbol: "xmark", label: "移除原句：\(excerpt ?? id)", id: "style-remove-anchor-\(id)") {
                                saveAnchors(ids.filter { $0 != id })
                            }
                            .disabled(!canEdit)
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, 4)
                        .padding(.vertical, 8)
                    }
                }
            }

            InlineError(message: style.anchorError)

            if let pending = style.pendingAnchorIDs, !style.saving {
                Text("原句选择尚未保存").font(Theme.TypeScale.meta).foregroundStyle(Theme.ink2)
                HStack(spacing: 8) {
                    Button("重试保存原句") { saveAnchors(pending) }
                        .buttonStyle(.weijiSecondaryWide).disabled(!canEdit)
                    Button("核对不可用原句") {
                        if let api { Task { await style.load(api: api) } }
                    }
                    .buttonStyle(.weijiSecondaryWide).disabled(busy || style.loading)
                }
            }

            if !missing.isEmpty {
                Button("移除不可用原句") {
                    if let api { style.removeMissingAnchors(api: api) }
                }
                .buttonStyle(.weijiSecondaryWide).disabled(!canEdit)
            }

            if ids.count < WritingStyleStore.maxAnchors {
                Button("添加原句") { sheet = .anchors }
                    .buttonStyle(.weijiSecondaryWide)
                    .disabled(!canEdit)
                    .accessibilityIdentifier("style-add-anchor-button")
                if !style.suggestedAnchorIDs.isEmpty {
                    Button("采纳推荐原句") {
                        if let api { style.applySuggestions(api: api) }
                    }
                    .buttonStyle(.weijiSecondaryWide)
                    .disabled(!canEdit)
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
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(results.prefix(displayCount).enumerated()), id: \.element.id) { idx, note in
                        if let text = Note.extractOriginalWriting(from: note) {
                            if idx > 0 { WeijiHairline(leadingInset: 20) }
                            Button {
                                onPick(note.id)
                                dismiss()
                            } label: {
                                Text(text)
                                    .font(Theme.TypeScale.body)
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(3)
                                    .lineSpacing(4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 12)
                                    .minTapHeight()
                            }
                            .buttonStyle(.weijiRow)
                            .onAppear {
                                if results.prefix(displayCount).last?.id == note.id { displayCount += 50 }
                            }
                        }
                    }
                }
            }
            .background(Theme.canvas)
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
        .tint(Theme.ink)
    }
}
