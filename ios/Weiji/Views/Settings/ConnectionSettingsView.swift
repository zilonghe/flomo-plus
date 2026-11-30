import SwiftUI
import UIKit

struct ConnectionSettingsDraft {
    private(set) var address: String
    var token: String
    private var tokenOrigin: String?

    init(configuration: ServerConfiguration?) {
        address = configuration?.origin ?? ServerConfiguration.defaultOrigin
        token = configuration?.token ?? ""
        tokenOrigin = configuration?.origin
    }

    mutating func setAddress(_ address: String, savedToken: (String) -> String?) {
        self.address = address
        let origin = try? ServerConfiguration(address: address, token: "").origin
        guard origin != tokenOrigin else { return }
        tokenOrigin = origin
        token = origin.flatMap(savedToken) ?? ""
    }

    func configuration() throws -> ServerConfiguration {
        try ServerConfiguration(address: address, token: token)
    }
}

struct ConnectionSettingsView: View {
    let store: AppStore
    let section: AppStore.SettingsSection
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ConnectionSettingsDraft
    @State private var error: String?
    @State private var apiKey: String
    @State private var aiError: String?
    @State private var semantic: SemanticStatus?
    @State private var indexing = false
    @State private var oauth = OAuthSessionCoordinator()
    @State private var providers: OAuthProviders?
    @State private var loginBusy = false
    @State private var obsidian: ObsidianSyncStatus?
    @State private var obsidianBusy = false
    @State private var obsidianError: String?
    @State private var showModelPicker = false
    @State private var path: [Page]
    @State private var focusKeyAfterPicker = false
    @FocusState private var keyFocused: Bool

    private enum Page: Hashable { case account, ai, data, profile, writingStyle }

    private var modelTitle: String {
        store.selectedModelMeta?.label ?? store.options.provider.label
    }

    private var displayName: String {
        let name = store.identity?.user.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "账号" : name
    }

    private var serverHost: String {
        store.configuration.flatMap { URL(string: $0.origin)?.host } ?? ""
    }

    private var monogram: String {
        displayName.first.map { String($0).uppercased() } ?? "W"
    }

    private var origin: String? {
        try? ServerConfiguration(address: draft.address, token: "").origin
    }

    init(store: AppStore, section: AppStore.SettingsSection) {
        self.store = store
        self.section = section
        _apiKey = State(initialValue: store.options.apiKey)
        _path = State(initialValue: section == .ai ? [.ai] : [])
        var draft = ConnectionSettingsDraft(configuration: store.configuration)
        draft.setAddress(draft.address, savedToken: store.savedConnectionToken(for:))
        _draft = State(initialValue: draft)
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    accountIdentityCard(interactive: true)

                    WeijiInsetGroup {
                        settingNavRow("AI", symbol: "cpu", destination: .ai)
                        WeijiHairline(leadingInset: 48)
                        settingNavRow("数据", symbol: "externaldrive", destination: .data)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        WeijiSectionKicker("外观")
                        WeijiSegmentedControl(
                            options: AppearanceMode.allCases,
                            selection: store.appearance,
                            title: \.title,
                            symbol: \.symbol,
                            onSelect: store.setAppearance
                        )
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("外观")
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 28)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.canvas)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    IconAction(symbol: "xmark", label: "关闭设置", id: "settings-close", action: finish)
                }
            }
            .navigationDestination(for: Page.self) { page in
                switch page {
                case .account: account
                case .ai: ai
                case .data: data
                case .profile: ProfileWorkspaceView(store: store, initialShowStyle: false)
                case .writingStyle: ProfileWorkspaceView(store: store, initialShowStyle: true)
                }
            }
        }
        .tint(Theme.ink)
        .presentationBackground(Theme.canvas)
        .task(id: store.api.map(ObjectIdentifier.init)) {
            if let api = store.api { await store.insights.loadProfile(api: api) }
        }
    }

    // MARK: - Root Rows

    @ViewBuilder
    private func accountIdentityCard(interactive: Bool) -> some View {
        let row = HStack(spacing: 12) {
            Text(monogram)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .frame(width: 38, height: 38)
                .background(Theme.subtle, in: .rect(cornerRadius: Theme.Radius.control))
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.Radius.control)
                        .strokeBorder(Theme.hairline, lineWidth: 0.5)
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                if !serverHost.isEmpty {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(store.isOffline ? Theme.ink2 : Theme.active)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(store.isOffline ? "离线 · \(serverHost)" : serverHost)
                            .font(.footnote)
                            .foregroundStyle(Theme.ink2)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 8)

            if interactive {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.ink2)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 62)
        .contentShape(Rectangle())

        WeijiInsetGroup {
            if interactive {
                NavigationLink(value: Page.account) { row }
                    .buttonStyle(.weijiRow)
            } else {
                row
            }
        }
    }

    private func settingNavRow(_ title: String, symbol: String, value: String? = nil, destination: Page) -> some View {
        NavigationLink(value: destination) {
            HStack(spacing: 12) {
                WeijiIconSlot(symbol)
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Theme.ink)
                Spacer(minLength: 8)
                if let value, !value.isEmpty {
                    Text(value)
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink2)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.ink2)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.weijiRow)
    }

    // MARK: - Account Subpage

    private var account: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if store.identity != nil || !serverHost.isEmpty {
                    accountIdentityCard(interactive: false)
                }

                VStack(alignment: .leading, spacing: 10) {
                    WeijiFieldBox("服务器地址") {
                        TextField("服务器地址", text: Binding(get: { draft.address }, set: {
                            draft.setAddress($0, savedToken: store.savedConnectionToken(for:))
                        }), prompt: Text("https://weiji.example.com"))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(loginBusy || store.signingOut)
                    }

                    if let providers, providers.authMode == "oauth", providers.publicOrigin == origin {
                        ForEach(providers.providers) { provider in
                            Button("用 \(provider.name) 登录") { login(provider.id) }
                                .buttonStyle(.weijiPrimaryWide)
                                .disabled(loginBusy || store.syncing || store.signingOut)
                        }
                    }
                }

                WeijiHairline()

                VStack(alignment: .leading, spacing: 10) {
                    WeijiFieldBox("手动访问令牌") {
                        SecureField("输入令牌", text: $draft.token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(loginBusy || store.signingOut)
                    }

                    Button("测试并连接", action: connect)
                        .buttonStyle(.weijiSecondaryWide)
                        .disabled(store.syncing || loginBusy || store.signingOut)
                }

                if store.syncing || loginBusy || store.signingOut {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                }

                InlineError(message: error ?? store.error)

                if store.identity != nil || store.isOffline {
                    Button("退出登录", role: .destructive) {
                        error = nil
                        draft.token = ""
                        Task { await store.logout() }
                    }
                    .buttonStyle(.weijiDanger)
                    .disabled(loginBusy || store.signingOut)
                    .padding(.top, 12)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 28)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.canvas)
        .navigationTitle("账号")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: origin) { await discoverProviders() }
    }

    // MARK: - AI Subpage

    private var ai: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if store.identity?.codexAvailable == true {
                    VStack(alignment: .leading, spacing: 8) {
                        WeijiSectionKicker("模型来源")
                        WeijiSegmentedControl(
                            options: AIProvider.allCases,
                            selection: store.options.provider,
                            title: \.label,
                            onSelect: store.setProvider
                        )
                    }
                }

                WeijiInsetGroup {
                    Button { showModelPicker = true } label: {
                        HStack(spacing: 12) {
                            WeijiIconSlot("cpu")
                            Text("默认模型")
                                .font(.body.weight(.medium))
                                .foregroundStyle(Theme.ink)
                            Spacer(minLength: 8)
                            Text(modelTitle)
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Theme.ink2)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 50)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.weijiRow)

                    WeijiHairline(leadingInset: 48)
                    settingNavRow("个人画像", symbol: "person.text.rectangle", destination: .profile)
                    WeijiHairline(leadingInset: 48)
                    settingNavRow("写作风格", symbol: "pencil.line", destination: .writingStyle)
                }

                if store.options.provider == .openai {
                    VStack(alignment: .leading, spacing: 10) {
                        WeijiFieldBox("OpenAI API Key") {
                            SecureField("sk-...", text: $apiKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($keyFocused)
                        }
                        if apiKey != store.options.apiKey {
                            Button("保存 Key") { saveKey() }
                                .buttonStyle(.weijiPrimaryWide)
                        }
                    }
                }

                InlineError(message: aiError)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 28)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.canvas)
        .navigationTitle("AI")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.options.provider == .openai && apiKey != store.options.apiKey {
                ToolbarItem(placement: .confirmationAction) { Button("保存 Key") { saveKey() } }
            }
        }
        .sheet(isPresented: $showModelPicker, onDismiss: {
            if focusKeyAfterPicker { focusKeyAfterPicker = false; keyFocused = true }
        }) {
            ModelPickerSheet(store: store, choice: .init(model: store.options.model, effort: store.options.reasoningEffort),
                             onSelect: { choice in
                store.setModel(choice.model)
                store.setReasoningEffort(choice.effort)
            }, openSettings: {
                focusKeyAfterPicker = true
                showModelPicker = false
            })
            .presentationDetents([.medium, .large])
        }
    }

    // MARK: - Data Subpage

    private var data: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if store.api != nil {
                    semanticSection
                }
                walkFeedbackSection
                if store.identity?.user.role == "admin", let obsidian, obsidian.configured {
                    obsidianSection(obsidian)
                }
                InlineError(message: error)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 28)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.canvas)
        .navigationTitle("数据")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: store.api.map(ObjectIdentifier.init)) {
            if let api = store.api { await store.walk.loadFeedback(api: api) }
        }
        .task(id: store.api.map(ObjectIdentifier.init)) {
            obsidian = nil
            obsidianError = nil
            guard store.identity?.user.role == "admin", let api = store.api else { return }
            let status = try? await api.obsidianStatus()
            if !Task.isCancelled, store.api === api { obsidian = status }
        }
    }

    private var semanticSection: some View {
        let trailing: String? = {
            if let total = semantic?.total, let indexed = semantic?.indexed { return "\(indexed) / \(total)" }
            return nil
        }()
        let progress: Double? = {
            guard let total = semantic?.total, let indexed = semantic?.indexed, total > 0 else { return nil }
            return min(1, max(0, Double(indexed) / Double(total)))
        }()
        return VStack(alignment: .leading, spacing: 10) {
            WeijiSectionKicker("语义索引", trailing: trailing)
            if let progress {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5).fill(Theme.subtle)
                        RoundedRectangle(cornerRadius: 1.5).fill(Theme.inverseBg)
                            .frame(width: geo.size.width * progress)
                    }
                }
                .frame(height: 3)
                .accessibilityHidden(true)
            }
            HStack(spacing: 8) {
                Button("查询状态") { updateIndex(rebuild: false) }
                    .buttonStyle(.weijiSecondaryWide)
                    .disabled(indexing)
                Button("重建索引") { updateIndex(rebuild: true) }
                    .buttonStyle(.weijiPrimaryWide)
                    .disabled(indexing)
            }
            if indexing {
                HStack { Spacer(); ProgressView(); Spacer() }
            }
        }
    }

    private var walkFeedbackSection: some View {
        let count = store.walk.feedbackLoaded ? "\(store.walk.feedback.count)" : nil
        return VStack(alignment: .leading, spacing: 8) {
            WeijiSectionKicker("漫步偏好", trailing: count)
            WeijiInsetGroup {
                if store.api == nil {
                    emptyRow("未连接")
                } else if store.walk.feedbackStatus == .unavailable {
                    emptyRow("当前服务不支持漫步偏好")
                } else if let api = store.api, store.walk.feedbackLoaded, !store.walk.feedback.isEmpty {
                    ForEach(Array(store.walk.feedback.enumerated()), id: \.element.id) { idx, item in
                        if idx > 0 { WeijiHairline(leadingInset: 48) }
                        HStack(spacing: 12) {
                            WeijiIconSlot(feedbackSymbol(item.kind))
                            Text(item.label)
                                .font(.body)
                                .foregroundStyle(Theme.ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                Task { await store.walk.removeFeedback(item.id, api: api) }
                            } label: {
                                Text("恢复")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Theme.active)
                                    .minTouchTarget()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("恢复：\(item.label)")
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 50)
                    }
                    WeijiHairline()
                    Button(role: .destructive) {
                        Task { await store.walk.clearFeedback(api: api) }
                    } label: {
                        Text("清空全部")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.danger)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.weijiRow)
                } else {
                    emptyRow("暂无屏蔽项")
                }
            }
            .disabled(store.walk.feedbackWriting)
            InlineError(message: store.walk.feedbackError)
        }
    }

    private func obsidianSection(_ obsidian: ObsidianSyncStatus) -> some View {
        let lastTime: String? = obsidian.lastRun.map { run in
            if let at = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(run.at) {
                return at.formatted(date: .abbreviated, time: .shortened)
            }
            return run.at
        }
        return VStack(alignment: .leading, spacing: 10) {
            WeijiSectionKicker("Obsidian 同步", trailing: lastTime)
            if let run = obsidian.lastRun {
                if let stats = run.stats {
                    WeijiInsetGroup {
                        HStack(spacing: 0) {
                            statColumn("新增", value: stats.created)
                            WeijiHairline(axis: .vertical)
                            statColumn("更新", value: stats.updated)
                            WeijiHairline(axis: .vertical)
                            statColumn("冲突", value: stats.conflicts)
                        }
                        .padding(.vertical, 12)
                    }
                }
                InlineError(message: run.ok ? run.indexWarning : (run.error ?? "同步失败"))
            }
            Button("立即同步 Obsidian", action: syncObsidian)
                .buttonStyle(.weijiSecondaryWide)
                .disabled(obsidianBusy)
            if obsidianBusy || obsidian.running == true {
                HStack { Spacer(); ProgressView().accessibilityLabel("正在同步 Obsidian"); Spacer() }
            }
            InlineError(message: obsidianError)
        }
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(Theme.ink2)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .padding(.horizontal, 14)
    }

    private func statColumn(_ label: String, value: Int) -> some View {
        VStack(spacing: 2) {
            Text(value.formatted())
                .font(.headline.monospacedDigit())
                .foregroundStyle(Theme.ink)
            Text(label)
                .font(.caption)
                .foregroundStyle(Theme.ink2)
        }
        .frame(maxWidth: .infinity)
    }

    private func feedbackSymbol(_ kind: WalkFeedbackKind) -> String {
        switch kind {
        case .tag: "number"
        case .book: "book.closed"
        case .note: "doc.text"
        }
    }

    // MARK: - Actions

    private func finish() {
        if saveKey() { dismiss() }
    }

    @discardableResult
    private func saveKey() -> Bool {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if key != store.options.apiKey { try store.setAPIKey(key) }
            aiError = nil
            return true
        } catch {
            aiError = error.localizedDescription
            path = [.ai]
            return false
        }
    }

    private func discoverProviders() async {
        providers = nil
        guard let origin else { return }
        do {
            try await Task.sleep(for: .milliseconds(350))
            let config = try ServerConfiguration(address: origin, token: "")
            let client = WeijiAPIClient(configuration: config)
            defer { Task { await client.cancel() } }
            let result = try await client.authProviders()
            if !Task.isCancelled, self.origin == origin { providers = result }
        } catch {}
    }

    private func login(_ provider: String) {
        guard let origin else { return }
        error = nil
        loginBusy = true
        Task {
            defer { loginBusy = false }
            do {
                let pkce = try OAuthPKCE.generate()
                let url = try pkce.startURL(origin: origin, provider: provider)
                let callback = try await oauth.authenticate(url)
                try await store.finishOAuth(origin: origin, callback: callback, pkce: pkce, deviceLabel: UIDevice.current.model)
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }

    private func connect() {
        error = nil
        do { store.connect(try draft.configuration(), save: true) }
        catch { self.error = error.localizedDescription }
    }

    private func updateIndex(rebuild: Bool) {
        guard let api = store.api else { return }
        indexing = true
        error = nil
        Task {
            defer { indexing = false }
            do {
                let status: SemanticStatus
                if rebuild { status = try await api.post("/api/semantic/reindex", [String: String]()) }
                else { status = try await api.get("/api/semantic/status") }
                if store.api === api { semantic = status }
            } catch is CancellationError {
            } catch { if store.api === api { self.error = error.localizedDescription } }
        }
    }

    private func syncObsidian() {
        guard !obsidianBusy, obsidian?.configured == true,
              store.identity?.user.role == "admin", let api = store.api else { return }
        obsidianBusy = true
        obsidianError = nil
        Task {
            defer { obsidianBusy = false }
            do {
                let result = try await api.triggerObsidianSync()
                guard store.api === api else { return }
                obsidian = result.status
                if result.stats.created > 0 || result.stats.updated > 0 { store.refresh() }
            } catch is CancellationError {
            } catch { if store.api === api { obsidianError = error.localizedDescription } }
        }
    }
}
