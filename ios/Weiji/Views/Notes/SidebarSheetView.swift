import SwiftUI

struct SidebarSheetView: View {
    @Bindable var store: AppStore
    let onClose: () -> Void
    let onPickDate: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var statsExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("微记")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Spacer()
                IconAction(symbol: "xmark", label: "关闭菜单", id: "notes-menu-close", action: onClose)
                    .foregroundStyle(Theme.ink2)
                    .padding(.trailing, -10)
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 52)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    statistics
                    kinds
                    dateFilter
                    if !store.index.tags.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(store.index.tags) { node in
                                TagBranch(node: node, depth: 0, activeTag: store.filter.tag, filter: applyTag)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
            .scrollIndicators(.hidden)

            WeijiHairline()

            Button {
                onClose()
                store.openSettings()
            } label: {
                HStack(spacing: 10) {
                    WeijiIconSlot("gearshape")
                    Text("设置")
                        .font(.body.weight(.medium))
                        .foregroundStyle(Theme.ink)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.ink2)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 18)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.weijiRow)
            .accessibilityIdentifier("notes-settings-button")
        }
    }

    private var statistics: some View {
        let days = store.index.heatmap
        let activeDays = Set(store.index.entries.lazy.map(\.day).filter { !$0.isEmpty }).count
        let peak = max(1, days.map(\.count).max() ?? 1)
        return WeijiInsetGroup {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { statsExpanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text("\(store.index.entries.count) 笔记 · \(store.index.readingCount) 读书 · \(activeDays) 天")
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        if !statsExpanded && !dynamicTypeSize.isAccessibilitySize {
                            HStack(spacing: 2.5) {
                                ForEach(days.suffix(7)) { day in
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(Theme.heat(level: level(day.count, peak: peak)))
                                        .frame(width: 5, height: 5)
                                }
                            }
                            .accessibilityHidden(true)
                        }
                        Image(systemName: statsExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.medium))
                            .accessibilityHidden(true)
                    }
                    .font(.footnote)
                    .foregroundStyle(Theme.ink2)
                    .padding(.horizontal, 12)
                    .minTapHeight()
                }
                .buttonStyle(.weijiRow)
                .accessibilityIdentifier("sidebar-stats-toggle")
                .accessibilityValue(statsExpanded ? "已展开" : "已收起")

                if statsExpanded {
                    WeijiHairline(leadingInset: 12)
                    VStack(alignment: .leading, spacing: 8) {
                        let columns = stride(from: 0, to: days.count, by: 7).map { Array(days[$0..<min($0 + 7, days.count)]) }
                        HStack(alignment: .top, spacing: 4) {
                            ForEach(columns.indices, id: \.self) { column in
                                VStack(spacing: 4) {
                                    ForEach(columns[column]) { day in
                                        RoundedRectangle(cornerRadius: 2.5)
                                            .fill(Theme.heat(level: level(day.count, peak: peak)))
                                            .aspectRatio(1, contentMode: .fit)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("近 12 周有 \(days.filter { $0.count > 0 }.count) 天记录")

                        Text("近 12 周")
                            .font(.caption)
                            .tracking(0.5)
                            .foregroundStyle(Theme.ink2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    private func level(_ count: Int, peak: Int) -> Int {
        count == 0 ? 0 : (count * 4 + peak - 1) / peak
    }

    private var kinds: some View {
        WeijiSegmentedControl(
            options: NoteFilter.Kind.allCases,
            selection: store.filter.kind,
            title: \.rawValue,
            onSelect: { store.filter.kind = $0 }
        )
    }

    private var dateFilter: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                onClose()
                onPickDate()
            } label: {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 10) {
                                WeijiIconSlot("calendar")
                                Text("按日期")
                            }
                            dateFilterValue
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        HStack(spacing: 10) {
                            WeijiIconSlot("calendar")
                            Text("按日期")
                            Spacer(minLength: 8)
                            dateFilterValue
                        }
                    }
                }
                .font(.subheadline)
                .foregroundStyle(Theme.ink)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(
                    store.filter.day != nil ? Theme.paper : Color.clear,
                    in: .rect(cornerRadius: Theme.Radius.control)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.weijiRow(radius: Theme.Radius.control))
            .accessibilityIdentifier("notes-filter-date")

            if store.filter.day != nil {
                Button {
                    store.filter.day = nil
                    onClose()
                } label: {
                    Text("清除日期")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.active)
                        .padding(.horizontal, 10)
                        .minTouchTarget()
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var dateFilterValue: some View {
        HStack(spacing: 6) {
            if let day = store.filter.day { Text(day).monospacedDigit() }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .accessibilityHidden(true)
        }
        .foregroundStyle(Theme.ink2)
    }

    private func applyTag(_ tag: String) {
        store.filter.tag = tag
        onClose()
    }
}

private struct TagBranch: View {
    let node: TagParser.Node
    let depth: Int
    let activeTag: String?
    let filter: (String) -> Void
    @State private var expanded = false

    var body: some View {
        let isActive = activeTag == node.path
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                Button { filter(node.path) } label: {
                    HStack(spacing: 6) {
                        if depth == 0 {
                            Text("#")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.active)
                                .accessibilityHidden(true)
                            Text(node.name)
                                .font(.subheadline.weight(isActive ? .semibold : .regular))
                                .foregroundStyle(Theme.ink)
                        } else {
                            Text(node.name)
                                .font(.subheadline.weight(isActive ? .semibold : .regular))
                                .foregroundStyle(isActive ? Theme.ink : Theme.ink2)
                        }
                        Spacer(minLength: 8)
                        Text(node.count.formatted())
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Theme.ink3)
                    }
                    .padding(.horizontal, 10)
                    .minTapHeight()
                }
                .buttonStyle(.weijiRow(radius: Theme.Radius.control))
                .accessibilityLabel("#\(node.name)，\(node.count)")

                if !node.children.isEmpty {
                    Button { expanded.toggle() } label: {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.ink3)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded ? "收起 #\(node.name)" : "展开 #\(node.name)")
                }
            }
            .background(isActive ? Theme.paper : Color.clear, in: .rect(cornerRadius: Theme.Radius.control))
            .padding(.leading, CGFloat(depth) * 16)

            if expanded {
                ForEach(node.children) { child in
                    TagBranch(node: child, depth: depth + 1, activeTag: activeTag, filter: filter)
                }
            }
        }
    }
}
