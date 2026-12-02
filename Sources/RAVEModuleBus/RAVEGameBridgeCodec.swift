//
//  RAVEGameBridgeCodec.swift
//  RAVEModuleBus
//
//  The RAVEGameBridge wire format: newline-delimited JSON lines between a PC
//  relay (which fronts the game adapter) and a headset client. Every transport
//  that carries it into this process uses this one codec, so the feeds read
//  the same whichever way the game arrived: the character's direct LAN client
//  (TCP :9524) and Longwave's PCVR relay (0x1C frames on its control link).
//
//  PC → headset ops: `hello`, `goodbye`, `catalog`, `state`, `event`,
//  `action_result`. Anything else that is valid JSON with an `op` (the relay's
//  own `relay_hello`, an op from a newer adapter) is skipped, not an error.
//  An event whose `kind` this side doesn't know decodes as `custom`; an
//  `overheard` event is published on `RAVEGameFeeds.overheard`, not `event`.
//  Headset → PC: `client_hello`, `refresh_state`, `action`, `presence`.
//
//  Decoding is lenient where adapters differ (`gameId` or `gameID`; numbers
//  and booleans in string maps are written as text) and strict about shape:
//  a line that is not a JSON object with a string `op` is malformed.
//

import Foundation

/// One decoded line from the PC side.
public enum RAVEGameBridgeLine: Sendable, Equatable {
    case hello(RAVEGameSession)
    case goodbye
    case catalog(RAVEGameActionCatalog)
    case state(RAVEGameState)
    case event(RAVEGameEvent)
    case actionResult(RAVEGameActionResult)
    /// A well-formed line this side has no use for (`relay_hello`, a newer op). Skipped.
    case other(op: String)

    /// The line's `op`, as sent.
    public var op: String {
        switch self {
        case .hello: "hello"
        case .goodbye: "goodbye"
        case .catalog: "catalog"
        case .state: "state"
        case .event: "event"
        case .actionResult: "action_result"
        case .other(let op): op
        }
    }
}

/// The status a transport publishes on `RAVEGameFeeds.transport` while it carries the game
/// bridge into this process: whether it is attached, and its counters for a debug endpoint.
/// A transport that is attached takes precedence over the direct LAN client, which steps
/// aside until it detaches, so one game is never published twice.
public struct RAVEGameTransportStatus: Codable, Sendable, Equatable {
    /// Who carries it ("longwave.pcvr").
    public var transport: String
    public var attached: Bool
    /// Frames (or reads) that arrived, and the lines in them.
    public var framesReceived: Int
    public var linesReceived: Int
    /// Lines that were not a JSON object with an `op`.
    public var parseFailures: Int
    /// Well-formed lines with an op this side skips (`relay_hello`).
    public var ignoredLines: Int
    public var linesSent: Int
    /// The last op that arrived; code-defined.
    public var lastOp: String?
    /// The bus clock when it attached.
    public var attachedAt: TimeInterval?

    public init(transport: String, attached: Bool, framesReceived: Int = 0, linesReceived: Int = 0,
                parseFailures: Int = 0, ignoredLines: Int = 0, linesSent: Int = 0,
                lastOp: String? = nil, attachedAt: TimeInterval? = nil) {
        self.transport = transport
        self.attached = attached
        self.framesReceived = framesReceived
        self.linesReceived = linesReceived
        self.parseFailures = parseFailures
        self.ignoredLines = ignoredLines
        self.linesSent = linesSent
        self.lastOp = lastOp
        self.attachedAt = attachedAt
    }
}

public enum RAVEGameBridgeCodec {

    // MARK: Decoding

    /// Decodes one line (without its newline; surrounding whitespace is fine). Nil when it
    /// is not a JSON object with a string `op`. `now` stamps an event that carries no `at`.
    public static func decode(_ line: Data, now: TimeInterval) -> RAVEGameBridgeLine? {
        guard let raw = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let op = raw["op"] as? String, !op.isEmpty else {
            return nil
        }
        switch op {
        case "hello":
            return .hello(RAVEGameSession(
                gameID: gameID(raw),
                title: raw["title"] as? String ?? "Unknown Game",
                gameVersion: raw["gameVersion"] as? String ?? "",
                adapterVersion: raw["adapterVersion"] as? String ?? "1.0",
                mode: (raw["mode"] as? String).flatMap(RAVEGameMode.init(rawValue:)) ?? .flatscreen,
                connected: true,
                capabilities: raw["capabilities"] as? [String] ?? []))
        case "goodbye":
            return .goodbye
        case "catalog":
            let items = raw["actions"] as? [[String: Any]] ?? []
            return .catalog(RAVEGameActionCatalog(gameID: gameID(raw), actions: items.compactMap(actionSpec)))
        case "state":
            return .state(state(raw))
        case "event":
            let kind = (raw["kind"] as? String).flatMap(RAVEGameEventKind.init(rawValue:)) ?? .custom
            let text = raw["text"] as? String
            let speaker = raw["speaker"] as? String
            let summary = raw["summary"] as? String
                ?? (text.map { t in speaker.map { "\($0): \(t)" } ?? t } ?? kind.rawValue)
            return .event(RAVEGameEvent(
                id: raw["id"] as? String ?? UUID().uuidString,
                at: number(raw["at"]) ?? now,
                kind: kind,
                speaker: speaker,
                text: text,
                summary: summary,
                tags: raw["tags"] as? [String] ?? [],
                magnitude: number(raw["magnitude"]).map(Float.init) ?? 1,
                metadata: strings(raw["metadata"])))
        case "action_result":
            return .actionResult(RAVEGameActionResult(
                requestID: raw["requestId"] as? String ?? raw["requestID"] as? String ?? "",
                action: raw["action"] as? String ?? "",
                ok: raw["ok"] as? Bool ?? false,
                message: raw["message"] as? String ?? ""))
        default:
            return .other(op: op)
        }
    }

    public static func decode(_ line: String, now: TimeInterval) -> RAVEGameBridgeLine? {
        decode(Data(line.utf8), now: now)
    }

    /// The lines in one whole frame (a 0x1C payload may hold one line or several, with or
    /// without a trailing newline): split on LF, a CR before it dropped, blank lines skipped.
    public static func lines(in frame: Data) -> [Data] {
        frame.split(separator: newline, omittingEmptySubsequences: true).compactMap { piece in
            let trimmed = trimCR(Data(piece))
            return isBlank(trimmed) ? nil : trimmed
        }
    }

    // MARK: Publishing

    /// Decodes `line` and publishes it on `bus` as `module`. Returns what it was, or nil
    /// when it was malformed (nothing is published then).
    @MainActor
    @discardableResult
    public static func ingest(_ line: Data, onto bus: RAVEModuleBus, module: String) -> RAVEGameBridgeLine? {
        guard let decoded = decode(line, now: bus.now) else { return nil }
        publish(decoded, onto: bus, module: module)
        return decoded
    }

    @MainActor
    @discardableResult
    public static func ingest(_ line: String, onto bus: RAVEModuleBus, module: String) -> RAVEGameBridgeLine? {
        ingest(Data(line.utf8), onto: bus, module: module)
    }

    /// Puts one decoded line on the bus as `module`.
    @MainActor
    public static func publish(_ line: RAVEGameBridgeLine, onto bus: RAVEModuleBus, module: String) {
        switch line {
        case .hello(let session):
            bus.publish(RAVEGameFeeds.session, session, from: module, force: true)
        case .goodbye:
            // Only this transport's own session ends; a goodbye with no hello before it
            // (or after another transport took over) changes nothing.
            publishDisconnected(onto: bus, module: module)
        case .catalog(let catalog):
            bus.publish(RAVEGameFeeds.catalog, catalog, from: module, force: true)
        case .state(let state):
            bus.publish(RAVEGameFeeds.state, state, from: module)
        case .event(let event) where event.kind == .overheard:
            // Filter-only speech: its own feed, so `event` readers never see it.
            bus.publish(RAVEGameFeeds.overheard, event, from: module, force: true)
        case .event(let event):
            bus.publish(RAVEGameFeeds.event, event, from: module, force: true)
        case .actionResult(let result):
            bus.publish(RAVEGameFeeds.actionResult, result, from: module, force: true)
        case .other:
            break
        }
    }

    /// Republishes `module`'s connected session as disconnected, so readers hear the game
    /// went away (`retire` alone tells no one). Call it before `retire(module:)` when a
    /// transport drops or detaches. False when the newest session is not `module`'s or is
    /// already disconnected.
    @MainActor
    @discardableResult
    public static func publishDisconnected(onto bus: RAVEModuleBus, module: String) -> Bool {
        guard let sample = bus.latest(RAVEGameFeeds.session), sample.publisher == module,
              sample.value.connected else { return false }
        var ended = sample.value
        ended.connected = false
        bus.publish(RAVEGameFeeds.session, ended, from: module, force: true)
        return true
    }

    // MARK: Encoding (headset → PC)

    /// The first line a client sends; the relay answers by replaying its cached hello,
    /// catalog and state.
    public static func clientHello(client: String, protocolVersion: Int = 1) -> String {
        encode(["op": "client_hello", "client": client, "protocol": protocolVersion])
            ?? #"{"op":"client_hello","protocol":1}"#
    }

    public static let refreshState = #"{"op":"refresh_state"}"#

    public static func action(requestID: String, action: String, target: String?, arg: String?,
                              requester: String) -> String? {
        var object: [String: Any] = ["op": "action", "requestId": requestID, "action": action,
                                     "requester": requester]
        if let target, !target.isEmpty { object["target"] = target }
        if let arg, !arg.isEmpty { object["arg"] = arg }
        return encode(object)
    }

    public static func presence(_ presence: RAVEGamePresence) -> String? {
        var object: [String: Any] = [
            "op": "presence",
            "visible": presence.visible,
            "stance": presence.stance,
            "expression": presence.expression,
            "mood": presence.mood,
            "mouthOpen": Double(presence.mouthOpen),
            "speaking": presence.speaking,
            "anchorMode": presence.anchorMode,
            "glitchIntensity": Double(presence.glitchIntensity),
        ]
        if let subtitle = presence.subtitle, !subtitle.isEmpty {
            object["subtitle"] = subtitle
            object["subtitleDuration"] = presence.subtitleDuration
        }
        if let look = presence.lookTarget, !look.isEmpty { object["lookTarget"] = look }
        return encode(object)
    }

    // MARK: Internals

    static let newline = UInt8(ascii: "\n")
    static let carriageReturn = UInt8(ascii: "\r")

    static func trimCR(_ data: Data) -> Data {
        data.last == carriageReturn ? Data(data.dropLast()) : data
    }

    static func isBlank(_ data: Data) -> Bool {
        data.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D || $0 == 0x0A }
    }

    private static func encode(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.withoutEscapingSlashes, .sortedKeys]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func gameID(_ raw: [String: Any]) -> String {
        raw["gameId"] as? String ?? raw["gameID"] as? String ?? "unknown"
    }

    /// A JSON number, or nil (a boolean is not one).
    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, !isBoolean(n) else { return nil }
        return n.doubleValue
    }

    private static func isBoolean(_ n: NSNumber) -> Bool {
        CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    /// A string map, with numbers and booleans an adapter wrote unquoted kept as text.
    private static func strings(_ value: Any?) -> [String: String] {
        guard let dict = value as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (key, v) in dict {
            if let s = v as? String {
                out[key] = s
            } else if let n = v as? NSNumber {
                out[key] = isBoolean(n) ? (n.boolValue ? "true" : "false") : n.stringValue
            }
        }
        return out
    }

    private static func actionSpec(_ item: [String: Any]) -> RAVEGameActionSpec? {
        guard let name = item["name"] as? String, !name.isEmpty else { return nil }
        let params = (item["parameters"] as? [[String: Any]] ?? []).compactMap { p -> RAVEGameActionParam? in
            guard let pname = p["name"] as? String, !pname.isEmpty else { return nil }
            return RAVEGameActionParam(
                name: pname,
                type: p["type"] as? String ?? "string",
                choices: p["choices"] as? [String],
                doc: p["doc"] as? String ?? "",
                required: p["required"] as? Bool ?? false)
        }
        return RAVEGameActionSpec(
            name: name,
            summary: item["summary"] as? String ?? name,
            risk: (item["risk"] as? String).flatMap(RAVEGameRiskClass.init(rawValue:)) ?? .cosmetic,
            cost: number(item["cost"]).map(Float.init),
            parameters: params)
    }

    private static func entity(_ value: Any?) -> RAVEGameEntityRef? {
        guard let dict = value as? [String: Any], let id = dict["id"] as? String, !id.isEmpty else { return nil }
        return RAVEGameEntityRef(
            id: id,
            kind: dict["kind"] as? String ?? "entity",
            label: dict["label"] as? String ?? id,
            distance: number(dict["distance"]).map(Float.init) ?? 0,
            hostile: dict["hostile"] as? Bool ?? false,
            isQuest: dict["isQuest"] as? Bool ?? false,
            details: strings(dict["details"]))
    }

    private static func state(_ raw: [String: Any]) -> RAVEGameState {
        RAVEGameState(
            gameID: gameID(raw),
            place: raw["place"] as? String,
            timeOfDay: raw["timeOfDay"] as? String,
            weather: raw["weather"] as? String,
            playerHealth: number(raw["playerHealth"]).map(Float.init) ?? 100,
            playerMaxHealth: number(raw["playerMaxHealth"]).map(Float.init) ?? 100,
            playerResource: number(raw["playerResource"]).map(Float.init),
            playerResourceName: raw["playerResourceName"] as? String,
            wantedLevel: number(raw["wantedLevel"]).map { Int($0) } ?? 0,
            inCombat: raw["inCombat"] as? Bool ?? false,
            inVehicle: raw["inVehicle"] as? Bool ?? false,
            inDialogue: raw["inDialogue"] as? Bool ?? false,
            inMenu: raw["inMenu"] as? Bool ?? false,
            inCutscene: raw["inCutscene"] as? Bool ?? false,
            playerOverrideActive: raw["playerOverrideActive"] as? Bool ?? false,
            objective: raw["objective"] as? String,
            lookingAt: entity(raw["lookingAt"]),
            nearby: (raw["nearby"] as? [Any] ?? []).compactMap(entity),
            extra: strings(raw["extra"]),
            placement: placement(raw["placement"] ?? raw["glitch"]))
    }

    /// The character's placement: `placement`, or `glitch` as the Cyberpunk adapter names it.
    /// Nil without a mode; an unknown posture reads as standing; empty strings are nil.
    private static func placement(_ value: Any?) -> RAVEGamePlacement? {
        guard let dict = value as? [String: Any], let mode = dict["mode"] as? String, !mode.isEmpty else {
            return nil
        }
        func text(_ key: String) -> String? {
            guard let s = dict[key] as? String, !s.isEmpty else { return nil }
            return s
        }
        return RAVEGamePlacement(
            mode: mode,
            posture: text("posture").flatMap(RAVEGamePosture.init(rawValue:)) ?? .stand,
            vehicle: text("vehicle"),
            seat: text("seat"),
            teleporting: dict["teleporting"] as? Bool ?? false,
            drawingReady: dict["ready"] as? Bool)
    }
}

/// Cuts a TCP byte stream into NDJSON lines. Reads may end mid-line or hold several lines;
/// CRLF and LF both end a line; blank lines are skipped. A line longer than `maxLineBytes`
/// is dropped whole (counted in `overflows`), never parsed in pieces.
public struct RAVEGameBridgeLineSplitter: Sendable {
    public let maxLineBytes: Int
    public private(set) var overflows = 0
    private var pending = Data()
    /// Inside an oversized line: bytes are dropped until its newline.
    private var discarding = false

    public init(maxLineBytes: Int = 262_144) {
        self.maxLineBytes = max(1, maxLineBytes)
    }

    /// Bytes waiting for their newline.
    public var bufferedBytes: Int { pending.count }

    /// Adds one read and returns the lines it completed, oldest first.
    public mutating func append(_ data: Data) -> [Data] {
        var lines: [Data] = []
        var rest = data[...]
        while let nl = rest.firstIndex(of: RAVEGameBridgeCodec.newline) {
            let piece = rest[rest.startIndex..<nl]
            rest = rest[rest.index(after: nl)...]
            if discarding {
                discarding = false
                pending.removeAll(keepingCapacity: true)
                continue
            }
            pending.append(contentsOf: piece)
            if pending.count > maxLineBytes {
                overflows += 1
            } else {
                let line = RAVEGameBridgeCodec.trimCR(pending)
                if !RAVEGameBridgeCodec.isBlank(line) { lines.append(line) }
            }
            pending.removeAll(keepingCapacity: true)
        }
        if !discarding {
            pending.append(contentsOf: rest)
            if pending.count > maxLineBytes {
                overflows += 1
                discarding = true
                pending.removeAll(keepingCapacity: false)
            }
        }
        return lines
    }

    public mutating func reset() {
        pending.removeAll(keepingCapacity: false)
        discarding = false
    }
}
