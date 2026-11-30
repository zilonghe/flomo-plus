import SwiftUI

struct CustomLensSheet: View {
    let store: AppStore
    @State private var input: LensEdit
    @State private var saving = false
    @State private var confirmDelete = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(store: AppStore, lens: InsightLens?, prompt: String? = nil) {
        self.store = store
        var input = LensEdit(lens: lens)
        if let prompt { input.prompt = prompt }
        _input = State(initialValue: input)
    }

    private var canSave: Bool {
        !saving && store.api != nil && ![input.name, input.category, input.description, input.prompt]
            .contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    WeijiFieldBox("名称") {
                        TextField("例如：月度复盘", text: $input.name)
                    }
                    WeijiFieldBox("分类") {
                        TextField("例如：思考", text: $input.category)
                    }
                    WeijiFieldBox("描述") {
                        TextField("简短说明", text: $input.description, axis: .vertical)
                            .lineLimit(2...4)
                    }
                    WeijiFieldBox("分析提示词") {
                        TextField("提示词内容", text: $input.prompt, axis: .vertical)
                            .lineLimit(5...12)
                    }
                    InlineError(message: error)
                    if input.id != nil {
                        Button("删除视角", role: .destructive) { confirmDelete = true }
                            .buttonStyle(.weijiDanger)
                            .disabled(saving)
                            .padding(.top, 8)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 32)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.canvas)
            .navigationTitle(input.id == nil ? "新视角" : "编辑视角")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { perform(remove: false) }
                        .fontWeight(.semibold)
                        .disabled(!canSave)
                }
            }
            .confirmationDialog("删除此视角？", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) { perform(remove: true) }
            }
        }
        .tint(Theme.ink)
        .interactiveDismissDisabled(saving)
    }

    private func perform(remove: Bool) {
        guard let api = store.api else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                if remove, let id = input.id { try await store.insights.deleteLens(id, api: api) }
                else { try await store.insights.saveLens(input, api: api) }
                dismiss()
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }
}
