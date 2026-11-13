import DebugLog
import Foundation
import Metal
import RAVEInput
import Testing
import simd
@testable import RAVEHolo

/// RAVEHolo's sleeve: a snapshot becomes one holo panel per tile (where the
/// sleeve put it, with a target where it presses) and one for an open radial
/// menu, and every target id maps back to the press it means, from a
/// tracking area or a ray.
@Suite struct RAVEHoloSleeveTests {
    static let font = RAVEHoloTests.font
    static let head = SIMD3<Float>(-0.1, 1.8, -0.4)

    static func arm() -> RAVESleeveArm {
        let wrist = SIMD3<Float>(0, 1.2, -0.4), along = SIMD3<Float>(-1, 0, 0), back = SIMD3<Float>(0, 1, 0)
        return RAVESleeveArm(side: .left, wrist: wrist, elbow: wrist + along * 0.26,
                             palm: RAVEPalmPose(position: wrist - along * 0.05, palmNormalOut: -back,
                                                fingersDirection: -along))
    }

    static func layout() -> RAVESleeveLayout {
        var remote = RAVESleevePresets.mediaRemote(volume: true)
        remote.rows.append([RAVESleeveTile("tools", .radial("tools"), label: "Tools", icon: "wrench.fill"),
                            RAVESleeveTile("off", .button(RAVESleeveAction("off")), label: "Off"),
                            RAVESleeveTile("odd", .custom("hotbar"), label: "Hotbar")])
        return RAVESleeveLayout(outer: [remote], radials: [RAVESleeveRadialMenu("tools", entries: [
            RAVESleeveRadialEntry("n", label: "North", action: RAVESleeveAction("tool.n")),
            RAVESleeveRadialEntry("e", label: "East", members: [
                RAVESleeveRadialEntry("e1", label: "East one", action: RAVESleeveAction("tool.e1")),
                RAVESleeveRadialEntry("e2", label: "East two", action: RAVESleeveAction("tool.e2")),
            ]),
            RAVESleeveRadialEntry("s", label: "South", icon: "arrow.down", action: RAVESleeveAction("tool.s")),
        ])])
    }

    /// A host with the outer face shown: run at 90 Hz for half a second.
    static func shownHost(drawer: RAVEHoloSleeve = RAVEHoloSleeve()) -> (RAVEHoloSleeveHost, TimeInterval) {
        let host = RAVEHoloSleeveHost(layout: layout(), drawer: drawer)
        host.withSleeve {
            $0.states[RAVESleevePresets.MediaTile.title] = RAVESleeveTileState(text: "Big Buck Bunny")
            $0.states[RAVESleevePresets.MediaTile.progress] = RAVESleeveTileState(fraction: 0.4)
            $0.states["off"] = RAVESleeveTileState(disabled: true)
        }
        var t: TimeInterval = 10
        while t < 10.5 {
            host.update(simulated: arm(), head: head, now: t)
            t += 1.0 / 90
        }
        return (host, t)
    }

    @Test func eachPlacedTileBecomesAPanelWhereTheSleevePutIt() throws {
        let (host, _) = Self.shownHost()
        let snapshot = try #require(host.snapshot)
        #expect(snapshot.outerOpacity == 1)
        let panels = host.panels(font: Self.font)
        #expect(panels.count == snapshot.tiles.count)
        let targets = host.drawer.targets
        for (panel, placed) in zip(panels, snapshot.tiles) {
            #expect(panel.transform == placed.transform)
            #expect(panel.quads.first?.kind == .fill)
            let pressable = placed.tile.control.isInteractive && !placed.state.disabled
            #expect(panel.targets.map(\.id) == (pressable ? [targets.tile(placed)] : []), "\(placed.tile.id)")
            if pressable {
                let t = try #require(panel.targets.first)
                #expect(abs(t.rect.z - placed.size.x) < 1e-6 && abs(t.rect.w - placed.size.y) < 1e-6)
            }
        }
        // The disabled tile is drawn faint and presses nothing.
        let off = try #require(zip(panels, snapshot.tiles).first { $0.1.tile.id == "off" })
        #expect(off.0.opacity < 0.5 && off.0.targets.isEmpty)
        // The title shows the app's text.
        let title = try #require(zip(panels, snapshot.tiles).first { $0.1.tile.id == RAVESleevePresets.MediaTile.title })
        #expect(title.0.quads.contains { $0.kind == .glyph })
        // A slider draws its bar at the tile's fraction.
        let progress = try #require(zip(panels, snapshot.tiles).first { $0.1.tile.id == RAVESleevePresets.MediaTile.progress })
        #expect(progress.0.quads.first { $0.kind == .bar }?.params.x == 0.4)
    }

    @Test func iconsComeFromTheAtlasAsSymbols() throws {
        let font = RAVEHoloFontTests().loggingFont(characters: "A").0
        let play = try #require(font.symbol("playpause.fill"))
        #expect(play.size.x > 0)
        #expect(RAVEHoloTests().inkFraction(of: play, in: font) > 0.1)
        #expect(font.symbol("no.such.symbol.anywhere") == nil)
    }

    @Test func targetIDsRoundTrip() {
        let layout = Self.layout()
        let targets = RAVEHoloSleeveTargets(base: 1000)
        for (index, item) in layout.allTiles.enumerated() {
            #expect(targets.press(1000 + UInt64(index + 1), layout: layout) == .tile(item.tile.id))
        }
        for path in [[], [0], [2], [1, 0], [1, 1]] {
            #expect(targets.press(targets.radial(path), layout: layout) == .radial(path))
        }
        #expect(targets.press(999, layout: layout) == nil)
        #expect(targets.press(1000, layout: layout) == nil)
        #expect(targets.press(1000 + UInt64(layout.allTiles.count + 1), layout: layout) == nil)
    }

    @Test func aPinchOnATrackingAreaPressesItsTile() throws {
        let (host, start) = Self.shownHost()
        let snapshot = try #require(host.snapshot)
        let play = try #require(snapshot.tiles.first { $0.tile.id == RAVESleevePresets.MediaTile.playPause })
        let id = host.drawer.targets.tile(play)
        #expect(host.owns(target: id))
        #expect(!host.owns(target: 7))
        #expect(host.pressBegan(target: id, now: start))
        #expect(host.pressEnded(target: id, now: start + 0.05))
        let events = host.update(simulated: Self.arm(), head: Self.head, now: start + 0.06)
        #expect(events.map(\.kind) == [.toggled(true)])
        #expect(events.first?.action?.id == RAVESleevePresets.MediaAction.play)
        #expect(!host.pressBegan(target: 7, now: start + 0.1))
    }

    @Test func aPinchWithAPlaceSetsASlider() throws {
        let (host, start) = Self.shownHost()
        let volume = try #require(host.snapshot?.tiles.first { $0.tile.id == RAVESleevePresets.MediaTile.volume })
        host.pressBegan(target: host.drawer.targets.tile(volume), local: SIMD2(volume.size.x / 4, 0), now: start)
        host.pressMoved(target: host.drawer.targets.tile(volume), local: SIMD2(-volume.size.x / 4, 0))
        let events = host.update(simulated: Self.arm(), head: Self.head, now: start + 0.01)
        let values = events.compactMap { e -> Float? in if case let .value(v) = e.kind { return v } else { return nil } }
        #expect(values.count == 2)
        #expect(abs(values[0] - 0.75) < 1e-4 && abs(values[1] - 0.25) < 1e-4)
    }

    @Test func aRayFindsTheTileUnderIt() throws {
        let (host, start) = Self.shownHost()
        let next = try #require(host.snapshot?.tiles.first { $0.tile.id == RAVESleevePresets.MediaTile.next })
        let centre = SIMD3(next.transform.columns.3.x, next.transform.columns.3.y, next.transform.columns.3.z)
        let hit = try #require(host.hit(origin: Self.head, direction: simd_normalize(centre - Self.head)))
        #expect(hit.id == host.drawer.targets.tile(next))
        #expect(simd_length(hit.local) < 1e-3)
        #expect(host.tap(target: hit.id, local: hit.local, now: start))
        let events = host.update(simulated: Self.arm(), head: Self.head, now: start + 0.01)
        #expect(events.first?.action?.id == RAVESleevePresets.MediaAction.next)
        // Off the sleeve, nothing.
        #expect(host.hit(origin: Self.head, direction: SIMD3(0, 1, 0)) == nil)
    }

    @Test func anOpenRadialMenuIsAPanelOfWedgeTargets() throws {
        let (host, start) = Self.shownHost()
        let tools = try #require(host.snapshot?.tiles.first { $0.tile.id == "tools" })
        host.tap(target: host.drawer.targets.tile(tools), now: start)
        var t = start + 0.01
        host.update(simulated: Self.arm(), head: Self.head, now: t)
        let view = try #require(host.snapshot?.radial)
        let panels = host.panels(font: Self.font)
        let wheel = try #require(panels.last)
        #expect(wheel.transform == view.transform)
        #expect(wheel.quads.filter { $0.kind == .wedge }.count == view.wedges.count)
        let targets = host.drawer.targets
        #expect(Set(wheel.targets.map(\.id)) == Set(view.wedges.map { targets.radial($0.path) } + [targets.radial([])]))
        #expect(wheel.targets.filter { $0.wedge != nil }.count == view.wedges.count)

        // A ray at the South wedge's middle finds it, and the pinch picks it.
        let south = try #require(view.wedges.first { $0.entry.id == "s" })
        let p = view.transform * SIMD4(south.center.x, south.center.y, 0, 1)
        let hit = try #require(host.hit(origin: Self.head, direction: simd_normalize(SIMD3(p.x, p.y, p.z) - Self.head)))
        #expect(hit.id == targets.radial(south.path))
        host.pressBegan(target: hit.id, now: t)
        host.pressEnded(target: hit.id, now: t + 0.05)
        t += 0.06
        let events = host.update(simulated: Self.arm(), head: Self.head, now: t)
        #expect(events.contains { $0.kind == .radialPicked(south.entry) })
        #expect(host.snapshot?.radial == nil)
    }

    @Test func aRemotePressHoldsThenLetsGo() throws {
        let (host, start) = Self.shownHost()
        host.press(tile: RAVESleevePresets.MediaTile.next, seconds: 0.1, now: start)
        var events = host.update(simulated: Self.arm(), head: Self.head, now: start + 0.01)
        #expect(events.first?.source == .remote)
        #expect(host.snapshot?.tiles.first { $0.tile.id == RAVESleevePresets.MediaTile.next }?.isPressed == true)
        events = host.update(simulated: Self.arm(), head: Self.head, now: start + 0.2)
        #expect(host.snapshot?.tiles.first { $0.tile.id == RAVESleevePresets.MediaTile.next }?.isPressed == false)
        let status = host.status()
        #expect(status["visible"] as? Bool == true)
        #expect(status["source"] as? String == "simulated")
        #expect((status["tiles"] as? [[String: Any]])?.count == host.snapshot?.tiles.count)
    }

    @Test func anAppDrawsItsOwnTiles() throws {
        let drawn = Lines()
        let drawer = RAVEHoloSleeve(tile: { display, panel, font in
            drawn.append(display.tile.id)
            if case .custom = display.tile.control {
                panel.fill(x: -0.01, y: -0.01, width: 0.02, height: 0.02, color: SIMD4(1, 0, 0, 1))
            } else {
                RAVEHoloSleeve.drawTile(display, into: &panel, font: font)
            }
        })
        let (host, _) = Self.shownHost(drawer: drawer)
        let panels = host.panels(font: Self.font)
        #expect(Set(drawn.all) == Set(host.snapshot?.tiles.map(\.tile.id) ?? []))
        let odd = try #require(zip(panels, host.snapshot!.tiles).first { $0.1.tile.id == "odd" })
        #expect(odd.0.quads.count == 1 && odd.0.targets.isEmpty)
    }

    @Test func aHiddenSleeveDrawsNothing() {
        let host = RAVEHoloSleeveHost(layout: Self.layout())
        host.update(arm: nil, head: Self.head, fingertip: nil, now: 1)
        #expect(host.panels(font: Self.font).isEmpty)
    }

    @Test func wedgeTargetsContainOnlyTheirSector() {
        // A quarter from 12 to 3 o'clock, 2 to 6 cm out.
        let t = RAVEHoloTarget(id: 1, rect: SIMD4(-0.06, -0.06, 0.12, 0.12), wedge: SIMD4(0, 0.25, 0.02, 0.06))
        #expect(t.contains(SIMD2(0.025, 0.025)))
        #expect(!t.contains(SIMD2(-0.025, 0.025)))   // the quarter before it
        #expect(!t.contains(SIMD2(0.005, 0.005)))    // inside the hub
        #expect(!t.contains(SIMD2(0.05, 0.05)))      // past the rim
    }

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ s: String) { lock.withLock { lines.append(s) } }
        var all: [String] { lock.withLock { lines } }
    }
}

/// The default drawing, offscreen: tiles of each kind and an open wheel, so
/// light lands where they are. `RAVEHOLO_SLEEVE_SNAPSHOT=/x.png` writes it.
@Suite struct RAVEHoloSleeveRenderTests {
    @Test func rendersTilesAndAWheel() throws {
        let (host, start) = RAVEHoloSleeveTests.shownHost()
        let snapshot = try #require(host.snapshot)
        let tools = try #require(snapshot.tiles.first { $0.tile.id == "tools" })
        host.tap(target: host.drawer.targets.tile(tools), now: start)
        host.update(simulated: RAVEHoloSleeveTests.arm(), head: RAVEHoloSleeveTests.head, now: start + 0.01)
        let font = RAVEHoloTests.font
        // Lay the tiles flat on the 8.4 × 4.2 cm window at half size, in the
        // sleeve's own rows.
        var scene = RAVEHoloScene()
        let drawer = host.drawer
        let scale: Float = 0.28
        var x: Float = -0.04, y: Float = 0.0185, rowHeight: Float = 0
        for placed in snapshot.tiles where placed.tile.id != "odd" {
            let w = placed.size.x * scale, h = placed.size.y * scale
            if x + w > 0.006 { x = -0.04; y -= rowHeight + 0.001; rowHeight = 0 }
            var panel = RAVEHoloPanel(transform: matrix_identity_float4x4)
            RAVEHoloSleeve.drawTile(RAVEHoloSleeveTileDisplay(placed, target: drawer.targets.tile(placed)),
                                    into: &panel, font: font)
            var m = matrix_identity_float4x4
            m.columns.0.x = scale; m.columns.1.y = scale
            m.columns.3 = SIMD4(x + w / 2, y - h / 2, 0, 1)
            panel.transform = m
            panel.opacity = placed.opacity * (placed.state.disabled ? 0.4 : 1)
            scene.panels.append(panel)
            x += w + 0.001
            rowHeight = max(rowHeight, h)
        }
        if let view = host.snapshot?.radial {
            var wheel = RAVEHoloPanel(transform: matrix_identity_float4x4)
            RAVEHoloSleeve.drawRadial(view, into: &wheel, font: font)
            var m = matrix_identity_float4x4
            m.columns.0.x = 0.2; m.columns.1.y = 0.2
            m.columns.3 = SIMD4(0.027, 0, 0, 1)
            wheel.transform = m
            scene.panels.append(wheel)
        }
        guard let image = try RAVEHoloRenderTests().renderOnBlack(scene, width: 1024) else { return }
        let peak = stride(from: 0, to: image.count, by: 4).map { image[$0] }.max() ?? 0
        #expect(peak > 0.6)
        if let path = ProcessInfo.processInfo.environment["RAVEHOLO_SLEEVE_SNAPSHOT"] {
            RAVEHoloRenderTests.writePNG(image, width: 1024, height: 512, to: path)
        }
    }
}

/// `RAVEHOLO_SYMBOL_DUMP=/x.png` writes one symbol's distance field.
@Suite struct RAVEHoloSymbolDump {
    @Test func dumpsASymbolField() throws {
        guard let path = ProcessInfo.processInfo.environment["RAVEHOLO_SYMBOL_DUMP"] else { return }
        let font = RAVEHoloFontTests().loggingFont(characters: "").0
        let g = try #require(font.symbol("goforward.10"))
        let x0 = Int(g.texels.x), y0 = Int(g.texels.y), w = Int(g.texels.z) - x0, h = Int(g.texels.w) - y0
        let px = font.pixels
        var rgba = [Float](repeating: 1, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let v = Float(px[(y0 + y) * font.width + x0 + x]) / 255
            for c in 0..<3 { rgba[(y * w + x) * 4 + c] = v }
        } }
        RAVEHoloRenderTests.writePNG(rgba, width: w, height: h, to: path)
    }
}
