import Foundation
import XCTest
@testable import RAVEModuleBus

/// Lines shaped like the Cyberpunk 2077 adapter's (RAVEBridge.reds, RAVEActions.reds,
/// RAVESenses.reds) and the PC relay's own.
private enum Wire {
    static let hello = #"{"op":"hello","gameId":"cyberpunk2077","title":"Cyberpunk 2077","gameVersion":"2.31","adapterVersion":"1.0","mode":"flatscreen","capabilities":["world_presence","lights","screens","quickhacks","subtitles","beams"]}"#
    static let helloNoMode = #"{"op":"hello","gameId":"cyberpunk2077","title":"Cyberpunk 2077"}"#
    static let catalog = #"{"op":"catalog","gameId":"cyberpunk2077","actions":[{"name":"flicker_lights","summary":"Flicker and glitch nearby lights","risk":"cosmetic","cooldown":6},{"name":"quickhack_npc","summary":"Run a quickhack on a hostile NPC","risk":"world","cost":4,"cooldown":6,"parameters":[{"name":"arg","type":"string","choices":["overheat","short_circuit","blind","ping"],"doc":"Which quickhack","required":false}]},{"name":"set_lights","summary":"Shift nearby lights","risk":"cosmetic","cooldown":5,"parameters":[{"name":"arg","choices":["magenta","cyan","reset"]}]},{"summary":"nameless, dropped","risk":"world"}]}"#
    static let state = #"{"op":"state","gameId":"cyberpunk2077","place":"Watson","timeOfDay":"22:15","weather":"Rain","playerHealth":80.000000,"playerMaxHealth":100.000000,"playerResource":14.000000,"playerResourceName":"RAM","wantedLevel":1,"inCombat":false,"inVehicle":true,"inDialogue":false,"inMenu":false,"inCutscene":false,"playerOverrideActive":false,"objective":"Meet the fixer","lookingAt":{"id":"e1","kind":"screen","label":"Diner TV","distance":2.400000,"hostile":false,"details":{"floor":2,"powered":true}},"nearby":[{"id":"e2","kind":"npc","label":"Scavenger","distance":7.5,"hostile":true},{"kind":"no id, dropped"}]}"#
    /// RAVESenses.reds adds the adapter's placement of Glitch as `glitch` (RAVEPresence.reds).
    static let stateSeated = #"{"op":"state","gameId":"cyberpunk2077","playerHealth":100,"inVehicle":true,"nearby":[],"glitch":{"mode":"seat","posture":"sit","vehicle":"car","seat":"seat_front_right","teleporting":false}}"#
    static let dialogue = #"{"op":"event","kind":"dialogue","speaker":"Johnny","text":"Wake up, samurai.","summary":"Johnny: Wake up, samurai.","magnitude":1.000000,"tags":["engram_peer"]}"#
    static let explosion = #"{"op":"event","kind":"explosion","summary":"A car blew up","magnitude":1.400000,"tags":[]}"#
    static let overheard = #"{"op":"event","kind":"overheard","speaker":"Vendor","text":"Nova, choom, preem chrome.","summary":"Vendor: Nova, choom, preem chrome.","magnitude":0.200000,"tags":["overhead"],"metadata":{"lineType":"overhead","duration":3.2}}"#
    static let actionResult = #"{"op":"action_result","requestId":"r-1","action":"flicker_lights","ok":true,"message":"flickered 3 lights"}"#
    static let goodbye = #"{"op":"goodbye"}"#
    static let relayHello = #"{"op":"relay_hello","relay":"RAVEGameBridge","protocol":1,"adapter":false}"#
}

@MainActor
final class RAVEGameBridgeCodecTests: XCTestCase {
    private var now: TimeInterval = 100
    private lazy var bus = RAVEModuleBus(clock: { [unowned self] in self.now })

    // MARK: Decoding

    func testHelloDecodesSessionAndDefaultsModeToFlatscreen() {
        guard case .hello(let session)? = RAVEGameBridgeCodec.decode(Wire.hello, now: 0) else {
            return XCTFail("hello")
        }
        XCTAssertEqual(session.gameID, "cyberpunk2077")
        XCTAssertEqual(session.title, "Cyberpunk 2077")
        XCTAssertEqual(session.mode, .flatscreen)
        XCTAssertTrue(session.connected)
        XCTAssertTrue(session.capabilities.contains("world_presence"))

        guard case .hello(let bare)? = RAVEGameBridgeCodec.decode(Wire.helloNoMode, now: 0) else {
            return XCTFail("hello without mode")
        }
        XCTAssertEqual(bare.mode, .flatscreen, "a hello without a mode is flatscreen, whichever transport carried it")
    }

    func testCatalogKeepsParameters() {
        guard case .catalog(let catalog)? = RAVEGameBridgeCodec.decode(Wire.catalog, now: 0) else {
            return XCTFail("catalog")
        }
        XCTAssertEqual(catalog.gameID, "cyberpunk2077")
        XCTAssertEqual(catalog.actions.map(\.name), ["flicker_lights", "quickhack_npc", "set_lights"])
        let hack = catalog.actions[1]
        XCTAssertEqual(hack.risk, .world)
        XCTAssertEqual(hack.cost, 4)
        // The fixture's "cooldown" keys stand for an older adapter: they decode and are ignored.
        XCTAssertEqual(hack.parameters, [RAVEGameActionParam(
            name: "arg", type: "string", choices: ["overheat", "short_circuit", "blind", "ping"],
            doc: "Which quickhack", required: false)])
        let lights = catalog.actions[2]
        XCTAssertEqual(lights.parameters.first?.choices, ["magenta", "cyan", "reset"])
        XCTAssertEqual(lights.parameters.first?.type, "string")
        XCTAssertTrue(catalog.actions[0].parameters.isEmpty)
    }

    func testStateDecodesFieldsEntitiesAndUnquotedDetails() {
        guard case .state(let state)? = RAVEGameBridgeCodec.decode(Wire.state, now: 0) else {
            return XCTFail("state")
        }
        XCTAssertEqual(state.place, "Watson")
        XCTAssertEqual(state.playerHealth, 80)
        XCTAssertEqual(state.playerResource, 14)
        XCTAssertEqual(state.wantedLevel, 1)
        XCTAssertTrue(state.inVehicle)
        XCTAssertFalse(state.inCombat)
        XCTAssertEqual(state.lookingAt?.id, "e1")
        XCTAssertEqual(state.lookingAt?.distance ?? 0, 2.4, accuracy: 0.001)
        XCTAssertEqual(state.lookingAt?.details, ["floor": "2", "powered": "true"])
        XCTAssertEqual(state.nearby.map(\.id), ["e2"], "an entity without an id is dropped")
        XCTAssertTrue(state.nearby[0].hostile)
    }

    func testStateCarriesTheCharactersPlacement() throws {
        guard case .state(let state)? = RAVEGameBridgeCodec.decode(Wire.stateSeated, now: 0) else {
            return XCTFail("state")
        }
        let placement = try XCTUnwrap(state.placement)
        XCTAssertEqual(placement, RAVEGamePlacement(mode: "seat", posture: .sit, vehicle: "car", seat: "seat_front_right"))
        XCTAssertTrue(placement.posture.isSeated)
        XCTAssertFalse(placement.isHidden)

        guard case .state(let plain)? = RAVEGameBridgeCodec.decode(Wire.state, now: 0) else {
            return XCTFail("state without a placement")
        }
        XCTAssertNil(plain.placement, "an adapter that draws no body sends none")
    }

    func testPlacementIsLenientAboutPostureAndEmptyFields() throws {
        func decode(_ placement: String) -> RAVEGamePlacement? {
            let line = #"{"op":"state","gameId":"g","nearby":[],"#.appending(placement).appending("}")
            guard case .state(let state)? = RAVEGameBridgeCodec.decode(line, now: 0) else { return nil }
            return state.placement
        }
        let walking = try XCTUnwrap(decode(#""placement":{"mode":"beside","posture":"stand","vehicle":"","seat":"","teleporting":true}"#))
        XCTAssertEqual(walking.mode, "beside")
        XCTAssertNil(walking.vehicle, "an empty vehicle is none")
        XCTAssertNil(walking.seat)
        XCTAssertTrue(walking.teleporting)
        XCTAssertNil(walking.drawingReady)
        let reported = try XCTUnwrap(decode(#""glitch":{"mode":"beside","posture":"stand","ready":false}"#))
        XCTAssertEqual(reported.drawingReady, false)
        let ready = try XCTUnwrap(decode(#""glitch":{"mode":"beside","posture":"stand","ready":true}"#))
        XCTAssertEqual(ready.drawingReady, true)
        XCTAssertEqual(decode(#""glitch":{"mode":"roof","posture":"surf"}"#)?.posture, .stand,
                       "a posture this side doesn't know reads as standing")
        XCTAssertNil(decode(#""glitch":{"posture":"sit"}"#), "no mode, no placement")
        XCTAssertNil(decode(#""glitch":"seat""#))
        XCTAssertEqual(decode(#""glitch":{"mode":"hidden","posture":"stand"}"#)?.isHidden, true)
        XCTAssertEqual(RAVEGamePosture.allCases.filter(\.isSeated), [.sit, .perch, .ride])
    }

    func testStateWithoutPlacementStillDecodesFromCodable() throws {
        // A state encoded before the placement existed (a cached snapshot, an older peer).
        let old = #"{"gameID":"g","playerHealth":100,"playerMaxHealth":100,"wantedLevel":0,"inCombat":false,"inVehicle":false,"inDialogue":false,"inMenu":false,"inCutscene":false,"playerOverrideActive":false,"nearby":[],"extra":{}}"#
        let state = try JSONDecoder().decode(RAVEGameState.self, from: Data(old.utf8))
        XCTAssertNil(state.placement)
        var seated = state
        seated.placement = RAVEGamePlacement(mode: "perch", posture: .perch, seat: "ledge")
        let back = try JSONDecoder().decode(RAVEGameState.self, from: JSONEncoder().encode(seated))
        XCTAssertEqual(back, seated)
    }

    func testEventWithoutTimestampIsStampedNow() {
        guard case .event(let event)? = RAVEGameBridgeCodec.decode(Wire.explosion, now: 42) else {
            return XCTFail("event")
        }
        XCTAssertEqual(event.kind, .explosion)
        XCTAssertEqual(event.at, 42)
        XCTAssertEqual(event.magnitude, 1.4, accuracy: 0.001)
        guard case .event(let line)? = RAVEGameBridgeCodec.decode(Wire.dialogue, now: 0) else {
            return XCTFail("dialogue")
        }
        XCTAssertEqual(line.speaker, "Johnny")
        XCTAssertEqual(line.text, "Wake up, samurai.")
        XCTAssertEqual(line.tags, ["engram_peer"])
    }

    func testOverheardKindDecodesWithItsMetadataAndUnknownKindsAreCustom() {
        guard case .event(let line)? = RAVEGameBridgeCodec.decode(Wire.overheard, now: 7) else {
            return XCTFail("overheard")
        }
        XCTAssertEqual(line.kind, .overheard)
        XCTAssertEqual(line.text, "Nova, choom, preem chrome.")
        XCTAssertEqual(line.metadata["lineType"], "overhead")
        XCTAssertEqual(line.metadata["duration"], "3.2", "a number written unquoted is kept as text")
        guard case .event(let future)? = RAVEGameBridgeCodec.decode(
            #"{"op":"event","kind":"some_future_kind","summary":"x"}"#, now: 0) else {
            return XCTFail("future kind")
        }
        XCTAssertEqual(future.kind, .custom)
    }

    func testOverheardLinesGoOnTheirOwnFeedNeverTheEventFeed() {
        var events: [RAVEGameEventKind] = []
        var overheard: [String] = []
        let a = bus.subscribe(RAVEGameFeeds.event) { events.append($0.value.kind) }
        let b = bus.subscribe(RAVEGameFeeds.overheard) { overheard.append($0.value.text ?? "") }
        defer { a.cancel(); b.cancel() }

        XCTAssertEqual(RAVEGameBridgeCodec.ingest(Wire.hello, onto: bus, module: "direct")?.op, "hello")
        XCTAssertEqual(RAVEGameBridgeCodec.ingest(Wire.overheard, onto: bus, module: "direct")?.op, "event")
        XCTAssertEqual(RAVEGameBridgeCodec.ingest(Wire.dialogue, onto: bus, module: "direct")?.op, "event")
        XCTAssertEqual(events, [.dialogue])
        XCTAssertEqual(overheard, ["Nova, choom, preem chrome."])
        XCTAssertEqual(bus.window(RAVEGameFeeds.event, last: 60).count, 1)
        XCTAssertEqual(bus.window(RAVEGameFeeds.overheard, last: 60).count, 1)

        // Kept 30 s: older chatter has nothing left to filter.
        now += 31
        XCTAssertEqual(RAVEGameBridgeCodec.ingest(Wire.overheard, onto: bus, module: "direct")?.op, "event")
        XCTAssertEqual(bus.window(RAVEGameFeeds.overheard, last: 60).count, 1)

        // The digest a model reads never quotes it.
        let digest = RAVEGameDigest.text(bus: bus) ?? ""
        XCTAssertTrue(digest.contains("Wake up, samurai."))
        XCTAssertFalse(digest.contains("preem chrome"))
    }

    func testUnknownOpsAreSkippedNotMalformed() {
        XCTAssertEqual(RAVEGameBridgeCodec.decode(Wire.relayHello, now: 0), .other(op: "relay_hello"))
        XCTAssertEqual(RAVEGameBridgeCodec.decode(#"{"op":"future_thing","x":1}"#, now: 0), .other(op: "future_thing"))
    }

    func testMalformedLinesAreNil() {
        for bad in ["", "not json", "[1,2]", #"{"no":"op"}"#, #"{"op":7}"#, #"{"op":""}"#, #"{"op":"hello""#] {
            XCTAssertNil(RAVEGameBridgeCodec.decode(bad, now: 0), bad)
        }
    }

    // MARK: Splitting a stream

    func testLinesSplitAcrossReadsAreJoined() {
        var splitter = RAVEGameBridgeLineSplitter()
        let bytes = Data((Wire.hello + "\n").utf8)
        let cut = bytes.count / 3
        XCTAssertTrue(splitter.append(bytes.prefix(cut)).isEmpty)
        XCTAssertTrue(splitter.append(bytes.dropFirst(cut).prefix(cut)).isEmpty)
        let lines = splitter.append(bytes.dropFirst(2 * cut))
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.first.flatMap { RAVEGameBridgeCodec.decode($0, now: 0) }?.op, "hello")
        XCTAssertEqual(splitter.bufferedBytes, 0)
    }

    func testCRLFAndSeveralLinesInOneRead() {
        var splitter = RAVEGameBridgeLineSplitter()
        let chunk = Wire.hello + "\r\n" + Wire.catalog + "\r\n\r\n" + Wire.state + "\n" + Wire.dialogue
        let lines = splitter.append(Data(chunk.utf8))
        XCTAssertEqual(lines.map { RAVEGameBridgeCodec.decode($0, now: 0)?.op }, ["hello", "catalog", "state"])
        XCTAssertFalse(lines.contains { $0.last == UInt8(ascii: "\r") })
        XCTAssertEqual(splitter.append(Data("\r\n".utf8)).map { RAVEGameBridgeCodec.decode($0, now: 0)?.op }, ["event"])
    }

    func testOversizedLineIsDroppedWhole() {
        var splitter = RAVEGameBridgeLineSplitter(maxLineBytes: 64)
        let big = #"{"op":"event","summary":""# + String(repeating: "x", count: 200) + #""}"#
        XCTAssertTrue(splitter.append(Data(big.prefix(100).utf8)).isEmpty)
        let lines = splitter.append(Data((big.dropFirst(100) + "\n" + Wire.goodbye + "\n").utf8))
        XCTAssertEqual(lines.map { RAVEGameBridgeCodec.decode($0, now: 0)?.op }, ["goodbye"],
                       "the tail of an oversized line must not be parsed as a line")
        XCTAssertEqual(splitter.overflows, 1)
    }

    func testFrameLinesSplitAWholeFrame() {
        let frame = Data((Wire.state + "\r\n" + Wire.explosion).utf8)
        XCTAssertEqual(RAVEGameBridgeCodec.lines(in: frame).map { RAVEGameBridgeCodec.decode($0, now: 0)?.op },
                       ["state", "event"])
        XCTAssertEqual(RAVEGameBridgeCodec.lines(in: Data(Wire.hello.utf8)).count, 1)
        XCTAssertTrue(RAVEGameBridgeCodec.lines(in: Data(" \r\n\n".utf8)).isEmpty)
    }

    // MARK: Publishing

    func testAMalformedLineBetweenGoodOnesPublishesOnlyTheGoodOnes() {
        var splitter = RAVEGameBridgeLineSplitter()
        let chunk = [Wire.hello, "{garbage", Wire.catalog, Wire.relayHello, Wire.state].joined(separator: "\n") + "\n"
        var failures = 0
        var ops: [String] = []
        for line in splitter.append(Data(chunk.utf8)) {
            if let decoded = RAVEGameBridgeCodec.ingest(line, onto: bus, module: "direct") {
                ops.append(decoded.op)
            } else {
                failures += 1
            }
        }
        XCTAssertEqual(ops, ["hello", "catalog", "relay_hello", "state"])
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(bus.latest(RAVEGameFeeds.session)?.value.title, "Cyberpunk 2077")
        XCTAssertEqual(bus.latest(RAVEGameFeeds.catalog)?.value.actions.count, 3)
        XCTAssertEqual(bus.latest(RAVEGameFeeds.state)?.value.place, "Watson")
    }

    func testGoodbyeEndsOnlyThisTransportsSession() {
        var heard: [Bool] = []
        let sub = bus.subscribe(RAVEGameFeeds.session) { heard.append($0.value.connected) }
        defer { sub.cancel() }

        // No hello yet: nothing to end, and nothing of anyone else's is touched.
        XCTAssertEqual(RAVEGameBridgeCodec.ingest(Wire.goodbye, onto: bus, module: "direct")?.op, "goodbye")
        XCTAssertNil(bus.latest(RAVEGameFeeds.session))
        XCTAssertEqual(heard, [])

        bus.register(RAVEBusAction(id: RAVEGameActionID.invoke, module: "direct", summary: "x")) { _ in .done(nil) }
        RAVEGameBridgeCodec.ingest(Wire.hello, onto: bus, module: "relay")
        RAVEGameBridgeCodec.ingest(Wire.goodbye, onto: bus, module: "direct")
        XCTAssertEqual(bus.latest(RAVEGameFeeds.session)?.value.connected, true, "another transport's session stays")
        XCTAssertEqual(bus.registeredModule(for: RAVEGameActionID.invoke), "direct",
                       "a goodbye never retires the transport's own actions")

        RAVEGameBridgeCodec.ingest(Wire.goodbye, onto: bus, module: "relay")
        XCTAssertEqual(bus.latest(RAVEGameFeeds.session)?.value.connected, false)
        XCTAssertEqual(heard, [true, false])
    }

    func testDisconnectBeforeRetireTellsReaders() {
        var heard: [Bool] = []
        let sub = bus.subscribe(RAVEGameFeeds.session) { heard.append($0.value.connected) }
        defer { sub.cancel() }
        RAVEGameBridgeCodec.ingest(Wire.hello, onto: bus, module: "relay")
        XCTAssertTrue(RAVEGameBridgeCodec.publishDisconnected(onto: bus, module: "relay"))
        XCTAssertFalse(RAVEGameBridgeCodec.publishDisconnected(onto: bus, module: "relay"), "already disconnected")
        bus.retire(module: "relay")
        XCTAssertEqual(heard, [true, false])
        XCTAssertNil(bus.latest(RAVEGameFeeds.session))
        XCTAssertNil(RAVEGameDigest.text(bus: bus))
        XCTAssertFalse(RAVEGameBridgeCodec.publishDisconnected(onto: bus, module: "relay"), "nothing left to end")
    }

    func testRegisteredModuleNamesTheOwnerEvenWhenUnavailable() {
        XCTAssertNil(bus.registeredModule(for: RAVEGameActionID.invoke))
        bus.register(RAVEBusAction(id: RAVEGameActionID.invoke, module: "relay", summary: "x"),
                     isAvailable: { false }) { _ in .done(nil) }
        XCTAssertEqual(bus.registeredModule(for: RAVEGameActionID.invoke), "relay")
        XCTAssertTrue(bus.availableActions().isEmpty)
        bus.retire(module: "relay")
        XCTAssertNil(bus.registeredModule(for: RAVEGameActionID.invoke))
    }

    // MARK: Encoding

    func testEncodedLinesAreSingleLineJSON() throws {
        let lines = [
            RAVEGameBridgeCodec.clientHello(client: "spatial-ai-character"),
            RAVEGameBridgeCodec.refreshState,
            try XCTUnwrap(RAVEGameBridgeCodec.action(requestID: "r", action: "quickhack_npc", target: "e2",
                                                     arg: "overheat", requester: "cohost")),
            try XCTUnwrap(RAVEGameBridgeCodec.presence(RAVEGamePresence(subtitle: "Line one\nline two",
                                                                        subtitleDuration: 3, lookTarget: "e1"))),
        ]
        for line in lines {
            XCTAssertFalse(line.contains("\n"), line)
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            XCTAssertNotNil(object["op"] as? String)
        }
        let action = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String: Any])
        XCTAssertEqual(action["arg"] as? String, "overheat")
        XCTAssertEqual(action["target"] as? String, "e2")
        let bare = try XCTUnwrap(RAVEGameBridgeCodec.action(requestID: "r", action: "flicker_lights", target: "",
                                                            arg: nil, requester: "cohost"))
        XCTAssertFalse(bare.contains("target"))
        XCTAssertFalse(bare.contains("arg"))
    }
}
