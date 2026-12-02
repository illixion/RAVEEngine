//
//  RAVEGameVocabulary.swift
//  RAVEModuleBus
//
//  Universal, engine-agnostic vocabulary for a live game adapter bridged into
//  the shared process (or a standalone companion). Any game mod (REDengine,
//  Source/Northstar, Unity, Unreal) speaks the same events, state snapshots,
//  risk-classed action catalog, and character presence updates, so the
//  co-host's brain, memory, directors and safety filter stay completely
//  game-agnostic.
//

import Foundation

public enum RAVEGameRiskClass: String, Codable, Sendable, Equatable, CaseIterable {
    /// Visual or audio flair: lights, horns, radio, screen takeovers, visual FX.
    case cosmetic
    /// Interactive gameplay changes within budgets: doors, barrels, quickhacks, props.
    case world
    /// Quest/save-affecting actions. Which classes a model is offered is the reader's
    /// setting (the character offers every class by default).
    case story
}

public enum RAVEGameMode: String, Codable, Sendable, Equatable {
    case vr
    case flatscreen
    case sandbox
}

/// Active game session advertised by the bridge when an adapter connects.
public struct RAVEGameSession: Codable, Sendable, Equatable {
    public var gameID: String
    public var title: String
    public var gameVersion: String
    public var adapterVersion: String
    public var mode: RAVEGameMode
    public var connected: Bool
    public var capabilities: [String]

    public init(gameID: String, title: String, gameVersion: String = "",
                adapterVersion: String = "1.0", mode: RAVEGameMode = .flatscreen,
                connected: Bool = true, capabilities: [String] = []) {
        self.gameID = gameID
        self.title = title
        self.gameVersion = gameVersion
        self.adapterVersion = adapterVersion
        self.mode = mode
        self.connected = connected
        self.capabilities = capabilities
    }
}

public enum RAVEGameEventKind: String, Codable, Sendable, Equatable, CaseIterable {
    case dialogue
    case damageTaken
    case damageDealt
    case kill
    case death
    case explosion
    case objective
    case place
    case item
    case money
    case wanted
    case vehicle
    case phoneCall
    case message
    case stealthSpotted
    case statusEffect
    case sceneChange
    case custom
    /// Speech the player could hear that isn't meant for them (crowd chatter, radio, TV, a
    /// bark far away): every subtitle line the game shows that isn't `dialogue`. Only for
    /// telling game audio from the person's own voice in a microphone. The codec puts it on
    /// `RAVEGameFeeds.overheard`, never on `event`, so no reader reacts to it, remembers it or
    /// hands it to a model.
    case overheard
}

/// One timestamped event reported by a game adapter.
public struct RAVEGameEvent: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var at: TimeInterval
    public var kind: RAVEGameEventKind
    public var speaker: String?
    public var text: String?
    public var summary: String
    public var tags: [String]
    public var magnitude: Float
    public var metadata: [String: String]

    public init(id: String = UUID().uuidString, at: TimeInterval = 0,
                kind: RAVEGameEventKind, speaker: String? = nil, text: String? = nil,
                summary: String, tags: [String] = [], magnitude: Float = 1,
                metadata: [String: String] = [:]) {
        self.id = id
        self.at = at
        self.kind = kind
        self.speaker = speaker
        self.text = text
        self.summary = summary
        self.tags = tags
        self.magnitude = magnitude
        self.metadata = metadata
    }
}

/// A nearby entity with a stable adapter-owned identifier (never model-invented coordinates).
public struct RAVEGameEntityRef: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: String
    public var label: String
    public var distance: Float
    public var hostile: Bool
    public var isQuest: Bool
    public var details: [String: String]

    public init(id: String, kind: String, label: String, distance: Float = 0,
                hostile: Bool = false, isQuest: Bool = false, details: [String: String] = [:]) {
        self.id = id
        self.kind = kind
        self.label = label
        self.distance = distance
        self.hostile = hostile
        self.isQuest = isQuest
        self.details = details
    }
}

/// How a game adapter has posed the character's in-world body.
public enum RAVEGamePosture: String, Codable, Sendable, Equatable, CaseIterable {
    case stand
    /// In a seat (a car's passenger seat).
    case sit
    /// On an edge with the legs hanging over it (a ledge, a railing, a parked car's roof).
    case perch
    /// Hovering: no ground under the spot, or close in front of the player's view.
    case fly
    /// Riding on a vehicle rather than in a seat (behind the rider on a bike, on a roof or hood).
    case ride

    /// Resting on something: a seat, an edge, a vehicle.
    public var isSeated: Bool { self == .sit || self == .perch || self == .ride }
}

/// Where a game adapter put the character's in-world body and how it is posed, so a renderer
/// elsewhere (the headset's rig, a stream feed) can pose to match. Sent in the state snapshot
/// as `placement`; the Cyberpunk 2077 adapter names it `glitch`.
public struct RAVEGamePlacement: Codable, Sendable, Equatable {
    /// Adapter-defined: Cyberpunk's are `beside`, `perch`, `seat`, `pillion`, `roof`, `hood`,
    /// `frontstage`, `fly` and `hidden`.
    public var mode: String
    public var posture: RAVEGamePosture
    /// The kind of vehicle it rides ("car", "bike"); nil on foot.
    public var vehicle: String?
    /// The seat slot or surface: "seat_front_right", "pillion", "roof", "hood", "ledge", "car_roof".
    public var seat: String?
    /// Mid-teleport (the adapter is flickering it from one spot to the next).
    public var teleporting: Bool
    /// Whether the adapter's own drawing is attached and ready. nil means the protocol
    /// does not report readiness, so older peers keep the capability's existing behavior.
    public var drawingReady: Bool?

    public init(mode: String, posture: RAVEGamePosture = .stand, vehicle: String? = nil,
                seat: String? = nil, teleporting: Bool = false, drawingReady: Bool? = nil) {
        self.mode = mode
        self.posture = posture
        self.vehicle = vehicle
        self.seat = seat
        self.teleporting = teleporting
        self.drawingReady = drawingReady
    }

    /// Out of sight in the game (a scene, a menu, photo mode).
    public var isHidden: Bool { mode == "hidden" }
}

/// Bounded snapshot of the player's current situation in the game world.
public struct RAVEGameState: Codable, Sendable, Equatable {
    public var gameID: String
    public var place: String?
    public var timeOfDay: String?
    public var weather: String?
    public var playerHealth: Float
    public var playerMaxHealth: Float
    public var playerResource: Float?
    public var playerResourceName: String?
    public var wantedLevel: Int
    public var inCombat: Bool
    public var inVehicle: Bool
    public var inDialogue: Bool
    public var inMenu: Bool
    public var inCutscene: Bool
    /// True when the player is temporarily replaced by another character / flashback.
    public var playerOverrideActive: Bool
    public var objective: String?
    public var lookingAt: RAVEGameEntityRef?
    public var nearby: [RAVEGameEntityRef]
    public var extra: [String: String]
    /// Where the adapter placed the character's in-world body, when it draws one.
    public var placement: RAVEGamePlacement?

    public init(gameID: String, place: String? = nil, timeOfDay: String? = nil,
                weather: String? = nil, playerHealth: Float = 100, playerMaxHealth: Float = 100,
                playerResource: Float? = nil, playerResourceName: String? = nil,
                wantedLevel: Int = 0, inCombat: Bool = false, inVehicle: Bool = false,
                inDialogue: Bool = false, inMenu: Bool = false, inCutscene: Bool = false,
                playerOverrideActive: Bool = false, objective: String? = nil,
                lookingAt: RAVEGameEntityRef? = nil, nearby: [RAVEGameEntityRef] = [],
                extra: [String: String] = [:], placement: RAVEGamePlacement? = nil) {
        self.gameID = gameID
        self.place = place
        self.timeOfDay = timeOfDay
        self.weather = weather
        self.playerHealth = playerHealth
        self.playerMaxHealth = playerMaxHealth
        self.playerResource = playerResource
        self.playerResourceName = playerResourceName
        self.wantedLevel = wantedLevel
        self.inCombat = inCombat
        self.inVehicle = inVehicle
        self.inDialogue = inDialogue
        self.inMenu = inMenu
        self.inCutscene = inCutscene
        self.playerOverrideActive = playerOverrideActive
        self.objective = objective
        self.lookingAt = lookingAt
        self.nearby = nearby
        self.extra = extra
        self.placement = placement
    }

    /// True when autonomous banter or actions should stay quiet so scenes/menus aren't stepped on.
    public var shouldHoldAutonomy: Bool {
        inDialogue || inMenu || inCutscene || playerOverrideActive
    }
}

public struct RAVEGameActionParam: Codable, Sendable, Equatable {
    public var name: String
    public var type: String
    public var choices: [String]?
    public var doc: String
    public var required: Bool

    public init(name: String, type: String = "string", choices: [String]? = nil,
                doc: String = "", required: Bool = false) {
        self.name = name
        self.type = type
        self.choices = choices
        self.doc = doc
        self.required = required
    }
}

/// Self-describing verb published by a game adapter. There is deliberately no
/// cooldown: any action may run again at once (spectacle over balance), and a
/// `cooldown` key an adapter still sends is ignored.
public struct RAVEGameActionSpec: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public var name: String
    public var summary: String
    public var risk: RAVEGameRiskClass
    public var cost: Float?
    public var parameters: [RAVEGameActionParam]

    public init(name: String, summary: String, risk: RAVEGameRiskClass = .cosmetic,
                cost: Float? = nil,
                parameters: [RAVEGameActionParam] = []) {
        self.name = name
        self.summary = summary
        self.risk = risk
        self.cost = cost
        self.parameters = parameters
    }
}

public struct RAVEGameActionCatalog: Codable, Sendable, Equatable {
    public var gameID: String
    public var actions: [RAVEGameActionSpec]

    public init(gameID: String, actions: [RAVEGameActionSpec]) {
        self.gameID = gameID
        self.actions = actions
    }
}

public struct RAVEGameActionResult: Codable, Sendable, Equatable {
    public var requestID: String
    public var action: String
    public var ok: Bool
    public var message: String

    public init(requestID: String, action: String, ok: Bool, message: String) {
        self.requestID = requestID
        self.action = action
        self.ok = ok
        self.message = message
    }
}

/// Live presence state published by the character module so an in-game avatar /
/// hologram, screen takeover, subtitles, and voice-reactive lights stay in sync.
public struct RAVEGamePresence: Codable, Sendable, Equatable {
    public var visible: Bool
    public var stance: String
    public var expression: String
    public var mood: String
    public var mouthOpen: Float
    public var speaking: Bool
    public var subtitle: String?
    public var subtitleDuration: TimeInterval
    public var anchorMode: String
    public var lookTarget: String?
    public var glitchIntensity: Float

    public init(visible: Bool = true, stance: String = "peek", expression: String = "happy",
                mood: String = "playful", mouthOpen: Float = 0, speaking: Bool = false,
                subtitle: String? = nil, subtitleDuration: TimeInterval = 0,
                anchorMode: String = "auto", lookTarget: String? = nil,
                glitchIntensity: Float = 0.25) {
        self.visible = visible
        self.stance = stance
        self.expression = expression
        self.mood = mood
        self.mouthOpen = mouthOpen
        self.speaking = speaking
        self.subtitle = subtitle
        self.subtitleDuration = subtitleDuration
        self.anchorMode = anchorMode
        self.lookTarget = lookTarget
        self.glitchIntensity = glitchIntensity
    }
}

public enum RAVEGameFeeds {
    public static let session = RAVEFeedKey<RAVEGameSession>("game.session", privacy: .open)
    public static let event = RAVEFeedKey<RAVEGameEvent>(
        "game.event", privacy: .personalText, retention: 180, retainedLimit: 200)
    /// `.overheard` lines (crowd chatter, radio, TV, far barks), apart from `event` so they never
    /// crowd its window, the digest or a memory. For a microphone filter only; kept 30 s.
    public static let overheard = RAVEFeedKey<RAVEGameEvent>(
        "game.overheard", privacy: .personalText, retention: 30, retainedLimit: 128)
    public static let state = RAVEFeedKey<RAVEGameState>(
        "game.state", privacy: .personalText, minInterval: 0.25)
    public static let catalog = RAVEFeedKey<RAVEGameActionCatalog>("game.catalog", privacy: .open)
    public static let actionResult = RAVEFeedKey<RAVEGameActionResult>(
        "game.actionResult", privacy: .open, retention: 60, retainedLimit: 64)
    /// Character → game adapter live presence (stance, mouth, expression, subtitle).
    public static let presence = RAVEFeedKey<RAVEGamePresence>(
        "game.presence", privacy: .open, minInterval: 0.03)
    /// A transport that carries the bridge into this process (Longwave's PCVR relay): attached
    /// or not, with its counters. Rate-limited; attach and detach are forced through.
    public static let transport = RAVEFeedKey<RAVEGameTransportStatus>(
        "game.transport", privacy: .open, minInterval: 1)
}

public enum RAVEGameActionID {
    /// Invoke a game-published catalog action: `name` (required), `target` (optional), `arg` (optional).
    public static let invoke = "game.invoke"
    /// Request a fresh state snapshot from the adapter.
    public static let refreshState = "game.refreshState"
}

/// Turns the current `game.*` bus feeds into compact context lines for a model turn.
public enum RAVEGameDigest {
    @MainActor
    public static func text(
        bus: RAVEModuleBus,
        lastSeconds: TimeInterval = 90,
        maxEvents: Int = 14,
        allowedRisks: Set<RAVEGameRiskClass> = [.cosmetic, .world]
    ) -> String? {
        guard let session = bus.latest(RAVEGameFeeds.session)?.value, session.connected else {
            return nil
        }
        var lines: [String] = []
        var header = "Playing: \(session.title) (\(session.mode.rawValue))"
        if !session.gameVersion.isEmpty { header += " v\(session.gameVersion)" }
        lines.append(header)

        if let state = bus.latest(RAVEGameFeeds.state)?.value {
            var parts: [String] = []
            if let place = state.place, !place.isEmpty { parts.append("at \(place)") }
            if let tod = state.timeOfDay, !tod.isEmpty { parts.append(tod) }
            if let weather = state.weather, !weather.isEmpty { parts.append(weather) }
            let hpPct = state.playerMaxHealth > 0
                ? Int((state.playerHealth / state.playerMaxHealth * 100).rounded())
                : Int(state.playerHealth.rounded())
            parts.append("HP \(hpPct)%")
            if let res = state.playerResource, let name = state.playerResourceName {
                parts.append("\(name) \(Int(res.rounded()))")
            }
            if state.wantedLevel > 0 { parts.append("wanted \(state.wantedLevel)") }
            if state.inCombat { parts.append("in combat") }
            if state.inVehicle { parts.append("in vehicle") }
            if state.inDialogue { parts.append("in dialogue") }
            if state.inCutscene { parts.append("in cutscene") }
            if state.playerOverrideActive { parts.append("player override active") }
            if !parts.isEmpty {
                lines.append("State: " + parts.joined(separator: ", "))
            }
            if let obj = state.objective, !obj.isEmpty {
                lines.append("Objective: \(obj)")
            }
            if let body = state.placement, !body.isHidden {
                var spot = body.mode
                if let seat = body.seat, !seat.isEmpty { spot += ", \(seat)" }
                if let vehicle = body.vehicle, !vehicle.isEmpty { spot += " of the \(vehicle)" }
                lines.append("Your body in the game: \(body.posture.rawValue) (\(spot))")
            }
            if let look = state.lookingAt {
                lines.append("Looking at: \(look.label) [\(look.kind), id=\(look.id), \(String(format: "%.1fm", look.distance))\(look.hostile ? ", hostile" : "")]")
            }
            if !state.nearby.isEmpty {
                let sample = state.nearby.prefix(8).map { e in
                    "\(e.label) (\(e.kind), id=\(e.id), \(String(format: "%.0fm", e.distance))\(e.hostile ? ", hostile" : ""))"
                }
                lines.append("Nearby: " + sample.joined(separator: "; "))
            }
        }

        // Overheard speech is for a microphone filter, never a model: skipped even if a
        // publisher put it on the event feed.
        let events = bus.window(RAVEGameFeeds.event, last: lastSeconds).map(\.value).filter { $0.kind != .overheard }
        if !events.isEmpty {
            var seen = Set<String>()
            let recent = events.suffix(maxEvents).filter { ev in
                seen.insert("\(ev.kind.rawValue)|\(ev.speaker ?? "")|\(ev.text ?? ev.summary)").inserted
            }
            lines.append("Recent game events:")
            for ev in recent {
                if ev.kind == .dialogue, let text = ev.text, !text.isEmpty {
                    let who = ev.speaker.flatMap { $0.isEmpty ? nil : $0 } ?? "Voice"
                    lines.append("  [\(who)] \(text)")
                } else {
                    lines.append("  - \(ev.summary)")
                }
            }
        }

        if let catalog = bus.latest(RAVEGameFeeds.catalog)?.value {
            let permitted = catalog.actions.filter { allowedRisks.contains($0.risk) }
            if !permitted.isEmpty {
                let names = permitted.map { spec -> String in
                    if let cost = spec.cost, cost > 0 {
                        return "\(spec.name) (\(spec.risk.rawValue), cost \(Int(cost))): \(spec.summary)"
                    }
                    return "\(spec.name) (\(spec.risk.rawValue)): \(spec.summary)"
                }
                lines.append("Game actions you can trigger:\n  " + names.joined(separator: "\n  "))
            }
        }

        return lines.joined(separator: "\n")
    }
}
