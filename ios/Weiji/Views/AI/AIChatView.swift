import SwiftUI

struct AIChatView: View {
    let store: AppStore
    @Binding var showSessions: Bool
    @State private var showPins = false
    @State private var openSettingsAfterModels = false
    @State private var showModels = false
    @State private var modelOverride: ModelChoice?
    @State private var pickedModel: ModelChoice?
    @State private var showLens = false
    @State private var lensPrompt: String?
    @State private var editedLens: InsightLens?
    @State private var showAllLenses = false
    @State private var ranges: [String: String] = [:]
    @State private var rerunAfterModels = false
    @State private var confirmReportDelete = false
    @State private var sendFeedback = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var writing: Bool

    static func pinChipTitle(for note: Note?) -> String {
        let text = note?.body.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
        if !text.isEmpty { return String(text.prefix(24)) }
        if let book = note?.reading?.bookTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !book.isEmpty { return book }
        return "引用笔记"
    }

    static func displayedTurns(session: ChatSession?, loadingSession: Bool, sourceNoteId: String?,
                               notesById: [String: Note]) -> [Turn]? {
        if let turns = session?.turns, !turns.isEmpty { return turns }
        if session == nil, !loadingSession, let sourceNoteId,
           let turns = notesById[sourceNoteId]?.turns, !turns.isEmpty { return turns }
        return session?.turns
    }

    private var insights: InsightsStore { store.insights }

    private var defaultChoice: ModelChoice {
        .init(model: store.options.model, effort: store.options.reasoningEffort)
    }

    private var requestOptions: AIOptions {
        var options = store.options
        if let modelOverride {
            options.model = modelOverride.model
            options.reasoningEffort = modelOverride.effort
        }
        return options
    }

    private var reportBusy: Bool {
        switch store.reportRoute {
        case .live: insights.running
        case .history: insights.loadingReport
        case nil: false
        }
    }

    var body: some View {
        @Bindable var chat = store.chat
        let turns = Self.displayedTurns(session: chat.session, loadingSession: chat.loadingSession,
                                       sourceNoteId: chat.sourceNoteId, notesById: store.notesById)
        let hasConversation = store.reportRoute != nil || chat.session != nil || !(turns?.isEmpty ?? true)
            || !chat.pendingQuestion.isEmpty || chat.loadingSession
        NavigationStack {
            VStack(spacing: 0) {
                header(hasConversation: hasConversation)
                    .overlay(alignment: .bottom) {
                        if hasConversation || chat.sending { WeijiHairline() }
                    }
                if !chat.pins.isEmpty { pins(chat) }
                if hasConversation || chat.sending {
                    messages(chat, turns: turns)
                } else {
                    emptyState(chat)
                }
                InlineError(message: chat.error).padding(.horizontal, 20)
                composer(chat)
            }
            .background(Theme.canvas.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
        }
        .task(id: store.tab) {
            if store.tab == .ai, let api = store.api { await insights.loadLibrary(api: api) }
        }
        .task(id: store.presentedReport?.id) { store.prepareReportFollowUp() }
        .onChange(of: store.chatRouteVersion) {
            if store.reportRoute != .live { modelOverride = nil }
            nearBottom = true
        }
        .onChange(of: store.options.provider) { modelOverride = nil }
        .onChange(of: store.tab) { _, tab in if tab != .ai { writing = false } }
        .sheet(isPresented: $showPins) { PinPickerSheet(store: store) }
        .sheet(isPresented: $showLens) { CustomLensSheet(store: store, lens: editedLens, prompt: lensPrompt) }
        .sheet(isPresented: $showModels, onDismiss: finishModelPicker) {
            ModelPickerSheet(store: store, choice: modelOverride ?? defaultChoice, onSelect: { pickedModel = $0 }) {
                openSettingsAfterModels = true
                showModels = false
            }
            .presentationDetents([.medium, .large])
        }
        .confirmationDialog("删除这份报告？", isPresented: $confirmReportDelete, titleVisibility: .visible) {
            Button("删除报告", role: .destructive) {
                guard let api = store.api, let report = store.presentedReport else { return }
                Task {
                    if await insights.deleteReport(report.id, api: api) { store.requestNewChat() }
                }
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: sendFeedback)
    }

    private func header(hasConversation: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                historyButton.fixedSize()
                Spacer(minLength: 0)
                SpaceSwitcher(store: store)
                Spacer(minLength: 0)
                headerActions(hasConversation: hasConversation, compact: false)
            }
            HStack(spacing: 2) {
                historyButton
                Spacer(minLength: 0)
                SpaceSwitcher(store: store)
                Spacer(minLength: 0)
                headerActions(hasConversation: hasConversation, compact: true)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 50)
    }

    private var historyButton: some View {
        Button {
            writing = false
            showSessions = true
        } label: {
            ViewThatFits(in: .horizontal) {
                Text("历史").fixedSize()
                Image(systemName: "clock.arrow.circlepath")
            }
            .font(.subheadline).foregroundStyle(Theme.ink2).minTouchTarget()
        }
        .buttonStyle(.plain)
        .disabled(store.api == nil)
        .accessibilityLabel("历史")
        .accessibilityIdentifier("ai-sessions-button")
    }

    private func headerActions(hasConversation: Bool, compact: Bool) -> some View {
        HStack(spacing: 2) {
            if hasConversation {
                Button { store.requestNewChat() } label: {
                    Group {
                        if compact { Image(systemName: "square.and.pencil") }
                        else { Text("新对话").fixedSize() }
                    }
                    .font(.subheadline).foregroundStyle(Theme.ink).minTouchTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("新对话")
                .accessibilityIdentifier("ai-new-button")
            }
            Menu {
                Button("切换模型与思考深度") { showModels = true }.disabled(store.api == nil)
                if modelOverride != nil { Button("使用默认模型") { modelOverride = nil } }
                Button("新建自定义视角") { openLensEditor() }.disabled(store.api == nil)
                Button("AI 设置") { store.openSettings(.ai) }
                    .accessibilityIdentifier("ai-settings-button")
                if let report = store.presentedReport {
                    Button("复制 Markdown") { UIPasteboard.general.string = report.content }
                    Button("换模型重跑") {
                        rerunAfterModels = true
                        showModels = true
                    }
                    .disabled(!store.canRerunReport || insights.running || store.chat.sending)
                    Button("删除报告", role: .destructive) { confirmReportDelete = true }
                        .disabled(insights.deletingReport || store.chat.sending)
                }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(Theme.ink).minTouchTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("更多操作")
        }
        .fixedSize()
    }

    private func finishModelPicker() {
        defer {
            rerunAfterModels = false
            pickedModel = nil
            openSettingsAfterModels = false
        }
        if openSettingsAfterModels { store.openSettings(.ai); return }
        guard let pickedModel else { return }
        modelOverride = pickedModel == defaultChoice ? nil : pickedModel
        if rerunAfterModels { store.requestRerunReport(options: requestOptions) }
    }

    private func pins(_ chat: AIChatStore) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(chat.pins, id: \.self) { id in
                    Button { openNote(id) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "pin")
                                .font(.caption2)
                                .foregroundStyle(Theme.ink2)
                                .accessibilityHidden(true)
                            Text(Self.pinChipTitle(for: store.notesById[id]))
                                .font(.footnote)
                                .foregroundStyle(Theme.ink)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: 32)
                        .background(Theme.paper, in: .rect(cornerRadius: Theme.Radius.inner))
                        .overlay {
                            RoundedRectangle(cornerRadius: Theme.Radius.inner)
                                .strokeBorder(Theme.hairline, lineWidth: 0.5)
                        }
                        .minTouchTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ai-pin-chip-" + id)
                    .contextMenu { Button("移除引用", role: .destructive) { chat.togglePin(id) } }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("ai-pin-chip-list")
    }

    private func composer(_ chat: AIChatStore) -> some View {
        @Bindable var chat = chat
        let reportReady = store.reportRoute == nil || (store.presentedReport != nil
            && (chat.insight != nil || chat.session != nil))
        let canSend = store.api != nil && !chat.loadingSession && !reportBusy && reportReady
            && !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            if let modelOverride {
                let name = store.gatewayModelMeta.first { $0.id == modelOverride.model }?.label
                    ?? (modelOverride.model.isEmpty ? "网关默认" : modelOverride.model)
                HStack(spacing: 5) {
                    Image(systemName: "cpu")
                        .font(.caption2)
                        .accessibilityHidden(true)
                    Text("本次模型：\(name) · \(effortLabel(modelOverride.effort))")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.ink2)
                .padding(.horizontal, 4)
            }

            HStack(alignment: .bottom, spacing: 4) {
                Button { showPins = true } label: {
                    Image(systemName: "at")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.ink2)
                        .minTouchTarget()
                }
                .buttonStyle(.plain)
                .disabled(chat.loadingSession || reportBusy || store.api == nil)
                .accessibilityLabel("引用笔记")
                .accessibilityIdentifier("ai-pin-picker-button")

                TextField(store.presentedReport == nil ? "问问你的笔记…" : "继续追问…", text: $chat.draft, axis: .vertical)
                    .id(chat.composerResetCount)
                    .font(.subheadline)
                    .lineLimit(1...5)
                    .foregroundStyle(Theme.ink)
                    .focused($writing)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .disabled(reportBusy || !reportReady)
                    .accessibilityIdentifier("ai-input-field")

                if chat.sending || (store.reportRoute == .live && insights.running) {
                    composerButton(symbol: "stop.fill", label: "停止", id: "ai-stop-button", enabled: true) {
                        sendFeedback += 1
                        if chat.sending { chat.stop() } else { insights.stopReport() }
                    }
                } else {
                    composerButton(symbol: "arrow.up", label: "发送", id: "ai-send-button", enabled: canSend) {
                        guard let api = store.api else { return }
                        sendFeedback += 1
                        chat.send(api: api, options: requestOptions, profile: insights)
                        writing = false
                    }
                }
            }
            .padding(.horizontal, 4)
            .background(Theme.paper, in: .rect(cornerRadius: Theme.Radius.group))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.group)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func composerButton(symbol: String, label: String, id: String, enabled: Bool,
                                action: @escaping () -> Void) -> some View {
        let isStop = symbol == "stop.fill"
        return Button(action: action) {
            Image(systemName: symbol).font(.subheadline.weight(.bold))
                .foregroundStyle(isStop ? Theme.inverseText : .white)
                .frame(width: 32, height: 32)
                .background(
                    (isStop ? Theme.inverseBg : Theme.accent).opacity(enabled ? 1 : 0.35),
                    in: .rect(cornerRadius: Theme.Radius.control)
                )
                .minTouchTarget()
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    @State private var nearBottom = true

    private func messages(_ chat: AIChatStore, turns: [Turn]?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    reportMessage
                    if let turns {
                        ForEach(Array(turns.enumerated()), id: \.offset) { index, turn in
                            if turn.role == "user" { question(turn.text, insight: index == 0 && chat.session?.origin == "insight") }
                            else {
                                if let steps = turn.steps, !steps.isEmpty {
                                    StepsTimelineView(steps: steps, openNote: openNote)
                                }
                                reply(turn.text, citations: turn.citations ?? [])
                            }
                        }
                    } else if chat.pendingQuestion.isEmpty && chat.loadingSession {
                        ProgressView().frame(maxWidth: .infinity).padding(24)
                    }
                    if !chat.pendingQuestion.isEmpty { question(chat.pendingQuestion, insight: false) }
                    if chat.sending && !chat.pendingQuestion.isEmpty {
                        StepsTimelineView(steps: chat.liveSteps, reasoning: chat.liveReasoning,
                                          running: true, status: chat.status, openNote: openNote)
                    }
                    if !chat.streamedText.isEmpty { reply(chat.streamedText, citations: chat.liveCitations) }
                    Color.clear.frame(height: 1).id("chat-bottom").accessibilityHidden(true)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(store.reportRoute == nil ? .bottom : .top, for: .alignment)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY < 100
            } action: { _, new in nearBottom = new }
            .onChange(of: insights.liveReportText) { _, _ in
                if nearBottom && store.reportRoute == .live { proxy.scrollTo("chat-bottom", anchor: .bottom) }
            }
            .onChange(of: chat.pendingQuestion) { _, new in
                if !new.isEmpty { proxy.scrollTo("chat-bottom", anchor: .bottom) }
            }
            .onChange(of: chat.streamedText) { _, text in
                guard nearBottom, !text.isEmpty else { return }
                withAnimation(reduceMotion ? nil : .linear(duration: 0.04)) {
                    proxy.scrollTo("chat-bottom", anchor: .bottom)
                }
            }
            .onChange(of: chat.session?.version) { _, _ in
                if nearBottom { proxy.scrollTo("chat-bottom", anchor: .bottom) }
            }
            .overlay(alignment: .bottomTrailing) {
                if !nearBottom {
                    Button { proxy.scrollTo("chat-bottom", anchor: .bottom) } label: {
                        Image(systemName: "arrow.down").font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ink2)
                            .frame(width: 34, height: 34)
                            .background(Theme.paper, in: .rect(cornerRadius: Theme.Radius.control))
                            .overlay {
                                RoundedRectangle(cornerRadius: Theme.Radius.control)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
                            }
                            .minTouchTarget()
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 12).padding(.bottom, 4)
                    .accessibilityLabel("回到最新消息")
                }
            }
        }
    }

    private func question(_ text: String, insight: Bool) -> some View {
        let content = insight ? text.components(separatedBy: "\n\n[追问]\n").last ?? text : text
        return Text(content).textSelection(.enabled)
            .font(.callout).foregroundStyle(Theme.ink).lineSpacing(3)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Theme.paper, in: .rect(cornerRadius: Theme.Radius.group))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.group)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
            .frame(maxWidth: 300, alignment: .trailing)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.top, 4)
            .contextMenu { Button("存为视角") { openLensEditor(prompt: content) } }
    }

    private func reply(_ text: String, citations: [Citation]) -> some View {
        MarkdownBlockView(text: text, citations: citations, openCitation: openNote)
            .padding(.vertical, 2)
    }

    @ViewBuilder
    private var reportMessage: some View {
        if let route = store.reportRoute {
            let text = route == .live ? insights.liveReportText : insights.viewedReportText
            let error = route == .live ? insights.liveReportError : insights.viewedReportError
            if text.isEmpty && reportBusy {
                ProgressView().accessibilityLabel("正在载入报告")
            } else if !text.isEmpty {
                reply(text, citations: store.presentedReport?.citations ?? [])
            } else if error == nil {
                Text("报告未完成").font(.footnote).foregroundStyle(Theme.ink2)
            }
            InlineError(message: error)
        }
    }

    private static let rangeTitles = [("7d", "近 7 天"), ("week", "本周"), ("month", "本月"), ("all", "全部")]

    private func range(for lens: InsightLens) -> String {
        let suggested = lens.suggestedRange ?? "7d"
        return ranges[lens.id] ?? (Self.rangeTitles.contains { $0.0 == suggested } ? suggested : "7d")
    }

    private func run(_ lens: InsightLens) {
        writing = false
        store.requestRunReport(lens, range: range(for: lens), options: requestOptions)
    }

    private func openLensEditor(_ lens: InsightLens? = nil, prompt: String? = nil) {
        editedLens = lens
        lensPrompt = prompt
        showLens = true
    }

    private var visibleLenses: [InsightLens] {
        if showAllLenses { return insights.lenses }
        return Array(insights.lenses.filter(\.builtin).prefix(5))
    }

    private func lensSymbol(for lens: InsightLens) -> String {
        let key = lens.name + " " + lens.category
        if key.contains("周") || key.contains("复盘") || key.contains("回顾") { return "calendar" }
        if key.contains("读") || key.contains("书") { return "book.closed" }
        if key.contains("价值") || key.contains("方向") || key.contains("澄清") { return "safari" }
        if key.contains("逆向") || key.contains("反") || key.contains("盲区") { return "arrow.triangle.branch" }
        return "doc.text"
    }

    private func emptyState(_ chat: AIChatStore) -> some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if insights.running {
                        Button("查看正在生成的报告") { store.resumeLiveReport() }
                            .buttonStyle(.weijiSecondaryWide)
                    }
                    if chat.pins.isEmpty && !visibleLenses.isEmpty {
                        WeijiInsetGroup {
                            ForEach(Array(visibleLenses.enumerated()), id: \.element.id) { idx, lens in
                                if idx > 0 { WeijiHairline(leadingInset: 48) }
                                HStack(spacing: 4) {
                                    Button { run(lens) } label: {
                                        HStack(spacing: 12) {
                                            WeijiIconSlot(lensSymbol(for: lens))
                                            Text(lens.name)
                                                .font(.body.weight(.medium))
                                                .foregroundStyle(Theme.ink)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .padding(.leading, 14)
                                        .frame(minHeight: 50)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.weijiRow)
                                    .disabled(insights.running)
                                    .contextMenu {
                                        if !lens.builtin { Button("编辑视角") { openLensEditor(lens) } }
                                    }

                                    Menu {
                                        ForEach(Self.rangeTitles, id: \.0) { key, value in
                                            Button(value) { ranges[lens.id] = key }
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Text(Self.rangeTitles.first { $0.0 == range(for: lens) }?.1 ?? "近 7 天")
                                            Image(systemName: "chevron.down")
                                                .font(.caption2.weight(.medium))
                                                .accessibilityHidden(true)
                                        }
                                        .font(.subheadline)
                                        .foregroundStyle(Theme.ink2)
                                        .padding(.horizontal, 12)
                                        .minTouchTarget()
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("\(lens.name)的笔记范围")
                                }
                            }
                        }

                        if insights.lenses.count > visibleLenses.count || showAllLenses {
                            Button { showAllLenses.toggle() } label: {
                                Text(showAllLenses ? "收起视角" : "更多视角")
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(Theme.ink2)
                                    .padding(.horizontal, 4)
                                    .minTouchTarget()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    InlineError(message: insights.error)
                }
                .frame(maxWidth: 480)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func openNote(_ id: String) {
        writing = false
        Task { await store.openNote(id, from: .ai) }
    }
}

private struct StepsTimelineView: View {
    let steps: [ChatStep]
    var reasoning = ""
    var running = false
    var status: String?
    let openNote: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    @State private var showReasoning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: running ? "magnifyingglass" : "doc.text.magnifyingglass")
                        .font(.caption)
                        .accessibilityHidden(true)
                    Text(running ? (steps.last(where: { $0.status == "running" })?.label ?? status ?? "正在处理") : summary)
                        .font(.footnote.weight(.medium))
                        .contentTransition(reduceMotion ? .identity : .opacity)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(Theme.ink2)
                .minTapHeight()
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(steps) { step in
                        HStack(alignment: .top, spacing: 9) {
                            VStack(spacing: 4) {
                                Image(systemName: step.status == "running" ? "circle.dotted" : "checkmark.circle")
                                    .foregroundStyle(step.status == "running" ? Theme.ink : Theme.ink3)
                                if step.id != steps.last?.id {
                                    Rectangle().fill(Theme.line).frame(width: 1)
                                }
                            }
                            .frame(width: 16)
                            .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(step.label).fontWeight(.medium).foregroundStyle(Theme.ink)
                                    Spacer(minLength: 0)
                                    if let ms = step.durationMs {
                                        Text(duration(ms)).monospacedDigit().foregroundStyle(Theme.ink3)
                                    }
                                }
                                if let detail = step.detail, !detail.isEmpty {
                                    Text(detail).foregroundStyle(Theme.ink2)
                                }
                                ForEach(step.items ?? []) { item in
                                    Button {
                                        if let id = UUID(uuidString: item.noteId) { openNote(id.uuidString.lowercased()) }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Label("[\(item.ref)] \(item.title)", systemImage: "arrow.up.right")
                                                .fontWeight(.medium)
                                                .foregroundStyle(Theme.active)
                                                .lineLimit(1)
                                            if !item.excerpt.isEmpty {
                                                Text(item.excerpt).foregroundStyle(Theme.ink2).lineLimit(1)
                                            }
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Theme.paper, in: .rect(cornerRadius: Theme.Radius.control))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: Theme.Radius.control)
                                                .strokeBorder(Theme.hairline, lineWidth: 0.5)
                                        }
                                        .minTapHeight()
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(UUID(uuidString: item.noteId) == nil)
                                }
                            }
                            .padding(.bottom, 10)
                        }
                    }

                    if !reasoning.isEmpty {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { showReasoning.toggle() }
                        } label: {
                            HStack(spacing: 4) {
                                Text("思考过程").fontWeight(.medium)
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .rotationEffect(.degrees(showReasoning ? 90 : 0))
                                    .accessibilityHidden(true)
                            }
                            .foregroundStyle(Theme.ink2)
                            .minTapHeight()
                        }
                        .buttonStyle(.plain)

                        if showReasoning {
                            Text(reasoning)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(Theme.ink2)
                                .lineSpacing(2)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(Theme.paper, in: .rect(cornerRadius: Theme.Radius.control))
                                .overlay {
                                    RoundedRectangle(cornerRadius: Theme.Radius.control)
                                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                                }
                        }
                    }
                }
                .font(.caption)
                .padding(.top, 4)
            }
        }
    }

    private var summary: String {
        let references = Set(steps.flatMap { ($0.items ?? []).map(\.noteId) }).count
        return references > 0 ? "参考了 \(references) 条笔记" : "查看检索步骤"
    }

    private func duration(_ ms: Int) -> String { duration(Double(ms)) }
    private func duration(_ ms: Double) -> String {
        ms >= 1000 ? (ms / 1000).formatted(.number.precision(.fractionLength(1))) + "s" : ms.formatted() + "ms"
    }
}

private enum ModelVendor: String, CaseIterable, Identifiable {
    case gemini, openai, claude, other
    init(_ raw: String) { self = Self(rawValue: raw.lowercased()) ?? .other }
    var id: Self { self }

    var label: String {
        switch self {
        case .gemini: "Gemini"
        case .openai: "OpenAI"
        case .claude: "Claude"
        case .other: "其他"
        }
    }
}

struct ModelChoice: Equatable {
    var model: String
    var effort: String
}

private struct EffortOption: Identifiable, Hashable {
    let id: String
    var title: String { effortLabel(id) }
}

struct ModelPickerSheet: View {
    let store: AppStore
    @State var choice: ModelChoice
    let onSelect: (ModelChoice) -> Void
    let openSettings: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var efforts: [String] {
        let selected = choice.model.isEmpty ? store.gatewayDefault : choice.model
        return store.gatewayModelMeta.first { $0.id == selected }?.selectableEfforts ?? []
    }

    private var effortOptions: [EffortOption] {
        ([""] + efforts).map(EffortOption.init(id:))
    }

    private var groupedModels: [(vendor: ModelVendor, models: [ModelMeta])] {
        let groups = Dictionary(grouping: filtered) { ModelVendor($0.vendor) }
        return ModelVendor.allCases.compactMap { vendor in
            guard let models = groups[vendor], !models.isEmpty else { return nil }
            return (vendor, models)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if store.options.provider == .openai {
                        WeijiFieldBox("模型名称") {
                            TextField("例如：gpt-4.1-mini", text: $choice.model)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Button("配置 OpenAI API Key", action: openSettings)
                            .buttonStyle(.weijiSecondaryWide)
                    } else {
                        if !efforts.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                WeijiSectionKicker("思考深度")
                                WeijiSegmentedControl(
                                    options: effortOptions,
                                    selection: EffortOption(id: choice.effort),
                                    title: \.title,
                                    onSelect: { choice.effort = $0.id }
                                )
                            }
                        }

                        if query.isEmpty {
                            WeijiInsetGroup {
                                modelRow("网关默认", id: "")
                            }
                        }

                        ForEach(groupedModels, id: \.vendor) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                WeijiSectionKicker(group.vendor.label)
                                WeijiInsetGroup {
                                    ForEach(Array(group.models.enumerated()), id: \.element.id) { idx, model in
                                        if idx > 0 { WeijiHairline(leadingInset: 14) }
                                        modelRow(model.label, id: model.id)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 28)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.canvas)
            .searchable(text: $query, prompt: "搜索模型")
            .navigationTitle("模型与思考深度")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onSelect(choice)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .tint(Theme.ink)
        }
    }

    private var filtered: [ModelMeta] {
        store.gatewayModelMeta.filter {
            query.isEmpty || $0.label.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
                || ModelVendor($0.vendor).label.localizedCaseInsensitiveContains(query)
        }
    }

    private func modelRow(_ label: String, id: String) -> some View {
        let selected = choice.model == id
        return Button {
            choice.model = id
            if !efforts.contains(choice.effort) { choice.effort = "" }
        } label: {
            HStack(spacing: 12) {
                Text(label)
                    .font(.body.weight(selected ? .semibold : .regular))
                    .foregroundStyle(Theme.ink)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.active)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.weijiRow)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private func effortLabel(_ effort: String) -> String {
    switch effort {
    case "low": "低"
    case "medium": "中"
    case "high": "高"
    case "xhigh": "极高"
    case "": "自动"
    default: effort
    }
}
