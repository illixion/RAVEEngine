import Testing
@testable import RAVESharedSpace

@Suite struct RAVEPassthroughFilterTests {
    /// Apps store these; renaming one resets every wearer's choice.
    @Test func rawValuesNeverChange() {
        #expect(RAVEPassthroughFilter.allCases.map(\.rawValue) == [
            "none", "infrared", "nightVision", "deepSea", "sepia", "sunset", "frozen",
            "cyberpunk", "matrix", "semiDark", "dark", "ultraDark", "custom",
        ])
    }

    @Test func noneLeavesTheRoomAlone() {
        #expect(RAVEPassthroughFilter.none.surroundings() == nil)
    }

    @Test func presetsAreTintsOrDarkenings() {
        #expect(RAVEPassthroughFilter.infrared.surroundings() == .tint(red: 1.15, green: 0.15, blue: 0.15))
        #expect(RAVEPassthroughFilter.dark.surroundings() == .dark)
        #expect(!RAVEPassthroughFilter.presets.contains(.custom))
        #expect(RAVEPassthroughFilter.presets.count == RAVEPassthroughFilter.allCases.count - 1)
    }

    @Test func customUsesTheTintClamped() {
        let tint = RAVEPassthroughTint(red: 3, green: -1, blue: .nan)
        #expect(RAVEPassthroughFilter.custom.surroundings(custom: tint) == .tint(red: 2, green: 0, blue: 1))
    }
}

@Suite struct RAVESpaceHostSurroundingsTests {
    private let cinema: (id: String, requirements: RAVESpaceRequirements) = ("cinema", .init(surroundings: .dark))
    private let character: (id: String, requirements: RAVESpaceRequirements) = ("character", .init())

    @Test func aFallbackShowsWhenNoModuleHasAPreference() throws {
        let resolved = try #require(RAVESpacePolicy.resolve([character], host: .init(.semiDark)))
        #expect(resolved.surroundings == .semiDark)
    }

    @Test func aModulesPreferenceBeatsTheFallback() throws {
        let resolved = try #require(RAVESpacePolicy.resolve([character, cinema], host: .init(.semiDark)))
        #expect(resolved.surroundings == .dark)
    }

    @Test func anOverrideBeatsTheModules() throws {
        let tint = RAVESpaceSurroundings.tint(red: 1, green: 0.2, blue: 0.2)
        let resolved = try #require(RAVESpacePolicy.resolve([cinema], host: .init(tint, priority: .override)))
        #expect(resolved.surroundings == tint)
        let clear = try #require(RAVESpacePolicy.resolve([cinema], host: .init(nil, priority: .override)))
        #expect(clear.surroundings == nil)
    }

    @Test func theHostAloneNeverOpensTheSpace() {
        #expect(RAVESpacePolicy.resolve([], host: .init(.dark, priority: .override)) == nil)
    }
}
