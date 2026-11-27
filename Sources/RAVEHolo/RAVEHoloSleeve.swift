/*
 RAVE Engine — a sleeve (RAVESleeve) drawn by RAVEHolo, for Metal and
 Compositor Services hosts.

 The Metal-host counterpart of RAVEPanel's `RAVESleevePanels` /
 `RAVESleeveHost`: the rules (where a tile is, whether its face shows, what a
 press does) are RAVESleeve's, and this only turns a snapshot into holo panels
 and passes presses back. One flat panel per tile, tangent to the arm, and one
 for an open radial menu, rebuilt from the snapshot every frame (holo panels
 are CPU data, so there is nothing to keep in step).

 - `RAVEHoloSleeve` is the drawing: snapshot → panels, each tile and wedge
   carrying a pinch target, and target id → what it presses. Value type, no
   isolation: build it on the render thread.
 - `RAVEHoloSleeveHost` is a sleeve and its drawing wired together, lock-guarded
   (the isolation rule: the arm may be read on a render thread and the pinch
   arrives on the main actor). It also does what `RAVESleeveWearer` does for a
   RealityKit app: the arm gate, the steadier and the follower's tuning.

 Gaze and pinch reaches a tile through its tracking area
 (`RAVEHoloCompositor.registerTargets`, the event's `trackingAreaIdentifier`)
 or a ray (`RAVEHoloScene.hit`); either way the host hands the id to
 `pressBegan(target:)`. A fingertip is the sleeve's own (`touch(fingertip:)`),
 the same rule as on RealityKit hosts.

 How a tile looks is the app's, as on the RealityKit side: pass `tile:` to draw
 tiles (and `.custom` ones) yourself and call `RAVEHoloSleeve.drawTile` for the
 rest. The default look is the theme's (RAVEHolo's amber HUD): a lit face for
 an on toggle or a press, the rim brightening as a fingertip comes down, the
 tile's SF Symbol from the atlas, a bar for a gauge or slider, a hold's charge
 along the bottom.
 */

import Foundation
@_exported import RAVESleeve
import simd
#if os(visionOS)
import ARKit
import RAVEInput
#endif

/// What a tile's drawing reads: the placed tile without its transform.
public struct RAVEHoloSleeveTileDisplay: Sendable, Equatable {
    public var tile: RAVESleeveTile
    public var face: RAVESleeveFace
    public var state: RAVESleeveTileState
    /// Metres.
    public var size: SIMD2<Float>
    public var isPressed: Bool
    /// 0…1 as a fingertip comes down over it.
    public var hover: Float
    public var holdProgress: Float?
    /// 1 right after it fired, fading to 0.
    public var flash: Float
    /// The pinch target to register over the whole tile, nil for one that
    /// presses nothing (a label, a gauge, a disabled tile).
    public var target: UInt64?

    public init(_ placed: RAVESleevePlacedTile, target: UInt64?) {
        tile = placed.tile
        face = placed.face
        state = placed.state
        size = placed.size
        isPressed = placed.isPressed
        hover = placed.hover
        holdProgress = placed.holdProgress
        flash = placed.flash
        self.target = target
    }

    /// The tile's words: the app's text for it, else its label.
    public var text: String? { state.text ?? tile.label }
}

/// The ids a sleeve's targets carry, and what an id presses.
///
/// A tile's id is `base + tile.target` (its place in the layout, stable); a
/// wedge's encodes its path, so an id stays right while an arc opens or
/// closes. Pick a `base` clear of the host's own target ids.
public struct RAVEHoloSleeveTargets: Sendable, Equatable {
    public enum Press: Sendable, Equatable {
        case tile(String)
        /// A wedge's path (`RAVESleeveRadialWedge.path`), or `[]` for the centre.
        case radial([Int])
    }

    public var base: UInt64

    public init(base: UInt64 = 0x51EE_0000) {
        precondition(base > 0, "target id 0 is reserved")
        self.base = base
    }

    private static let radialOffset: UInt64 = 0x1_0000

    public func tile(_ placed: RAVESleevePlacedTile) -> UInt64 { base + placed.target }

    public func radial(_ path: [Int]) -> UInt64 {
        guard let first = path.first else { return base + Self.radialOffset }
        let member = path.count > 1 ? UInt64(path[1] + 1) : 0
        return base + Self.radialOffset + UInt64(first + 1) * 0x100 + member
    }

    /// What `id` presses on a sleeve with `layout`; nil for an id that is
    /// not the sleeve's (the host's own control, or the world).
    public func press(_ id: UInt64, layout: RAVESleeveLayout) -> Press? {
        guard id >= base else { return nil }
        let offset = id - base
        if offset >= Self.radialOffset {
            let code = offset - Self.radialOffset
            guard code < 0x1_0000 else { return nil }
            if code == 0 { return .radial([]) }
            let entry = Int(code / 0x100) - 1, member = Int(code % 0x100) - 1
            guard entry >= 0 else { return nil }
            return .radial(member >= 0 ? [entry, member] : [entry])
        }
        let tiles = layout.allTiles
        guard offset >= 1, offset <= UInt64(tiles.count) else { return nil }
        return .tile(tiles[Int(offset) - 1].tile.id)
    }
}

/// A sleeve snapshot drawn as holo panels.
public struct RAVEHoloSleeve: Sendable {
    /// Draws a tile into its panel (tile metres, centred, +z out of the arm)
    /// and registers its target. Call `RAVEHoloSleeve.drawTile` for the tiles
    /// you do not restyle.
    public typealias TileDrawer = @Sendable (RAVEHoloSleeveTileDisplay, inout RAVEHoloPanel, RAVEHoloFont) -> Void
    /// Draws an open radial menu into its panel (menu metres, centred).
    public typealias RadialDrawer = @Sendable (RAVESleeveRadialView, inout RAVEHoloPanel, RAVEHoloFont) -> Void

    public var theme: RAVEHoloTheme
    public var targets: RAVEHoloSleeveTargets
    /// Multiplies every panel's emitted light (a dim room).
    public var brightness: Float = 1
    private let tileDrawer: TileDrawer?
    private let radialDrawer: RadialDrawer?

    /// - Parameters:
    ///   - tile: draws a tile; nil for `drawTile` with `theme`.
    ///   - radial: draws an open radial menu; nil for `drawRadial`.
    public init(theme: RAVEHoloTheme = .amber, targets: RAVEHoloSleeveTargets = RAVEHoloSleeveTargets(),
                tile: TileDrawer? = nil, radial: RadialDrawer? = nil) {
        self.theme = theme
        self.targets = targets
        tileDrawer = tile
        radialDrawer = radial
    }

    /// The panels for one snapshot: one per placed tile, then one for an
    /// open radial menu. Append them to the scene the host draws.
    public func panels(for snapshot: RAVESleeveSnapshot, font: RAVEHoloFont) -> [RAVEHoloPanel] {
        var out: [RAVEHoloPanel] = []
        out.reserveCapacity(snapshot.tiles.count + 1)
        for placed in snapshot.tiles where placed.opacity > 0 {
            let pressable = placed.tile.control.isInteractive && !placed.state.disabled
            let display = RAVEHoloSleeveTileDisplay(placed, target: pressable ? targets.tile(placed) : nil)
            var panel = RAVEHoloPanel(transform: placed.transform,
                                      opacity: placed.opacity * (placed.state.disabled ? 0.4 : 1),
                                      seed: Float(placed.target) * 0.73)
            panel.brightness = brightness
            if let tileDrawer {
                tileDrawer(display, &panel, font)
            } else {
                Self.drawTile(display, into: &panel, font: font, theme: theme)
            }
            out.append(panel)
        }
        if let view = snapshot.radial {
            var panel = RAVEHoloPanel(transform: view.transform, seed: 0.31)
            panel.brightness = brightness
            if let radialDrawer {
                radialDrawer(view, &panel, font)
            } else {
                Self.drawRadial(view, into: &panel, font: font, theme: theme, targets: targets)
            }
            out.append(panel)
        }
        return out
    }

    /// The snapshot's panels added to `scene`.
    public func apply(_ snapshot: RAVESleeveSnapshot, to scene: inout RAVEHoloScene, font: RAVEHoloFont) {
        scene.panels.append(contentsOf: panels(for: snapshot, font: font))
    }

    // MARK: Default drawing

    /// The plain look of a tile, and its target.
    public static func drawTile(_ d: RAVEHoloSleeveTileDisplay, into p: inout RAVEHoloPanel,
                                font: RAVEHoloFont, theme: RAVEHoloTheme = .amber) {
        let w = d.size.x, h = d.size.y
        let x0 = -w / 2, y0 = -h / 2
        let corner = min(h * 0.18, w / 2)
        let tint = d.tile.role == .destructive ? theme.warning : theme.accent
        let lit = d.state.isOn || d.isPressed
        var face = lit ? tint * 0.55 : (d.tile.role == .primary ? simd_mix(theme.buttonFill, tint * 0.3, SIMD3(repeating: 0.5)) : theme.buttonFill)
        face = simd_mix(face, SIMD3(repeating: 1), SIMD3(repeating: max(0, min(1, d.flash)) * 0.6))
        p.fill(x: x0, y: y0, width: w, height: h, corner: corner, color: SIMD4(face, 0.9))
        let hover = max(0, min(1, d.hover))
        p.frame(x: x0, y: y0, width: w, height: h, corner: corner, line: theme.line * (1.5 + hover * 2),
                color: SIMD4(tint, 0.6 + hover * 0.4))

        let pad = h * 0.12
        let inner = w - pad * 2
        let ink = SIMD4(lit ? theme.onLabel : tint, 1)
        let text = d.text.map(theme.cased)
        switch d.tile.control {
        case .gauge, .slider:
            let segments: Int
            if case let .gauge(n) = d.tile.control { segments = n } else { segments = 0 }
            let barHeight = max(theme.gaugeHeight, h * 0.1)
            if let text {
                fitText(text, into: &p, font: font, centreX: 0, baseline: y0 + pad + barHeight + h * 0.12,
                        cap: min(theme.labelCap * 1.2, h * 0.16), width: inner, theme: theme, color: ink)
            }
            p.bar(x: x0 + pad, y: y0 + pad, width: inner, height: barHeight, fraction: d.state.fraction,
                  segments: segments, gap: segments > 0 ? 0.0007 : 0, corner: barHeight / 2,
                  color: SIMD4(d.state.warn ? theme.warning : tint, 0.95))
        case .label, .custom:
            if let text {
                fitText(text, into: &p, font: font, centreX: 0, baseline: -min(theme.buttonCap, h * 0.16) / 2,
                        cap: min(theme.buttonCap, h * 0.16), width: inner, theme: theme, color: ink)
            }
        default:
            let symbol = d.tile.icon.flatMap { font.symbol($0) }
            // An icon alone on a square tile, as the RealityKit look does;
            // the words too on a wide one or when the app set them.
            let showsText = text != nil && (symbol == nil || w > h * 1.5 || d.state.text != nil)
            let iconCap = min(h * (showsText ? 0.26 : 0.34), theme.buttonCap * 2.4)
            let textCap = min(theme.buttonCap, h * 0.15)
            if let symbol {
                let iconBaseline = showsText ? y0 + h * 0.5 : -iconCap / 2
                drawSymbol(symbol, into: &p, font: font, centreX: 0, baseline: iconBaseline, cap: iconCap, color: ink)
            }
            if showsText, let text {
                let baseline = symbol == nil ? -textCap / 2 : y0 + pad
                fitText(text, into: &p, font: font, centreX: 0, baseline: baseline, cap: textCap, width: inner,
                        theme: theme, color: ink)
            }
        }
        if let progress = d.holdProgress, progress > 0 {
            let barHeight = max(0.0012, h * 0.05)
            p.bar(x: x0 + corner, y: y0 + barHeight, width: w - corner * 2, height: barHeight, fraction: progress,
                  corner: barHeight / 2, color: SIMD4(theme.onLabel, 1))
        }
        if let target = d.target {
            p.target(target, x: x0, y: y0, width: w, height: h, corner: corner)
        }
    }

    /// The plain look of an open radial menu: its wedges and the centre,
    /// each with its target.
    public static func drawRadial(_ view: RAVESleeveRadialView, into p: inout RAVEHoloPanel, font: RAVEHoloFont,
                                  theme: RAVEHoloTheme = .amber,
                                  targets: RAVEHoloSleeveTargets = RAVEHoloSleeveTargets()) {
        for wedge in view.wedges {
            let tint = wedge.entry.role == .destructive ? theme.warning : theme.accent
            var face = wedge.isArmed ? tint * 0.5 : theme.buttonFill
            if let confirm = wedge.confirm { face = simd_mix(face, SIMD3(repeating: 1), SIMD3(repeating: confirm * 0.35)) }
            p.wedge(startTurns: wedge.startTurns, endTurns: wedge.endTurns, inner: wedge.innerRadius,
                    outer: wedge.outerRadius, color: SIMD4(face, 0.85))
            let size = wedge.outerRadius - wedge.innerRadius
            let ink = SIMD4(wedge.isArmed ? theme.onLabel : tint, 1)
            let centre = wedge.center
            if let symbol = wedge.entry.icon.flatMap({ font.symbol($0) }) {
                let cap = size * 0.3
                drawSymbol(symbol, into: &p, font: font, centreX: centre.x, baseline: centre.y - cap / 2, cap: cap,
                           color: ink)
            } else {
                let cap = min(theme.buttonCap, size * 0.16)
                fitText(theme.cased(wedge.entry.label), into: &p, font: font, centreX: centre.x,
                        baseline: centre.y - cap / 2, cap: cap, width: size * 1.1, theme: theme, color: ink)
            }
            p.wedgeTarget(targets.radial(wedge.path), startTurns: wedge.startTurns, endTurns: wedge.endTurns,
                          inner: wedge.innerRadius, outer: wedge.outerRadius)
        }
        let hub = view.geometry.inner - 0.002
        p.fill(x: -hub, y: -hub, width: hub * 2, height: hub * 2, corner: hub, color: SIMD4(theme.buttonFill, 0.85))
        p.frame(x: -hub, y: -hub, width: hub * 2, height: hub * 2, corner: hub, line: theme.line * 1.5,
                color: SIMD4(theme.accent, 0.7))
        if let label = view.armedLabel {
            let cap = min(theme.buttonCap, hub * 0.3)
            fitText(theme.cased(label), into: &p, font: font, centreX: 0, baseline: -cap / 2, cap: cap,
                    width: hub * 1.7, theme: theme, color: SIMD4(theme.onLabel, 1))
        } else {
            // The centre closes the menu.
            let cap = hub * 0.5
            if let symbol = font.symbol("xmark") {
                drawSymbol(symbol, into: &p, font: font, centreX: 0, baseline: -cap / 2, cap: cap,
                           color: SIMD4(theme.accent, 1))
            } else {
                p.text("×", font: font, x: 0, y: -cap / 2, capHeight: cap, alignment: .center,
                       color: SIMD4(theme.accent, 1))
            }
        }
        p.target(targets.radial([]), x: -hub, y: -hub, width: hub * 2, height: hub * 2, corner: hub)
    }

    /// One line centred on `centreX`, shrunk to fit `width` (to 55%), then
    /// cut with an ellipsis.
    public static func fitText(_ text: String, into p: inout RAVEHoloPanel, font: RAVEHoloFont, centreX: Float,
                               baseline: Float, cap: Float, width: Float, theme: RAVEHoloTheme,
                               color: SIMD4<Float>) {
        let em = cap / max(font.capHeight, 0.01)
        let natural = font.advance(of: text) * em
        var size = cap
        var line = text
        if natural > width, natural > 0 {
            size = max(cap * 0.55, cap * width / natural)
            let scaledEm = size / max(font.capHeight, 0.01)
            while line.count > 1, font.advance(of: line + "…") * scaledEm > width {
                line.removeLast()
            }
            if line != text { line = line.trimmingCharacters(in: .whitespaces) + "…" }
        }
        // Lower the baseline as the text shrinks, so it stays centred.
        p.text(line, font: font, x: centreX, y: baseline + (cap - size) / 2, capHeight: size, alignment: .center,
               color: color)
    }

    /// An atlas symbol `cap` tall, centred on `centreX`, its middle at
    /// `baseline + cap / 2` (where a capital's middle would be).
    public static func drawSymbol(_ g: RAVEHoloFont.Glyph, into p: inout RAVEHoloPanel, font: RAVEHoloFont,
                                  centreX: Float, baseline: Float, cap: Float, color: SIMD4<Float>) {
        let em = cap / max(font.capHeight, 0.01)
        let pen = centreX - g.advance * em / 2
        p.quads.append(RAVEHoloQuad(kind: .glyph,
                                    rect: SIMD4(pen + g.origin.x * em, baseline + g.origin.y * em,
                                                g.size.x * em, g.size.y * em),
                                    params: g.texels, color: color))
    }
}

/// A sleeve and its holo drawing, wired together: what a Metal or Compositor
/// Services app holds, as a RealityKit app holds `RAVESleeveWearer`.
///
/// Per frame: `update` with the arm (from ARKit's anchors on visionOS, or an
/// arm the app made), then `panels(font:)` into the scene, on whatever thread
/// draws. A pinch on a tracking area goes to `pressBegan(target:)` /
/// `pressEnded(target:)`; what the wearer did comes back from the next
/// `update`.
///
/// Lock-guarded and `@unchecked Sendable` for the isolation rule: a render
/// thread cannot await, and the pinch arrives on the main actor.
public final class RAVEHoloSleeveHost: @unchecked Sendable {
    public struct Tuning: Sendable, Equatable {
        /// The follower's filters as worn, and how far the steadier calms
        /// them (RAVESleeveWearer's values).
        public var filters = RAVESleeveWornFilters()
        public init() {}
    }

    private let lock = NSLock()
    private var _sleeve: RAVESleeve
    private var _drawer: RAVEHoloSleeve
    private var _snapshot: RAVESleeveSnapshot?
    private var _gate = RAVESleeveArmGate()
    private var _steadier = RAVESleeveSteadier()
    private var _tuning = Tuning()
    private var _rawArm: RAVESleeveArm?
    private var _arm: RAVESleeveArm?
    private var _fingertip: SIMD3<Float>?
    private var _source = "none"
    private var heldUntil: [String: TimeInterval] = [:]

    public init(layout: RAVESleeveLayout, metrics: RAVESleeveMetrics = RAVESleeveMetrics(),
                tuning: RAVESleeve.Tuning = RAVESleeve.Tuning(), drawer: RAVEHoloSleeve = RAVEHoloSleeve()) {
        _sleeve = RAVESleeve(layout: layout, metrics: metrics, tuning: tuning)
        _drawer = drawer
    }

    public var sleeve: RAVESleeve {
        get { lock.withLock { _sleeve } }
        set { lock.withLock { _sleeve = newValue } }
    }

    /// Change the sleeve in place (tile states, the layout, a page) without a
    /// lost update against the other thread.
    @discardableResult
    public func withSleeve<T>(_ body: (inout RAVESleeve) throws -> T) rethrows -> T {
        try lock.withLock { try body(&_sleeve) }
    }

    public var drawer: RAVEHoloSleeve {
        get { lock.withLock { _drawer } }
        set { lock.withLock { _drawer = newValue } }
    }

    public var tuning: Tuning {
        get { lock.withLock { _tuning } }
        set { lock.withLock { _tuning = newValue } }
    }

    /// The last frame, for placing docked panels (`snapshot.docks`) and for
    /// diagnostics.
    public var snapshot: RAVESleeveSnapshot? { lock.withLock { _snapshot } }
    public var isVisible: Bool { snapshot?.isVisible ?? false }
    /// The arm as given and as the sleeve used it (after the gate), and the
    /// pressing fingertip: for a wireframe or a probe.
    public var rawArm: RAVESleeveArm? { lock.withLock { _rawArm } }
    public var arm: RAVESleeveArm? { lock.withLock { _arm } }
    public var fingertip: SIMD3<Float>? { lock.withLock { _fingertip } }

    // MARK: Per frame

    /// One frame, in world space. `arm` is the arm the sleeve is on (passed
    /// through the arm gate), `fingertip` the other hand's index tip,
    /// `otherHand` that hand's wrist and fingertips for the steadier, `head`
    /// the eye point. Returns what the wearer did since the last frame.
    @discardableResult
    public func update(arm: RAVESleeveArm?, head: SIMD3<Float>, fingertip: SIMD3<Float>?,
                       otherHand: [SIMD3<Float>] = [], now: TimeInterval,
                       showAllowed: Bool = true) -> [RAVESleeveEvent] {
        run(arm: arm, head: head, fingertip: fingertip, otherHand: otherHand, now: now,
            showAllowed: showAllowed, simulated: false)
    }

    /// One frame from an arm the app made itself (the simulator and a Mac
    /// have no hands): not gated or steadied.
    @discardableResult
    public func update(simulated arm: RAVESleeveArm, head: SIMD3<Float>, fingertip: SIMD3<Float>? = nil,
                       now: TimeInterval, showAllowed: Bool = true) -> [RAVESleeveEvent] {
        run(arm: arm, head: head, fingertip: fingertip, otherHand: [], now: now, showAllowed: showAllowed,
            simulated: true)
    }

    private func run(arm: RAVESleeveArm?, head: SIMD3<Float>, fingertip: SIMD3<Float>?, otherHand: [SIMD3<Float>],
                     now: TimeInterval, showAllowed: Bool, simulated: Bool) -> [RAVESleeveEvent] {
        lock.withLock {
            _rawArm = arm
            let used = simulated ? arm : arm.map { _gate.filter($0, now: now) }
            _arm = used
            _fingertip = fingertip
            _source = used == nil ? "none" : (simulated ? "simulated" : "tracked")
            if !simulated {
                // ARKit's arm shakes at the source, most with the other hand
                // over the forearm: steadied by degrees, never snapped.
                _steadier.update(frame: _snapshot?.isVisible == true ? _snapshot?.frame : nil,
                                 otherHand: otherHand, wrist: arm?.wrist, now: now)
                _tuning.filters.apply(_steadier, to: &_sleeve.follower)
            }
            releaseHeld(now: now)
            let snapshot = _sleeve.update(arm: used, head: head, now: now, showAllowed: showAllowed)
            _sleeve.touch(fingertip: fingertip, now: now)
            _snapshot = snapshot
            return _sleeve.takeEvents()
        }
    }

    #if os(visionOS)
    /// One frame from ARKit's hands, as `RAVESleeveWearer.update(worn:other:)`
    /// reads them. Nonisolated: pass anchors predicted for the drawable on a
    /// render thread.
    @discardableResult
    public func update(worn: HandAnchor?, other: HandAnchor?, head: SIMD3<Float>, now: TimeInterval,
                       showAllowed: Bool = true) -> [RAVESleeveEvent] {
        var otherHand: [SIMD3<Float>] = []
        if let other, other.isTracked, let sample = RAVEHandSample(other) {
            otherHand = [sample.wrist, sample.thumbTip, sample.index.tip, sample.middle.tip, sample.little.tip]
        }
        return update(arm: worn.flatMap { RAVESleeveArm($0) }, head: head,
                      fingertip: other.flatMap { RAVESleeveArm.fingertip($0) }, otherHand: otherHand,
                      now: now, showAllowed: showAllowed)
    }
    #endif

    /// The last frame's panels, to add to the scene.
    public func panels(font: RAVEHoloFont) -> [RAVEHoloPanel] {
        let (snapshot, drawer) = lock.withLock { (_snapshot, _drawer) }
        guard let snapshot, snapshot.isVisible || snapshot.radial != nil else { return [] }
        return drawer.panels(for: snapshot, font: font)
    }

    /// The space closed or the sleeve was switched off: nothing carries over.
    public func release() {
        lock.withLock {
            _steadier.reset()
            _gate.reset()
            _rawArm = nil
            _arm = nil
            _fingertip = nil
            _source = "none"
        }
    }

    // MARK: Presses

    /// Whether `id` is one of this sleeve's targets (route it here before the
    /// world sees the pinch).
    public func owns(target id: UInt64) -> Bool {
        lock.withLock { _drawer.targets.press(id, layout: _sleeve.layout) != nil }
    }

    /// A pinch began on target `id` (a tracking area's identifier, or a ray
    /// hit). `local` is where on the panel, in panel metres, when known: it
    /// sets a slider. Returns false for an id that is not the sleeve's.
    @discardableResult
    public func pressBegan(target id: UInt64, local: SIMD2<Float>? = nil, now: TimeInterval) -> Bool {
        lock.withLock {
            guard let press = _drawer.targets.press(id, layout: _sleeve.layout) else { return false }
            switch press {
            case let .tile(tile):
                _sleeve.pressBegan(tile, now: now)
                if let local { slide(tile, local: local) }
            case let .radial(path):
                _sleeve.radialPress(path: path, now: now)
            }
            return true
        }
    }

    /// The held pinch moved over target `id` (a slider follows it).
    public func pressMoved(target id: UInt64, local: SIMD2<Float>) {
        lock.withLock {
            guard case let .tile(tile) = _drawer.targets.press(id, layout: _sleeve.layout) else { return }
            slide(tile, local: local)
        }
    }

    @discardableResult
    public func pressEnded(target id: UInt64, now: TimeInterval) -> Bool {
        lock.withLock {
            guard let press = _drawer.targets.press(id, layout: _sleeve.layout) else { return false }
            switch press {
            case let .tile(tile): _sleeve.pressEnded(tile, now: now, source: .indirect)
            case .radial: _sleeve.radialRelease(now: now)
            }
            return true
        }
    }

    /// A press and its release at once (a click, a pinch reported once).
    @discardableResult
    public func tap(target id: UInt64, local: SIMD2<Float>? = nil, now: TimeInterval) -> Bool {
        pressBegan(target: id, local: local, now: now) && pressEnded(target: id, now: now)
    }

    /// The sleeve target a world ray passes through (a Mac click, a pinch
    /// that came with only a selection ray), from the last frame's geometry.
    public func hit(origin: SIMD3<Float>, direction: SIMD3<Float>) -> RAVEHoloHit? {
        let (snapshot, drawer) = lock.withLock { (_snapshot, _drawer) }
        guard let snapshot else { return nil }
        var scene = RAVEHoloScene()
        scene.panels = Self.targetPanels(snapshot, drawer: drawer)
        return scene.hit(origin: origin, direction: direction)
    }

    /// Presses a tile as a pinch would, held for `seconds` (released by the
    /// first `update` after): for a debug server or a script.
    public func press(tile: String, seconds: TimeInterval = 0.05, now: TimeInterval) {
        lock.withLock {
            _sleeve.pressBegan(tile, now: now, source: .remote)
            heldUntil[tile] = now + seconds
        }
    }

    /// Caller holds the lock.
    private func releaseHeld(now: TimeInterval) {
        for (tile, until) in heldUntil where until <= now {
            _sleeve.pressEnded(tile, now: now, source: .remote)
            heldUntil[tile] = nil
        }
    }

    /// Caller holds the lock.
    private func slide(_ tile: String, local: SIMD2<Float>) {
        guard _sleeve.isPressed(tile, by: .indirect),
              let placed = _snapshot?.tiles.first(where: { $0.tile.id == tile }),
              case .slider = placed.tile.control else { return }
        _sleeve.setValue(tile, fraction: local.x / max(placed.size.x, 1e-4) + 0.5)
    }

    /// The snapshot's targets alone (no text), for ray hits.
    static func targetPanels(_ snapshot: RAVESleeveSnapshot, drawer: RAVEHoloSleeve) -> [RAVEHoloPanel] {
        var out: [RAVEHoloPanel] = []
        for placed in snapshot.tiles where placed.opacity > 0.01
            && placed.tile.control.isInteractive && !placed.state.disabled {
            var p = RAVEHoloPanel(transform: placed.transform, opacity: placed.opacity)
            let w = placed.size.x, h = placed.size.y
            p.target(drawer.targets.tile(placed), x: -w / 2, y: -h / 2, width: w, height: h,
                     corner: min(h * 0.18, w / 2))
            out.append(p)
        }
        if let view = snapshot.radial {
            var p = RAVEHoloPanel(transform: view.transform)
            for wedge in view.wedges {
                p.wedgeTarget(drawer.targets.radial(wedge.path), startTurns: wedge.startTurns,
                              endTurns: wedge.endTurns, inner: wedge.innerRadius, outer: wedge.outerRadius)
            }
            let hub = view.geometry.inner - 0.002
            p.target(drawer.targets.radial([]), x: -hub, y: -hub, width: hub * 2, height: hub * 2, corner: hub)
            out.append(p)
        }
        return out
    }

    // MARK: Diagnostics

    /// What the sleeve is doing, for a debug endpoint: where the arm comes
    /// from, how steadied it is, and each tile's state. No pixels.
    public func status() -> [String: Any] {
        lock.withLock {
            var out: [String: Any] = ["visible": _snapshot?.isVisible ?? false, "source": _source,
                                      "calm": (Double(_steadier.calm) * 100).rounded() / 100,
                                      "droppedReadings": _gate.dropped, "openDocks": _sleeve.openDocks,
                                      "radialOpen": _sleeve.radialID ?? "no"]
            guard let snapshot = _snapshot else { return out }
            out["tracked"] = snapshot.isTracked
            out["outerOpacity"] = (Double(snapshot.outerOpacity) * 100).rounded() / 100
            out["innerOpacity"] = (Double(snapshot.innerOpacity) * 100).rounded() / 100
            if let frame = snapshot.frame {
                out["side"] = frame.side.rawValue
                out["forearmLengthCM"] = (Double(frame.length) * 1000).rounded() / 10
            }
            out["tiles"] = snapshot.tiles.map { tile -> [String: Any] in
                let p = tile.transform.columns.3
                return ["id": tile.tile.id, "face": tile.face.rawValue, "pressed": tile.isPressed,
                        "disabled": tile.state.disabled, "on": tile.state.isOn,
                        "fraction": (Double(tile.state.fraction) * 1000).rounded() / 1000,
                        "text": tile.state.text ?? tile.tile.label ?? "",
                        "target": _drawer.targets.tile(tile),
                        "position": [p.x, p.y, p.z].map { (Double($0) * 1000).rounded() / 1000 }]
            }
            return out
        }
    }
}
