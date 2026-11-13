import CoreGraphics
import CoreText
import DebugLog
import Foundation

/// A signed-distance-field glyph atlas for in-world holographic text.
///
/// Each glyph is rasterised on the CPU at `emPixels`, thresholded, and turned
/// into a signed distance by an exact Euclidean distance transform, so text
/// stays sharp at any size and angle the headset views it from. The atlas is
/// one channel, 0.5 on the outline, above inside, below outside, `spread`
/// pixels either way.
///
/// **The atlas grows with what is drawn.** `characters` is only what is built
/// up front; any other character a string asks for (`glyphs(for:)`, which
/// `RAVEHoloPanel.text` calls) is added then, packed into free atlas space
/// without moving a glyph already placed, and `revision` goes up so a
/// renderer re-uploads before drawing. Before 2026-11-13 the atlas was a fixed
/// set of capitals and every other character drew nothing, silently.
///
/// A glyph is one grapheme cluster, shaped by CoreText as a line: an accent
/// typed as e + U+0301 draws as é (and is the same dictionary key, since
/// Swift compares characters by canonical equivalence), and characters the
/// preferred DIN faces lack come from the system's cascade list for the
/// user's languages, so Cyrillic, Greek, CJK and the rest draw in a system
/// face at the same size. A character no installed font can draw is logged
/// once (`undrawable`) and advances half an em, blank.
///
/// Font choice is a preference list of PostScript names with a system
/// fallback, so no font file ships with the package.
///
/// **Threads.** Lock-guarded and callable from any thread, the render thread
/// included (the Engine's isolation rule). Adding glyphs rasterises outside
/// the lock, about a millisecond per glyph in a release build, so a host that
/// knows a long new string is coming (a chat line, a localisation switch)
/// can `prepare(_:)` it off the render thread first.
public final class RAVEHoloFont: @unchecked Sendable {
    public struct Glyph: Sendable, Equatable {
        /// Advance, in em.
        public var advance: Float
        /// Quad placement relative to the pen at the baseline, in em
        /// (x right, y up), spread padding included.
        public var origin: SIMD2<Float>
        public var size: SIMD2<Float>
        /// Atlas rectangle in texels (x0, y0, x1, y1), y down. Texels, not
        /// normalised coordinates, so a glyph's place survives the atlas
        /// growing taller; the shader divides by the texture's size.
        public var texels: SIMD4<Float>
    }

    /// What changed in the atlas, for a renderer catching up from an older
    /// revision (`update(since:)`).
    public struct AtlasUpdate: Sendable {
        public var revision: Int
        public var width: Int
        public var height: Int
        /// The rows that differ from the older revision; every row when the
        /// renderer had none, or the history no longer reaches back.
        public var rows: Range<Int>
        /// Row-major R8 values of `rows`, `width` per row.
        public var pixels: [UInt8]
    }

    public let fontName: String
    public let emPixels: Int
    public let spread: Int
    /// Cap height, in em — what a caller sizing "a line of capitals" wants.
    public let capHeight: Float
    /// Atlas width in texels; it never changes. The height grows.
    public let width: Int
    /// The tallest the atlas may grow (texels). Glyphs past it are not drawn
    /// and the first one is logged.
    public let maxHeight: Int

    /// Printable ASCII and a little HUD punctuation, built up front so the
    /// common case never adds a glyph mid-frame.
    public static let defaultCharacters: String = {
        var s = String((0x20...0x7E).map { Character(UnicodeScalar(UInt8($0))) })
        s += "·°…–—•×±²³µ"
        return s
    }()

    /// Condensed, square-shouldered faces first; the first one installed wins.
    public static let defaultFontNames = ["DINCondensed-Bold", "DINAlternate-Bold"]

    private let font: CTFont
    private let log: DebugLogger
    private let lock = NSLock()
    private var state: State

    private struct State {
        var height: Int
        var pixels: [UInt8]
        var glyphs: [Character: Glyph] = [:]
        var undrawable: Set<Character> = []
        var shelves: [Shelf] = []
        var nextShelfY = 1
        var revision = 0
        /// (revision, rows it touched), newest last, bounded.
        var history: [(revision: Int, rows: Range<Int>)] = []
        var loggedFull = false
    }
    private struct Shelf { var y: Int; var height: Int; var x: Int }

    public convenience init(characters: String = RAVEHoloFont.defaultCharacters,
                            fontNames: [String] = RAVEHoloFont.defaultFontNames,
                            emPixels: Int = 64, spread: Int = 8,
                            log: DebugLogger = DebugLogger(subsystem: "RAVEEngine", category: "HoloFont")) {
        self.init(font: Self.resolveFont(names: fontNames, size: CGFloat(emPixels)),
                  characters: characters, emPixels: emPixels, spread: spread, log: log)
    }

    /// `font` gets the system cascade list for the preferred languages unless
    /// it already carries one, so scripts it lacks still draw.
    public init(font: CTFont, characters: String, emPixels: Int, spread: Int,
                width: Int = 1024, maxHeight: Int = 4096,
                log: DebugLogger = DebugLogger(subsystem: "RAVEEngine", category: "HoloFont")) {
        self.font = Self.cascading(font)
        self.emPixels = emPixels
        self.spread = spread
        self.width = width
        self.maxHeight = max(64, maxHeight)
        self.log = log
        fontName = CTFontCopyPostScriptName(font) as String
        capHeight = Float(CTFontGetCapHeight(font)) / Float(emPixels)
        state = State(height: 64, pixels: [UInt8](repeating: 0, count: width * 64))
        // Built up front: tallest first packs the shelves tightest.
        _ = glyphs(for: characters, sortTallestFirst: true)
        // The initial build is revision 0: a renderer uploads it whole anyway.
        lock.withLock { state.revision = 0; state.history = [] }
    }

    // MARK: Reading

    /// Every glyph placed so far. Reading it never adds one; `glyph(_:)` and
    /// `glyphs(for:)` do.
    public var glyphs: [Character: Glyph] { lock.withLock { state.glyphs } }
    /// Atlas height in texels; grows by doubling as glyphs are added.
    public var height: Int { lock.withLock { state.height } }
    /// Row-major R8 distance values, `width × height`.
    public var pixels: [UInt8] { lock.withLock { state.pixels } }
    /// Goes up whenever glyphs were added (the atlas changed).
    public var revision: Int { lock.withLock { state.revision } }
    /// Characters no installed font draws (logged once each).
    public var undrawable: Set<Character> { lock.withLock { state.undrawable } }

    /// The glyph for `character`, adding it to the atlas if it is new.
    public func glyph(_ character: Character) -> Glyph {
        glyphs(for: String(character))[0]
    }

    /// One glyph per character of `text`, adding any the atlas lacks.
    /// Characters that cannot be drawn come back blank, half an em wide.
    public func glyphs(for text: String) -> [Glyph] {
        glyphs(for: text, sortTallestFirst: false)
    }

    /// Add every glyph `text` needs now, e.g. off the render thread before a
    /// new string first shows.
    public func prepare(_ text: String) {
        _ = glyphs(for: text)
    }

    /// Width of `text` in em.
    public func advance(of text: String) -> Float {
        glyphs(for: text).reduce(0) { $0 + $1.advance }
    }

    /// The atlas as it differs from `revision` (nil: nothing to upload). Pass
    /// nil for the whole atlas.
    public func update(since revision: Int?) -> AtlasUpdate? {
        lock.withLock {
            if let revision, revision == state.revision { return nil }
            var rows = 0..<state.height
            if let revision, let oldest = state.history.first?.revision, oldest <= revision + 1 {
                let touched = state.history.filter { $0.revision > revision }.map(\.rows)
                if let lo = touched.map(\.lowerBound).min(), let hi = touched.map(\.upperBound).max() {
                    rows = lo..<hi
                }
            }
            let bytes = Array(state.pixels[(rows.lowerBound * width)..<(rows.upperBound * width)])
            return AtlasUpdate(revision: state.revision, width: width, height: state.height, rows: rows, pixels: bytes)
        }
    }

    // MARK: Adding glyphs

    private static let blankAdvance: Float = 0.5

    private func glyphs(for text: String, sortTallestFirst: Bool) -> [Glyph] {
        let characters = Array(text)
        let missing: [Character] = lock.withLock {
            var seen = Set<Character>()
            return characters.filter { state.glyphs[$0] == nil && seen.insert($0).inserted }
        }
        guard !missing.isEmpty else {
            return lock.withLock { characters.map { state.glyphs[$0] ?? Self.blank } }
        }
        var rasters = missing.map { rasterise($0) }
        if sortTallestFirst { rasters.sort { $0.h > $1.h } }

        var newlyUndrawable: [Character] = []
        var atlasFull = false
        let result: [Glyph] = lock.withLock {
            var lo = Int.max, hi = 0
            for r in rasters where state.glyphs[r.character] == nil {
                var glyph = r.glyph
                if r.undrawable {
                    state.undrawable.insert(r.character)
                    newlyUndrawable.append(r.character)
                } else if r.w > 0 {
                    guard let (px, py) = place(width: r.w, height: r.h) else {
                        if !state.loggedFull { state.loggedFull = true; atlasFull = true }
                        continue   // not stored: tried again if the atlas ever has room
                    }
                    for row in 0..<r.h {
                        // The raster is bottom-up (CoreGraphics); the atlas is top-down.
                        let src = (r.h - 1 - row) * r.w
                        let dst = (py + row) * width + px
                        state.pixels.replaceSubrange(dst..<(dst + r.w), with: r.field[src..<(src + r.w)])
                    }
                    glyph.texels = SIMD4(Float(px), Float(py), Float(px + r.w), Float(py + r.h))
                    lo = min(lo, py); hi = max(hi, py + r.h)
                }
                state.glyphs[r.character] = glyph
            }
            if hi > lo {
                state.revision += 1
                state.history.append((state.revision, lo..<hi))
                if state.history.count > 64 { state.history.removeFirst(state.history.count - 64) }
            }
            return characters.map { state.glyphs[$0] ?? Self.blank }
        }
        for c in newlyUndrawable {
            let scalars = c.unicodeScalars.map { String($0.value, radix: 16, uppercase: true) }.joined(separator: " ")
            log.warning("RAVEHoloFont: no installed font draws U+\(scalars, privacy: .private); it shows blank")
        }
        if atlasFull {
            log.warning("RAVEHoloFont: atlas full at \(width, privacy: .public)×\(maxHeight, privacy: .public); new glyphs show blank")
        }
        return result
    }

    private static let blank = Glyph(advance: blankAdvance, origin: .zero, size: .zero, texels: .zero)

    /// Append-only shelf packing: a glyph goes on the first shelf tall enough
    /// (and not much taller) with room, else on a new shelf; the atlas doubles
    /// in height when a shelf will not fit. Placed glyphs never move, so a
    /// scene laid out before a glyph was added still samples the right texels.
    /// Caller holds the lock.
    private func place(width w: Int, height h: Int) -> (Int, Int)? {
        guard w + 2 <= width else { return nil }
        for i in state.shelves.indices {
            let s = state.shelves[i]
            if h <= s.height, h * 4 >= s.height * 3 || s.height - h <= 6, s.x + w + 1 <= width {
                state.shelves[i].x += w + 1
                return (s.x, s.y)
            }
        }
        let y = state.nextShelfY
        guard y + h + 1 <= maxHeight else { return nil }
        while y + h + 1 > state.height {
            state.pixels.append(contentsOf: [UInt8](repeating: 0, count: width * state.height))
            state.height *= 2
        }
        state.shelves.append(Shelf(y: y, height: h, x: 1 + w + 1))
        state.nextShelfY = y + h + 1
        return (1, y)
    }

    private struct Raster {
        var character: Character
        var w = 0, h = 0
        var field: [UInt8] = []
        var glyph: Glyph
        var undrawable = false
    }

    /// Shape one grapheme cluster as a CoreText line (font fallback and
    /// combining marks included) and turn it into a distance field.
    private func rasterise(_ character: Character) -> Raster {
        let em = Float(emPixels)
        if character.isWhitespace || character.isNewline {
            let advance = character.isNewline ? 0 : lineAdvance(String(character))
            return Raster(character: character, glyph: Glyph(advance: advance / em, origin: .zero, size: .zero, texels: .zero))
        }
        // Precomposed where the font has it (é as one glyph, not e + a mark).
        let text = String(character).precomposedStringWithCanonicalMapping
        let line = makeLine(text)
        if !Self.draws(line) {
            return Raster(character: character, glyph: Self.blank, undrawable: true)
        }
        let advance = Float(CTLineGetTypographicBounds(line, nil, nil, nil))
        var bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        if bounds.isEmpty || bounds.isNull {
            // Bitmap faces (emoji) have no outline: take the typographic box.
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let w = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            bounds = CGRect(x: 0, y: -descent, width: w, height: ascent + descent)
        }
        guard !bounds.isEmpty else {
            return Raster(character: character, glyph: Glyph(advance: advance / em, origin: .zero, size: .zero, texels: .zero))
        }
        let x0 = Int(floor(bounds.minX)) - spread, y0 = Int(floor(bounds.minY)) - spread
        let w = Int(ceil(bounds.maxX)) + spread - x0, h = Int(ceil(bounds.maxY)) + spread - y0
        let coverage = Self.rasterise(line: line, originX: x0, originY: y0, width: w, height: h)
        let field = Self.signedDistanceField(coverage: coverage, width: w, height: h, spread: Float(spread))
        return Raster(character: character, w: w, h: h, field: field,
                      glyph: Glyph(advance: advance / em, origin: SIMD2(Float(x0), Float(y0)) / em,
                                   size: SIMD2(Float(w), Float(h)) / em, texels: .zero))
    }

    private func makeLine(_ text: String) -> CTLine {
        let attributes: [CFString: Any] = [kCTFontAttributeName: font,
                                           kCTForegroundColorFromContextAttributeName: true]
        let string = CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)!
        return CTLineCreateWithAttributedString(string)
    }

    private func lineAdvance(_ text: String) -> Float {
        Float(CTLineGetTypographicBounds(makeLine(text), nil, nil, nil))
    }

    /// False when shaping fell through to the LastResort face or a missing
    /// glyph: no installed font has this character.
    private static func draws(_ line: CTLine) -> Bool {
        let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
        guard !runs.isEmpty else { return false }
        for run in runs {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            if let value = attributes[kCTFontAttributeName] {
                let runFont = value as! CTFont
                if (CTFontCopyPostScriptName(runFont) as String) == "LastResort" { return false }
            }
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
            if glyphs.contains(0) { return false }
        }
        return true
    }

    // MARK: Building

    static func resolveFont(names: [String], size: CGFloat) -> CTFont {
        for name in names {
            let font = CTFontCreateWithName(name as CFString, size, nil)
            // CTFontCreateWithName silently substitutes a default when the
            // name is not installed; only a matching PostScript name counts.
            if (CTFontCopyPostScriptName(font) as String) == name { return font }
        }
        let traits: [CFString: Any] = [kCTFontWeightTrait: 0.4, kCTFontWidthTrait: -0.3]
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(
            CTFontCopyFontDescriptor(base), [kCTFontTraitsAttribute: traits] as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, size, nil)
    }

    /// The system's fallback faces for the user's languages, in order, so a
    /// Han character takes the Japanese, Chinese or Korean form the reader
    /// expects. CoreText falls back without this too, but by its own order.
    static func cascading(_ font: CTFont) -> CTFont {
        let descriptor = CTFontCopyFontDescriptor(font)
        if CTFontDescriptorCopyAttribute(descriptor, kCTFontCascadeListAttribute) != nil { return font }
        let languages = Locale.preferredLanguages as CFArray
        let cascade = CTFontCopyDefaultCascadeListForLanguages(font, languages) as? [CTFontDescriptor] ?? []
        guard !cascade.isEmpty else { return font }
        let withCascade = CTFontDescriptorCreateCopyWithAttributes(
            descriptor, [kCTFontCascadeListAttribute: cascade] as CFDictionary)
        return CTFontCreateWithFontDescriptor(withCascade, CTFontGetSize(font), nil)
    }

    /// 8-bit coverage, bottom-up rows.
    private static func rasterise(line: CTLine, originX: Int, originY: Int, width: Int, height: Int) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: width * height)
        buffer.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.textPosition = CGPoint(x: -originX, y: -originY)
            CTLineDraw(line, ctx)
        }
        // CGContext rows run top-down in memory; flip to bottom-up so row 0
        // is the glyph's lowest row, matching the y-up glyph metrics.
        var flipped = [UInt8](repeating: 0, count: width * height)
        for row in 0..<height {
            let src = row * width, dst = (height - 1 - row) * width
            flipped.replaceSubrange(dst..<(dst + width), with: buffer[src..<(src + width)])
        }
        return flipped
    }

    /// Signed distance from exact Euclidean transforms of the inside and the
    /// outside (Felzenszwalb & Huttenlocher), mapped so the outline is 0.5
    /// and ±`spread` pixels reach 1 and 0.
    static func signedDistanceField(coverage: [UInt8], width: Int, height: Int, spread: Float) -> [UInt8] {
        let inside = coverage.map { $0 >= 128 }
        let toInside = distanceTransform(width: width, height: height) { inside[$0] }
        let toOutside = distanceTransform(width: width, height: height) { !inside[$0] }
        return (0..<(width * height)).map { i in
            // Half a pixel either side puts the outline between the two runs.
            let d = inside[i] ? (toOutside[i].squareRoot() - 0.5) : -(toInside[i].squareRoot() - 0.5)
            let v = 0.5 + 0.5 * max(-1, min(1, d / spread))
            return UInt8((v * 255).rounded())
        }
    }

    /// Squared distance from every pixel to the nearest pixel where `isSource`.
    private static func distanceTransform(width: Int, height: Int, isSource: (Int) -> Bool) -> [Float] {
        let inf: Float = 1e20
        var grid = (0..<(width * height)).map { isSource($0) ? 0 : inf }
        var f = [Float](repeating: 0, count: max(width, height))
        var d = f
        func pass(count n: Int) {
            var v = [Int](repeating: 0, count: n)
            var z = [Float](repeating: 0, count: n + 1)
            var k = 0
            v[0] = 0; z[0] = -inf; z[1] = inf
            if n > 1 {
                for q in 1..<n {
                    var s: Float
                    repeat {
                        let p = v[k]
                        s = ((f[q] + Float(q * q)) - (f[p] + Float(p * p))) / Float(2 * (q - p))
                        if s <= z[k] { k -= 1 } else { break }
                    } while k >= 0
                    k += 1
                    v[k] = q; z[k] = s; z[k + 1] = inf
                }
            }
            k = 0
            for q in 0..<n {
                while z[k + 1] < Float(q) { k += 1 }
                let p = v[k]
                d[q] = Float((q - p) * (q - p)) + f[p]
            }
        }
        for x in 0..<width {
            for y in 0..<height { f[y] = grid[y * width + x] }
            pass(count: height)
            for y in 0..<height { grid[y * width + x] = d[y] }
        }
        for y in 0..<height {
            for x in 0..<width { f[x] = grid[y * width + x] }
            pass(count: width)
            for x in 0..<width { grid[y * width + x] = d[x] }
        }
        return grid
    }
}
