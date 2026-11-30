import SwiftUI

struct ProfileWorkspaceView: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case profile, style
        var id: Self { self }
        var title: String { self == .profile ? "个人画像" : "写作风格" }
    }

    let store: AppStore
    @Environment(\.dynamicTypeSize) private var dynamicType
    @State private var tab: Tab
    @State private var draft = ""
    @State private var editing = false
    @State private var confirmClear = false
    private var insights: InsightsStore { store.insights }

    init(store: AppStore, initialShowStyle: Bool = false) {
        self.store = store
        _tab = State(initialValue: initialShowStyle ? .style : .profile)
    }

    var body: some View {
        VStack(spacing: 0) {
            WeijiUnderlineTabs(tabs: Tab.allCases, selection: tab, title: \.title) { tab = $0 }
                .padding(.horizontal, 20)
            if tab == .style {
                WritingStyleWorkspaceView(store: store, accountAPI: store.api)
                    .id(store.api.map { ObjectIdentifier($0) })
            } else {
                profile
            }
        }
        .background(Theme.canvas.ignoresSafeArea())
        .navigationTitle(tab.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var profile: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                WeijiInsetGroup {
                    Toggle("对话时结合个人画像", isOn: Binding(
                        get: { insights.profile?.enabled == true },
                        set: { enabled in
                            if let api = store.api { insights.saveProfile(ProfileEdit(enabled: enabled), api: api) }
                        }
                    ))
                    .font(.body.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .tint(Theme.inverseBg)
                    .disabled(insights.savingProfile || insights.generatingProfile || store.api == nil)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 50)
                    .accessibilityIdentifier("profile-enable-toggle")
                }

                InlineError(message: insights.profileError)

                if editing {
                    WeijiFieldBox {
                        TextField("个人画像", text: $draft, axis: .vertical)
                            .font(.body)
                            .foregroundStyle(Theme.ink)
                            .lineLimit(6...)
                            .onChange(of: draft) { _, value in
                                if value.utf16.count > 6000 { draft = clippedUTF16(value, to: 6000) }
                            }
                    }
                    HStack(spacing: 8) {
                        Button("取消") { editing = false }
                            .buttonStyle(.weijiSecondaryWide)
                            .disabled(insights.savingProfile)
                        Button("保存") { save() }
                            .buttonStyle(.weijiPrimaryWide)
                            .disabled(insights.savingProfile)
                            .accessibilityIdentifier("profile-save-button")
                    }
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        WeijiHairline()
                        Text(insights.profileText.isEmpty ? "暂无个人画像" : insights.profileText)
                            .font(.body)
                            .foregroundStyle(insights.profileText.isEmpty ? Theme.ink2 : Theme.ink)
                            .lineSpacing(6)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 16)
                        WeijiHairline()
                    }

                    if insights.generatingProfile {
                        Button("停止") { insights.stopProfile() }
                            .buttonStyle(.weijiPrimaryWide)
                            .accessibilityIdentifier("profile-stop-button")
                    } else {
                        let pair = dynamicType.isAccessibilitySize
                            ? AnyLayout(VStackLayout(spacing: 8))
                            : AnyLayout(HStackLayout(spacing: 8))
                        pair {
                            Button("编辑") { draft = insights.profileText; editing = true }
                                .buttonStyle(.weijiSecondaryWide)
                                .disabled(insights.savingProfile || store.api == nil)
                                .accessibilityIdentifier("profile-edit-button")
                            Button("重新生成") {
                                if let api = store.api { insights.generateProfile(api: api, options: store.options) }
                            }
                            .buttonStyle(.weijiPrimaryWide)
                            .disabled(insights.savingProfile || store.api == nil)
                            .accessibilityIdentifier("profile-generate-button")
                        }

                        if !insights.profileText.isEmpty {
                            Button("清空画像", role: .destructive) { confirmClear = true }
                                .buttonStyle(.weijiDanger)
                                .disabled(insights.savingProfile || store.api == nil)
                                .padding(.top, 8)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 28)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.canvas.ignoresSafeArea())
        .confirmationDialog("清空个人画像？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空画像", role: .destructive) {
                if let api = store.api { insights.saveProfile(ProfileEdit(content: "", enabled: false), api: api) }
            }
        }
    }

    private func save() {
        guard let api = store.api,
              let saving = insights.saveProfile(ProfileEdit(content: draft, enabled: insights.profile?.enabled ?? false), api: api) else { return }
        Task { if await saving.value { editing = false } }
    }
}
