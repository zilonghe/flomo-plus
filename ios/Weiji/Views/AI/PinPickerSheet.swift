import SwiftUI

struct PinPickerSheet: View {
    let store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [Note] = []
    @State private var displayCount = 50

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(results.prefix(displayCount).enumerated()), id: \.element.id) { idx, note in
                        let selected = store.chat.pins.contains(note.id)
                        if idx > 0 { WeijiHairline(leadingInset: 20) }
                        Button {
                            store.chat.togglePin(note.id)
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(note.body)
                                        .font(.subheadline)
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(2)
                                        .lineSpacing(3)
                                    Text(note.reading?.bookTitle.map { "《\($0)》" } ?? String(note.createdAt.prefix(10)))
                                        .font(.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(Theme.ink2)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(selected ? Theme.active : Theme.ink2)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(selected ? Theme.paper : Color.clear)
                            .minTapHeight()
                        }
                        .buttonStyle(.weijiRow)
                        .disabled(!selected && store.chat.pins.count >= 10)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .onAppear {
                            if displayCount < results.count && results[displayCount - 1].id == note.id { displayCount += 50 }
                        }
                    }
                }
            }
            .background(Theme.canvas)
            .searchable(text: $query, prompt: "搜索笔记")
            .navigationTitle("引用笔记 · \(store.chat.pins.count)/10")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.fontWeight(.semibold)
                }
            }
            .task(id: query) {
                let index = store.index
                let text = query
                let found = await Task.detached { index.search(text) }.value
                guard !Task.isCancelled else { return }
                results = found
                displayCount = 50
            }
        }
        .tint(Theme.ink)
    }
}
