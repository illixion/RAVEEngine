//
//  RAVEPassthroughFilter.swift
//  RAVESharedSpace
//
//  The passthrough looks a wearer picks for the room around an immersive
//  space: colour tints (Infrared, Night Vision, Sepia…), the three fixed
//  darkenings and a custom tint. Started in spatial-ai-character's
//  Environment settings; Hypnos's Cinema offers the same list for its HUD
//  and Big Screen. Framework-free, like `RAVESpaceSurroundings`, which is
//  what each filter becomes; the SwiftUI effect and the picker views are in
//  `RAVEPassthroughFilterViews.swift` (visionOS).
//
//  The raw values are stored by the apps (UserDefaults, settings blobs), so
//  they never change.
//

import Foundation

/// A colour the passthrough is multiplied by, per channel. Components above 1
/// brighten that channel; `range` is what the sliders offer.
public struct RAVEPassthroughTint: Sendable, Equatable, Codable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// No change to the passthrough.
    public static let neutral = RAVEPassthroughTint(red: 1, green: 1, blue: 1)
    /// What a channel may be set to.
    public static let range: ClosedRange<Double> = 0 ... 2

    /// The tint with every channel inside `range` (a non-finite one is 1).
    public var clamped: RAVEPassthroughTint {
        func clamp(_ value: Double) -> Double {
            value.isFinite ? min(Self.range.upperBound, max(Self.range.lowerBound, value)) : 1
        }
        return RAVEPassthroughTint(red: clamp(red), green: clamp(green), blue: clamp(blue))
    }
}

/// One passthrough look. `none` leaves the room as it is; `custom` is the
/// wearer's own `RAVEPassthroughTint`.
public enum RAVEPassthroughFilter: String, CaseIterable, Identifiable, Sendable, Codable {
    case none
    case infrared
    case nightVision
    case deepSea
    case sepia
    case sunset
    case frozen
    case cyberpunk
    case matrix
    case semiDark
    case dark
    case ultraDark
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: "None"
        case .infrared: "Infrared"
        case .nightVision: "Night Vision"
        case .deepSea: "Deep Sea"
        case .sepia: "Sepia"
        case .sunset: "Sunset"
        case .frozen: "Frozen"
        case .cyberpunk: "Cyberpunk"
        case .matrix: "Matrix"
        case .semiDark: "Semi Dark"
        case .dark: "Dark"
        case .ultraDark: "Ultra Dark"
        case .custom: "Custom"
        }
    }

    /// An SF Symbol for the filter's button.
    public var iconName: String {
        switch self {
        case .none: "circle.slash"
        case .infrared: "flame.fill"
        case .nightVision: "eye.fill"
        case .deepSea: "water.waves"
        case .sepia: "photo.fill"
        case .sunset: "sun.horizon.fill"
        case .frozen: "snowflake"
        case .cyberpunk: "bolt.fill"
        case .matrix: "chevron.left.forwardslash.chevron.right"
        case .semiDark: "circle.lefthalf.filled"
        case .dark: "moon.fill"
        case .ultraDark: "moon.stars.fill"
        case .custom: "slider.horizontal.3"
        }
    }

    /// The colour the filter's button is filled with (0…1 per channel). Custom
    /// shows grey here; a picker shows the custom tint itself.
    public var previewTint: RAVEPassthroughTint {
        switch self {
        case .none: .neutral
        case .infrared: .init(red: 1.0, green: 0.15, blue: 0.15)
        case .nightVision: .init(red: 0.15, green: 1.0, blue: 0.15)
        case .deepSea: .init(red: 0.15, green: 0.4, blue: 1.0)
        case .sepia: .init(red: 1.0, green: 0.85, blue: 0.6)
        case .sunset: .init(red: 1.0, green: 0.6, blue: 0.25)
        case .frozen: .init(red: 0.7, green: 0.9, blue: 1.0)
        case .cyberpunk: .init(red: 1.0, green: 0.15, blue: 1.0)
        case .matrix: .init(red: 0.05, green: 0.8, blue: 0.05)
        case .semiDark: .init(red: 0.55, green: 0.55, blue: 0.55)
        case .dark: .init(red: 0.3, green: 0.3, blue: 0.3)
        case .ultraDark: .init(red: 0.1, green: 0.1, blue: 0.1)
        case .custom: .init(red: 0.5, green: 0.5, blue: 0.5)
        }
    }

    /// What the filter does to the room, as the space's plain value; nil for `none`.
    public func surroundings(custom: RAVEPassthroughTint = .neutral) -> RAVESpaceSurroundings? {
        switch self {
        case .none: nil
        case .infrared: .tint(red: 1.15, green: 0.15, blue: 0.15)
        case .nightVision: .tint(red: 0.15, green: 1.15, blue: 0.15)
        case .deepSea: .tint(red: 0.15, green: 0.4, blue: 1.15)
        case .sepia: .tint(red: 1.1, green: 0.85, blue: 0.6)
        case .sunset: .tint(red: 1.15, green: 0.6, blue: 0.25)
        case .frozen: .tint(red: 0.7, green: 0.9, blue: 1.15)
        case .cyberpunk: .tint(red: 1.1, green: 0.15, blue: 1.1)
        case .matrix: .tint(red: 0.05, green: 0.85, blue: 0.05)
        case .semiDark: .semiDark
        case .dark: .dark
        case .ultraDark: .ultraDark
        case .custom:
            { let tint = custom.clamped; return .tint(red: tint.red, green: tint.green, blue: tint.blue) }()
        }
    }

    /// The filters offered as presets (everything but `custom`).
    public static var presets: [RAVEPassthroughFilter] { allCases.filter { $0 != .custom } }
}
