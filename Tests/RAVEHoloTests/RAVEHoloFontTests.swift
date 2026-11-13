import DebugLog
import Foundation
import Metal
import Testing
import simd
@testable import RAVEHolo

/// The atlas covers what is drawn, not a fixed list: lowercase from the
/// start, and accented Latin, Cyrillic and CJK added on demand, through the
/// system's fallback faces where the DIN faces lack the script. A character
/// nothing can draw is logged once instead of vanishing silently, and a
/// renderer made before a glyph existed draws it anyway.
@Suite struct RAVEHoloFontTests {
    let helper = RAVEHoloTests()

    /// A font that logs into its own hub, so a test can count the lines.
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ s: String) { lock.withLock { lines.append(s) } }
        var all: [String] { lock.withLock { lines } }
    }

    func loggingFont(characters: String = "", maxHeight: Int = 4096) -> (RAVEHoloFont, Lines) {
        let lines = Lines()
        let hub = DebugLogHub(sinks: [DebugLogClosureSink { lines.append($0.message.revealed) }], privacyMode: .development)
        let font = RAVEHoloFont(font: RAVEHoloFont.resolveFont(names: RAVEHoloFont.defaultFontNames, size: 64),
                                characters: characters, emPixels: 64, spread: 8, maxHeight: maxHeight,
                                log: DebugLogger(subsystem: "test", category: "HoloFont", hub: hub))
        return (font, lines)
    }

    @Test func lowercaseIsBuiltUpFront() {
        let font = RAVEHoloTests.font
        let revision = font.revision
        for c in "abcdefghijklmnopqrstuvwxyz" {
            let g = font.glyph(c)
            #expect(g.size.x > 0, "\(c) drew nothing")
            #expect(helper.inkFraction(of: g, in: font) > 0.05, "\(c) has no ink")
        }
        #expect(font.revision == revision, "lowercase should not have been added on demand")
    }

    @Test func accentedLatinDrawsAndComposedFormsShareAGlyph() {
        let (font, lines) = loggingFont(characters: "e")
        let precomposed = font.glyph("é")
        let decomposed = font.glyph(Character("e\u{0301}"))
        #expect(precomposed == decomposed)
        #expect(font.glyphs.count == 2, "é and e+◌́ are one key")
        let plain = font.glyph("e")
        // The accent sits above the e: the glyph is taller, the ink fuller.
        #expect(precomposed.size.y > plain.size.y)
        for c in "ñøåßłçŷǅ" {
            #expect(helper.inkFraction(of: font.glyph(c), in: font) > 0.04, "\(c) has no ink")
        }
        #expect(font.undrawable.isEmpty)
        #expect(lines.all.isEmpty)
    }

    @Test func cyrillicDrawsOnDemand() {
        let (font, _) = loggingFont(characters: "")
        let before = font.revision
        let word = "Привет, мир"
        let glyphs = font.glyphs(for: word)
        #expect(glyphs.count == word.count)
        #expect(font.revision > before)
        for (c, g) in zip(word, glyphs) where c.isLetter {
            #expect(helper.inkFraction(of: g, in: font) > 0.05, "\(c) has no ink")
        }
        #expect(font.undrawable.isEmpty)
    }

    @Test func cjkDrawsThroughTheCascade() {
        let (font, _) = loggingFont(characters: "")
        let text = "漢字かなカナ한글"
        for (c, g) in zip(text, font.glyphs(for: text)) {
            #expect(helper.inkFraction(of: g, in: font) > 0.05, "\(c) has no ink")
            // Full-width: about an em each.
            #expect(g.advance > 0.8 && g.advance < 1.2, "\(c) advance \(g.advance)")
        }
        #expect(font.undrawable.isEmpty)
    }

    @Test func anUndrawableCharacterIsLoggedOnceAndAdvancesBlank() {
        let (font, lines) = loggingFont(characters: "A")
        let unassigned = Character(UnicodeScalar(0x0378)!)
        let g = font.glyph(unassigned)
        _ = font.glyphs(for: "A\(unassigned)A")
        #expect(g.size == .zero)
        #expect(g.advance > 0)
        #expect(font.undrawable == [unassigned])
        #expect(lines.all.count == 1)
        #expect(lines.all.first?.contains("378") == true)
    }

    @Test func placedGlyphsNeverMoveWhenTheAtlasGrows() {
        let (font, _) = loggingFont(characters: "IB")
        let a = font.glyph("I")
        #expect(font.height == 128 || font.height == 64)
        let start = font.height
        // Enough CJK to fill several shelves.
        let many = String((0x4E00..<0x4E00 + 120).compactMap { UnicodeScalar($0).map(Character.init) })
        _ = font.glyphs(for: many)
        #expect(font.height > start)
        #expect(font.glyph("I") == a)
        #expect(helper.centre(of: a, in: font) > 160)
    }

    @Test func aFullAtlasLogsOnceAndDrawsBlank() {
        let (font, lines) = loggingFont(characters: "", maxHeight: 128)
        let many = String((0x4E00..<0x4E00 + 200).compactMap { UnicodeScalar($0).map(Character.init) })
        let glyphs = font.glyphs(for: many)
        #expect(glyphs.contains { $0.size.x > 0 })
        #expect(glyphs.contains { $0.size == .zero })
        #expect(font.height <= 128)
        _ = font.glyphs(for: many)
        #expect(lines.all.filter { $0.contains("atlas full") }.count == 1)
    }

    @Test func updatesCarryOnlyTheRowsThatChanged() throws {
        let (font, _) = loggingFont(characters: "ABC")
        let r0 = font.revision
        #expect(font.update(since: r0) == nil)
        _ = font.glyph("Ж")
        let update = try #require(font.update(since: r0))
        #expect(update.revision == r0 + 1)
        #expect(update.rows.count < font.height)
        #expect(update.pixels.count == update.rows.count * font.width)
        let whole = try #require(font.update(since: nil))
        #expect(whole.rows == 0..<font.height)
    }

    @Test func concurrentAddsAgree() async {
        let (font, _) = loggingFont(characters: "")
        let text = "Ελληνικά Ünïcödé Кириллица 中文字符"
        let results = await withTaskGroup(of: [RAVEHoloFont.Glyph].self) { group in
            for _ in 0..<8 { group.addTask { font.glyphs(for: text) } }
            var all: [[RAVEHoloFont.Glyph]] = []
            for await r in group { all.append(r) }
            return all
        }
        for r in results { #expect(r == font.glyphs(for: text)) }
    }

    /// Release-build cost of adding a glyph, printed for the record (the
    /// render thread pays it the first time a string shows a character).
    @Test func addingAGlyphIsCheap() {
        let (font, _) = loggingFont(characters: "")
        let text = String((0x4E00..<0x4E00 + 40).compactMap { UnicodeScalar($0).map(Character.init) })
        let start = Date()
        _ = font.glyphs(for: text)
        let ms = Date().timeIntervalSince(start) * 1000 / 40
        print("RAVEHoloFont: \(String(format: "%.2f", ms)) ms per CJK glyph")
        #expect(ms < 50)
    }
}

extension RAVEHoloFont.AtlasUpdate: Equatable {
    public static func == (a: Self, b: Self) -> Bool {
        a.revision == b.revision && a.rows == b.rows && a.width == b.width && a.height == b.height
    }
}

/// A renderer built before the glyphs existed draws them: the atlas grows,
/// `allocations` makes the taller texture, `encode` fills it.
@Suite struct RAVEHoloFontRenderTests {
    @Test func glyphsAddedAfterTheRendererStillLight() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice() else { return }
        let (font, _) = RAVEHoloFontTests().loggingFont(characters: "")
        let helper = RAVEHoloRenderTests()
        // Made with an empty font: its atlas texture is 64 texels tall.
        let renderer = try RAVEHoloRenderer(device: device,
                                            configuration: .init(colorFormat: .rgba16Float, depthFormat: .depth32Float,
                                                                 maxViewCount: 1, slots: 1),
                                            font: font)
        _ = try helper.renderOnBlack(RAVEHoloScene(), font: font, renderer: renderer)
        // Lots of new characters: the atlas grows past that first texture,
        // and the drawn ones sit in rows it never had.
        let many = String((0x4E00..<0x4E00 + 60).compactMap { UnicodeScalar($0).map(Character.init) })
        _ = font.glyphs(for: many)
        var panel = RAVEHoloPanel(transform: matrix_identity_float4x4)
        panel.text("Жé", font: font, x: -0.02, y: -0.008, capHeight: 0.016, color: SIMD4(1, 1, 1, 1))
        #expect(panel.quads.count == 2)
        #expect(panel.quads.allSatisfy { $0.params.w > 64 })
        var scene = RAVEHoloScene()
        scene.panels = [panel]
        let image = try #require(try helper.renderOnBlack(scene, font: font, renderer: renderer))
        let peak = stride(from: 0, to: image.count, by: 4).map { image[$0] }.max() ?? 0
        #expect(peak > 0.6)
    }

    /// `RAVEHOLO_FONT_SNAPSHOT=/x.png` renders a line of each script, for
    /// looking at the fallback faces next to the DIN ones.
    @Test func rendersMixedScripts() throws {
        var panel = RAVEHoloPanel(transform: matrix_identity_float4x4)
        let font = RAVEHoloTests.font
        let lines = ["HEALTH 100 · Volume", "Crème brûlée, Ærøskøbing, Łódź", "Громкость · Ελληνικά",
                     "音量 · 再生 · 次へ · 한국어", "e\u{0301} = é, A\u{030A} = Å"]
        for (i, line) in lines.enumerated() {
            panel.text(line, font: font, x: -0.04, y: 0.012 - Float(i) * 0.0075, capHeight: 0.004,
                       color: SIMD4(1, 0.56, 0.12, 1))
        }
        var scene = RAVEHoloScene()
        scene.panels = [panel]
        guard let image = try RAVEHoloRenderTests().renderOnBlack(scene, width: 1024) else { return }
        #expect(font.undrawable.isEmpty)
        if let path = ProcessInfo.processInfo.environment["RAVEHOLO_FONT_SNAPSHOT"] {
            RAVEHoloRenderTests.writePNG(image, width: 1024, height: 512, to: path)
        }
    }

    @Test func aRendererCatchesUpWhenTheAtlasGrowsUnderIt() throws {
        guard #available(macOS 26.0, *), let device = MTLCreateSystemDefaultDevice() else { return }
        let (font, _) = RAVEHoloFontTests().loggingFont(characters: "A")
        let renderer = try RAVEHoloRenderer(device: device,
                                            configuration: .init(colorFormat: .rgba16Float, depthFormat: .depth32Float,
                                                                 maxViewCount: 1, slots: 2),
                                            font: font)
        let before = renderer.allocations.compactMap { $0 as? MTLTexture }.map(\.height)
        let many = String((0x4E00..<0x4E00 + 60).compactMap { UnicodeScalar($0).map(Character.init) })
        _ = font.glyphs(for: many)
        let textures = renderer.allocations.compactMap { $0 as? MTLTexture }
        // Two slots at the new height, and the two old ones kept alive.
        #expect(textures.filter { $0.height == font.height }.count == 2)
        #expect(textures.count == 4)
        #expect(before.allSatisfy { $0 < font.height })
    }
}
