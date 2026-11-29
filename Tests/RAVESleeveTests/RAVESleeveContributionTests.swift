import Foundation
@testable import RAVEModuleBus
import Testing
@testable import RAVESleeve

@Suite struct RAVESleeveContributionTests {
    private func page() -> RAVESleevePage {
        RAVESleevePage("glitch", title: "Glitch", rows: [[
            RAVESleeveTile("glitch.listen", .toggle(RAVESleeveAction("character.listen")), label: "Listen"),
            RAVESleeveTile("glitch.stop", .hold(RAVESleeveAction("character.stop"), seconds: 0.4), label: "Stop"),
            RAVESleeveTile("glitch.level", .slider(RAVESleeveAction("character.chaos")), label: "Chaos"),
            RAVESleeveTile("glitch.more", .page("glitch2"), label: "More"),
            RAVESleeveTile("glitch.status", .label, label: "Connected"),
        ]])
    }

    @Test func actionIDsCoverRoutedControlsOnly() {
        let contribution = RAVESleeveContribution(module: "character", pages: [page()])
        #expect(contribution.actionIDs == ["character.listen", "character.stop", "character.chaos"])
        #expect(RAVESleeveContribution.withdrawn("character").pages.isEmpty)
    }

    @Test @MainActor func travelsOverTheBusWithItsStates() {
        let bus = RAVEModuleBus()
        let key = RAVEFeedKey<RAVESleeveContribution>(RAVESleeveContribution.feedName)
        var heard: [RAVESleeveContribution] = []
        let subscription = bus.subscribe(key) { heard.append($0.value) }
        let on = RAVESleeveContribution(module: "character", pages: [page()],
                                        states: ["glitch.listen": RAVESleeveTileState(isOn: true)])
        #expect(bus.publish(key, on, from: "character"))
        #expect(bus.publish(key, .withdrawn("character"), from: "character"))
        #expect(heard.count == 2)
        #expect(heard.first?.states["glitch.listen"]?.isOn == true)
        #expect(heard.last?.pages.isEmpty == true)
        _ = subscription
    }
}
