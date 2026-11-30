import SwiftUI
import UIKit

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    static let storageKey = "weiji.appearance"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

enum ThemeAccent: String, CaseIterable, Identifiable, Sendable {
    case pine, indigo, clay, plum, graphite
    var id: String { rawValue }
}

final class ThemeManager {
    static let storageKey = "weiji.accent"
    let accent: ThemeAccent = .pine

    // A legacy preference must never change the paper-and-ink palette.
    init(defaults: UserDefaults = .standard) {}
}

enum Theme {
    /// Strict shared typography scale across all tabs using Dynamic Type semantic styles.
    enum TypeScale {
        static let pageTitle = Font.system(.title2, weight: .bold)
        static let sectionTitle = Font.system(.footnote, weight: .semibold)
        static let itemTitle = Font.system(.headline)
        static let body = Font.system(.subheadline)
        static let meta = Font.system(.footnote)
    }

    /// Size-scaled architectural radii on a strict 4pt grid aligned with iOS 26.
    enum Radius {
        static let group: CGFloat = 16
        static let control: CGFloat = 12
        static let inner: CGFloat = 8
    }

    static let canvas = adaptive(light: 0xFFFFFF, dark: 0x000000)
    static let paper = adaptive(light: 0xF5F5F7, dark: 0x1C1C1E)
    static let subtle = adaptive(light: 0xEBEBF0, dark: 0x2C2C2E)
    static let elevatedSegment = adaptive(light: 0xFFFFFF, dark: 0x2C2C2E)
    static let ink = adaptive(light: 0x181818, dark: 0xF5F5F7, highLight: 0x000000, highDark: 0xFFFFFF)
    static let ink2 = adaptive(light: 0x525256, dark: 0xB4B4B8, highLight: 0x3A3A3E, highDark: 0xD4D4D8)
    static let ink3 = ink2
    static let inverseBg = adaptive(light: 0x181818, dark: 0xF5F5F7)
    static let inverseText = canvas
    static let active = adaptive(light: 0x1B4D3E, dark: 0x90D4B4, highLight: 0x12382D, highDark: 0xB4E6CE)
    static let accent = adaptive(light: 0x1B4D3E, dark: 0x1F5A45, highLight: 0x12382D, highDark: 0x164433)
    static let danger = adaptive(light: 0x9A1C1C, dark: 0xFF8A80, highLight: 0x7A1212, highDark: 0xFFB4AC)
    static let line = hairline
    static let hairline = inkAlpha(light: 0.08, dark: 0.14, highLight: 0.22, highDark: 0.30)
    static let quoteBar = inkAlpha(light: 0.22, dark: 0.28)

    static func heat(level: Int) -> Color {
        let level = min(4, max(0, level))
        return inkAlpha(light: [0.06, 0.20, 0.38, 0.62, 0.88][level],
                        dark: [0.08, 0.22, 0.42, 0.66, 0.90][level])
    }

    private static func inkAlpha(light: CGFloat, dark: CGFloat, highLight: CGFloat? = nil, highDark: CGFloat? = nil) -> Color {
        Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let high = traits.accessibilityContrast == .high
            return isDark
                ? UIColor(red: 232/255, green: 229/255, blue: 222/255, alpha: high ? highDark ?? dark : dark)
                : UIColor(red: 28/255, green: 27/255, blue: 25/255, alpha: high ? highLight ?? light : light)
        })
    }

    static func adaptive(light: Int, dark: Int, highLight: Int? = nil, highDark: Int? = nil) -> Color {
        Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let high = traits.accessibilityContrast == .high
            let hex = isDark ? (high ? highDark ?? dark : dark) : (high ? highLight ?? light : light)
            return UIColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }
}

extension View {
    func minTapHeight() -> some View {
        frame(minHeight: 44).contentShape(Rectangle())
    }

    func minTouchTarget() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }

    /// Opaque canvas behind sheets and forms so they match the app instead of system grey.
    func weijiSheetBackground() -> some View {
        scrollContentBackground(.hidden).background(Theme.canvas)
    }
}

// MARK: - Editorial Paper-Ink Primitives

struct WeijiHairline: View {
    var axis: Axis = .horizontal
    var leadingInset: CGFloat = 0
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let thickness = 1 / max(1, displayScale)
        if axis == .horizontal {
            Rectangle()
                .fill(Theme.hairline)
                .frame(height: thickness)
                .padding(.leading, leadingInset)
                .accessibilityHidden(true)
        } else {
            Rectangle()
                .fill(Theme.hairline)
                .frame(width: thickness)
                .accessibilityHidden(true)
        }
    }
}

struct WeijiInsetGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .background(Theme.paper, in: .rect(cornerRadius: Theme.Radius.group))
        .clipShape(.rect(cornerRadius: Theme.Radius.group))
    }
}

struct WeijiIconSlot: View {
    let symbol: String
    var color: Color = Theme.ink2
    var font: Font? = nil
    @ScaledMetric(relativeTo: .body) private var slotSize: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 18

    init(_ symbol: String, color: Color = Theme.ink2, font: Font? = nil) {
        self.symbol = symbol
        self.color = color
        self.font = font
    }

    var body: some View {
        Image(systemName: symbol)
            .font(font ?? .system(size: iconSize, weight: .regular))
            .foregroundStyle(color)
            .frame(width: slotSize, height: slotSize)
            .accessibilityHidden(true)
    }
}

struct WeijiSectionKicker: View {
    let title: String
    var trailing: String? = nil

    init(_ title: String, trailing: String? = nil) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.ink2)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if let trailing, !trailing.isEmpty {
                Text(trailing)
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(Theme.ink2)
            }
        }
        .padding(.horizontal, 4)
    }
}

struct WeijiFieldBox<Content: View>: View {
    let label: String?
    @ViewBuilder let content: () -> Content

    init(_ label: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.label = label
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let label {
                Text(label)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.ink2)
                    .padding(.horizontal, 4)
            }
            content()
                .font(.body)
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .background(Theme.paper, in: .rect(cornerRadius: Theme.Radius.control))
        }
    }
}

struct WeijiSegmentedControl<Option: Identifiable & Hashable>: View {
    let options: [Option]
    let selection: Option
    let title: (Option) -> String
    var symbol: ((Option) -> String?)? = nil
    let onSelect: (Option) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                ForEach(options) { option in
                    segmentButton(option, expand: true)
                }
            }
            VStack(spacing: 4) {
                ForEach(options) { option in
                    segmentButton(option, expand: true)
                }
            }
        }
        .padding(4)
        .background(Theme.paper, in: .rect(cornerRadius: Theme.Radius.control))
    }

    private func segmentButton(_ option: Option, expand: Bool) -> some View {
        let selected = option == selection
        return Button { onSelect(option) } label: {
            HStack(spacing: 6) {
                if let icon = symbol?(option) {
                    Image(systemName: icon)
                        .font(.footnote.weight(selected ? .semibold : .regular))
                        .accessibilityHidden(true)
                }
                Text(title(option))
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(selected ? Theme.ink : Theme.ink2)
            .padding(.horizontal, 12)
            .frame(maxWidth: expand ? .infinity : nil, minHeight: 44)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: Theme.Radius.inner)
                        .fill(Theme.elevatedSegment)
                        .shadow(
                            color: colorScheme == .light ? .black.opacity(0.06) : .clear,
                            radius: 3,
                            y: 1
                        )
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct WeijiUnderlineTabs<Tab: Identifiable & Hashable>: View {
    let tabs: [Tab]
    let selection: Tab
    let title: (Tab) -> String
    let onSelect: (Tab) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(tabs) { tab in
                let selected = tab == selection
                Button { onSelect(tab) } label: {
                    Text(title(tab))
                        .font(.subheadline.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Theme.ink : Theme.ink2)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .overlay(alignment: .bottom) {
                            if selected {
                                Rectangle()
                                    .fill(Theme.ink)
                                    .frame(height: 2)
                                    .padding(.horizontal, 24)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .overlay(alignment: .bottom) { WeijiHairline() }
    }
}

struct WeijiRowButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? Theme.subtle : Color.clear,
                in: .rect(cornerRadius: cornerRadius)
            )
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct WeijiPrimaryButtonStyle: ButtonStyle {
    var wide = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.inverseText)
            .padding(.horizontal, 16)
            .frame(maxWidth: wide ? .infinity : nil, minHeight: 44)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.control)
                    .fill(Theme.inverseBg.opacity(isEnabled ? 1 : 0.35))
            }
            .minTouchTarget()
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct WeijiSecondaryButtonStyle: ButtonStyle {
    var wide = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.ink.opacity(isEnabled ? 1 : 0.35))
            .padding(.horizontal, 16)
            .frame(maxWidth: wide ? .infinity : nil, minHeight: 44)
            .background(
                configuration.isPressed ? Theme.subtle : Theme.paper,
                in: .rect(cornerRadius: Theme.Radius.control)
            )
            .minTouchTarget()
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct WeijiDangerButtonStyle: ButtonStyle {
    var wide = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.danger.opacity(isEnabled ? 1 : 0.35))
            .padding(.horizontal, 16)
            .frame(maxWidth: wide ? .infinity : nil, minHeight: 48)
            .background(
                configuration.isPressed ? Theme.subtle : Theme.paper,
                in: .rect(cornerRadius: Theme.Radius.control)
            )
            .minTouchTarget()
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == WeijiPrimaryButtonStyle {
    static var weijiPrimary: Self { .init() }
    static var weijiPrimaryWide: Self { .init(wide: true) }
}

extension ButtonStyle where Self == WeijiSecondaryButtonStyle {
    static var weijiSecondary: Self { .init() }
    static var weijiSecondaryWide: Self { .init(wide: true) }
}

extension ButtonStyle where Self == WeijiDangerButtonStyle {
    static var weijiDanger: Self { .init() }
}

extension ButtonStyle where Self == WeijiRowButtonStyle {
    static var weijiRow: Self { .init() }
    static func weijiRow(radius: CGFloat) -> Self { .init(cornerRadius: radius) }
}

struct SectionLabel: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(Theme.TypeScale.sectionTitle).foregroundStyle(Theme.ink3)
            .padding(.horizontal, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

struct IconAction: View {
    let symbol: String
    let label: String
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.medium)).minTouchTarget()
                .foregroundStyle(Theme.ink)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

struct InlineError: View {
    let message: String?
    var body: some View {
        if let message { Text(message).font(Theme.TypeScale.meta).foregroundStyle(Theme.danger).frame(maxWidth: .infinity, alignment: .leading) }
    }
}
