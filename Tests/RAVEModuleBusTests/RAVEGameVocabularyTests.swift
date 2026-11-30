import Foundation
import XCTest
@testable import RAVEModuleBus

@MainActor
final class RAVEGameVocabularyTests: XCTestCase {
    func testDigestIncludesSessionStateEventsAndPermittedCatalogActions() {
        var now: TimeInterval = 100
        let bus = RAVEModuleBus(clock: { now })

        bus.publish(RAVEGameFeeds.session, RAVEGameSession(
            gameID: "demo",
            title: "Neon City",
            gameVersion: "2.5",
            mode: .vr,
            connected: true,
            capabilities: ["lights", "screens", "actions"]
        ), from: "bridge")

        bus.publish(RAVEGameFeeds.state, RAVEGameState(
            gameID: "demo",
            place: "Watson",
            timeOfDay: "22:15",
            weather: "Rain",
            playerHealth: 80,
            playerMaxHealth: 100,
            playerResource: 14,
            playerResourceName: "RAM",
            wantedLevel: 1,
            inCombat: false,
            objective: "Meet contact at the diner",
            lookingAt: RAVEGameEntityRef(id: "tv-1", kind: "screen", label: "Diner TV", distance: 2.4),
            nearby: [
                RAVEGameEntityRef(id: "light-1", kind: "light", label: "Street Lamp", distance: 4.0)
            ]
        ), from: "bridge")

        now += 1
        bus.publish(RAVEGameFeeds.event, RAVEGameEvent(
            at: now,
            kind: .dialogue,
            speaker: "Rockerboy",
            text: "Wake up.",
            summary: "Rockerboy spoke"
        ), from: "bridge")

        bus.publish(RAVEGameFeeds.catalog, RAVEGameActionCatalog(gameID: "demo", actions: [
            RAVEGameActionSpec(name: "flicker_lights", summary: "Flicker nearby lights", risk: .cosmetic),
            RAVEGameActionSpec(name: "quickhack_npc", summary: "Run a quickhack", risk: .world, cost: 4),
            RAVEGameActionSpec(name: "skip_quest", summary: "Advance quest stage", risk: .story),
        ]), from: "bridge")

        let text = RAVEGameDigest.text(bus: bus, allowedRisks: [.cosmetic, .world])
        XCTAssertNotNil(text)
        XCTAssertTrue(text!.contains("Playing: Neon City (vr) v2.5"))
        XCTAssertTrue(text!.contains("Watson"))
        XCTAssertTrue(text!.contains("HP 80%"))
        XCTAssertTrue(text!.contains("RAM 14"))
        XCTAssertTrue(text!.contains("[Rockerboy] Wake up."))
        XCTAssertTrue(text!.contains("flicker_lights"))
        XCTAssertTrue(text!.contains("quickhack_npc"))
        XCTAssertFalse(text!.contains("skip_quest"), "story-risk actions must be filtered out")
    }

    func testDigestSaysWhereTheCharactersGameBodyIs() {
        let bus = RAVEModuleBus()
        bus.publish(RAVEGameFeeds.session, RAVEGameSession(gameID: "demo", title: "Neon City"), from: "bridge")
        bus.publish(RAVEGameFeeds.state, RAVEGameState(
            gameID: "demo", inVehicle: true,
            placement: RAVEGamePlacement(mode: "seat", posture: .sit, vehicle: "car", seat: "seat_front_right")), from: "bridge")
        let text = RAVEGameDigest.text(bus: bus) ?? ""
        XCTAssertTrue(text.contains("Your body in the game: sit (seat, seat_front_right of the car)"), text)

        bus.publish(RAVEGameFeeds.state, RAVEGameState(
            gameID: "demo", placement: RAVEGamePlacement(mode: "hidden")), from: "bridge", force: true)
        XCTAssertFalse((RAVEGameDigest.text(bus: bus) ?? "").contains("Your body"), "a hidden body isn't mentioned")
    }

    func testDigestNilWhenDisconnected() {
        let bus = RAVEModuleBus()
        bus.publish(RAVEGameFeeds.session, RAVEGameSession(gameID: "demo", title: "Neon City", connected: false), from: "bridge")
        XCTAssertNil(RAVEGameDigest.text(bus: bus))
    }

    func testAutonomyGateRespectsDialogueMenuCutsceneAndOverride() {
        var state = RAVEGameState(gameID: "demo")
        XCTAssertFalse(state.shouldHoldAutonomy)
        state.inDialogue = true
        XCTAssertTrue(state.shouldHoldAutonomy)
        state.inDialogue = false
        state.playerOverrideActive = true
        XCTAssertTrue(state.shouldHoldAutonomy)
    }
}
