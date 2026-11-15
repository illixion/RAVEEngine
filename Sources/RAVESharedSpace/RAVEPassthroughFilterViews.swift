//
//  RAVEPassthroughFilterViews.swift
//  RAVESharedSpace
//
//  The SwiftUI half of the passthrough filters: each value as a
//  `SurroundingsEffect`, and the pickers spatial-ai-character's Environment
//  settings, Hypnos's Cinema and a shared-space host (Nexus) show, so the
//  wearer sees one set of buttons everywhere.
//

#if os(visionOS)
import SwiftUI

public extension RAVESpaceSurroundings {
    /// The effect `preferredSurroundingsEffect(_:)` takes.
    var effect: SurroundingsEffect {
        switch self {
        case .systemDark: .dark
        case .dim(let intensity): .dim(intensity: intensity)
        case .semiDark: .semiDark
        case .dark: .dark
        case .ultraDark: .ultraDark
        case .tint(let red, let green, let blue): .colorMultiply(Color(red: red, green: green, blue: blue))
        }
    }
}

public extension RAVEPassthroughFilter {
    /// The effect for `preferredSurroundingsEffect(_:)`; nil for `none`.
    func effect(custom: RAVEPassthroughTint = .neutral) -> SurroundingsEffect? {
        surroundings(custom: custom)?.effect
    }
}

public extension RAVEPassthroughTint {
    var color: Color { Color(red: red, green: green, blue: blue) }
}

/// A grid of round filter buttons, the selected one ringed.
public struct RAVEPassthroughFilterGrid: View {
    @Binding private var selection: RAVEPassthroughFilter
    private let filters: [RAVEPassthroughFilter]
    private let custom: RAVEPassthroughTint
    private let minimumWidth: CGFloat

    /// - Parameters:
    ///   - filters: the buttons, in order; the presets by default (add `.custom` to offer it).
    ///   - custom: the custom tint, which the Custom button shows.
    ///   - minimumWidth: each button's column, smaller in a narrow menu.
    public init(selection: Binding<RAVEPassthroughFilter>,
                filters: [RAVEPassthroughFilter] = RAVEPassthroughFilter.presets,
                custom: RAVEPassthroughTint = .neutral,
                minimumWidth: CGFloat = 90) {
        _selection = selection
        self.filters = filters
        self.custom = custom
        self.minimumWidth = minimumWidth
    }

    public var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimumWidth), spacing: 12)], spacing: 12) {
            ForEach(filters) { filter in
                RAVEPassthroughFilterButton(filter: filter, isSelected: selection == filter,
                                            fill: filter == .custom ? custom.clamped.color : filter.previewTint.color) {
                    selection = filter
                }
            }
        }
    }
}

/// One filter's button: its colour, its symbol and its name.
public struct RAVEPassthroughFilterButton: View {
    let filter: RAVEPassthroughFilter
    let isSelected: Bool
    let fill: Color
    let action: () -> Void

    public init(filter: RAVEPassthroughFilter, isSelected: Bool, fill: Color? = nil, action: @escaping () -> Void) {
        self.filter = filter
        self.isSelected = isSelected
        self.fill = fill ?? filter.previewTint.color
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(fill.gradient)
                        .frame(width: 44, height: 44)
                    Image(systemName: filter.iconName)
                        .font(.system(size: 18))
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                }
                .overlay {
                    if isSelected {
                        Circle()
                            .strokeBorder(.white, lineWidth: 3)
                            .frame(width: 48, height: 48)
                    }
                }
                Text(filter.displayName)
                    .font(.caption2)
                    .lineLimit(1)
                    .foregroundStyle(isSelected ? .primary : .secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(filter.displayName)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Red, green and blue sliders for the custom tint (0…2: above 1 brightens).
public struct RAVEPassthroughTintSliders: View {
    @Binding private var tint: RAVEPassthroughTint

    public init(tint: Binding<RAVEPassthroughTint>) {
        _tint = tint
    }

    public var body: some View {
        VStack(spacing: 12) {
            channel("Red", value: $tint.red, color: .red)
            channel("Green", value: $tint.green, color: .green)
            channel("Blue", value: $tint.blue, color: .blue)
        }
    }

    private func channel(_ label: String, value: Binding<Double>, color: Color) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.subheadline)
                .frame(width: 50, alignment: .leading)
            Slider(value: value, in: RAVEPassthroughTint.range, step: 0.01)
                .tint(color)
            Text(String(format: "%.2f", value.wrappedValue))
                .font(.caption.monospaced())
                .frame(width: 40, alignment: .trailing)
        }
    }
}
#endif
