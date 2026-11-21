import Foundation
import Metal
import Testing
import simd
@testable import RAVEHolo

/// The classic (Metal 3) encode path, drawn the way a per-eye Compositor
/// Services host draws (Longwave's PCVR shell): one pass per view, one
/// view-projection each, `bgra8Unorm_srgb`, loaded rather than cleared, and
/// with or without a depth attachment. Classic command buffers only: no
/// residency set and no `allocations`.
@Suite struct RAVEHoloMetal3Tests {
    static let width = 256, height = 128

    /// A small panel: dark backing, a frame and "OK", 8 × 4 cm at the origin.
    static func scene(font: RAVEHoloFont = RAVEHoloTests.font, text: String = "OK") -> RAVEHoloScene {
        var panel = RAVEHoloPanel(transform: matrix_identity_float4x4)
        panel.fill(x: -0.02, y: -0.01, width: 0.04, height: 0.02, corner: 0.002, color: SIMD4(0.02, 0.02, 0.02, 0.6))
        panel.frame(x: -0.02, y: -0.01, width: 0.04, height: 0.02, corner: 0.002, line: 0.0006, color: SIMD4(1, 0.6, 0.1, 0.9))
        panel.text(text, font: font, x: 0, y: -0.006, capHeight: 0.012, alignment: .center, color: SIMD4(1, 1, 1, 1))
        var scene = RAVEHoloScene()
        scene.panels = [panel]
        return scene
    }

    /// Orthographic, reverse-Z, 8.4 × 4.2 cm across the frame, shifted
    /// `shift` in NDC x (a stand-in for the other eye's matrix).
    static func viewProjection(shift: Float = 0) -> simd_float4x4 {
        var vp = matrix_identity_float4x4
        vp.columns.0.x = 2 / 0.084
        vp.columns.1.y = 2 / 0.042
        vp.columns.2.z = 0.5
        vp.columns.3.z = 0.5
        vp.columns.3.x = shift
        return vp
    }

    static func texture(_ device: MTLDevice, _ format: MTLPixelFormat, private storage: Bool = false) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = storage ? .private : .shared
        return device.makeTexture(descriptor: d)
    }

    /// One pass into `color` (cleared to transparent black, as a fresh
    /// drawable would be after the host's own clear) with an optional depth
    /// attachment cleared to `clearDepth`.
    static func pass(color: MTLTexture, depth: MTLTexture? = nil, clearDepth: Double = 0) -> MTLRenderPassDescriptor {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        if let depth {
            pass.depthAttachment.texture = depth
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.clearDepth = clearDepth
            pass.depthAttachment.storeAction = .dontCare
        }
        return pass
    }

    static func setViewport(_ enc: MTLRenderCommandEncoder) {
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width), height: Double(height), znear: 0, zfar: 1))
    }

    /// BGRA8 bytes, row 0 at the top.
    static func read(_ texture: MTLTexture) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return bytes
    }

    /// Pixels with any alpha, and their mean x (pixels).
    static func coverage(_ bgra: [UInt8]) -> (count: Int, meanX: Float) {
        var count = 0, sumX = 0
        for y in 0..<height {
            for x in 0..<width where bgra[(y * width + x) * 4 + 3] > 8 {
                count += 1; sumX += x
            }
        }
        return (count, count == 0 ? 0 : Float(sumX) / Float(count))
    }

    static func alpha(_ bgra: [UInt8], x: Int, y: Int) -> UInt8 { bgra[(y * width + x) * 4 + 3] }

    static func run(_ device: MTLDevice, _ body: (MTLCommandBuffer) throws -> Void) throws {
        let queue = try #require(device.makeCommandQueue())
        let cb = try #require(queue.makeCommandBuffer())
        try body(cb)
        cb.commit()
        cb.waitUntilCompleted()
        #expect(cb.status == .completed, "\(String(describing: cb.error))")
    }

    /// No depth attachment (HUD-style, the shell's overlay pass), one view:
    /// light lands where the panel is and nowhere outside it.
    @Test func drawsIntoAPassWithoutDepth() throws {
        guard #available(macOS 26.0, iOS 26.0, visionOS 26.0, *), let device = MTLCreateSystemDefaultDevice() else { return }
        let holo = try RAVEHoloRenderer(device: device,
                                        configuration: .init(colorFormat: .bgra8Unorm_srgb, depthFormat: .invalid,
                                                             maxViewCount: 1, slots: 2, depthTest: false),
                                        font: RAVEHoloTests.font)
        let color = try #require(Self.texture(device, .bgra8Unorm_srgb))
        try Self.run(device) { cb in
            let enc = try #require(cb.makeRenderCommandEncoder(descriptor: Self.pass(color: color)))
            Self.setViewport(enc)
            holo.encode(Self.scene(), encoder: enc, viewProjections: [Self.viewProjection()], slot: 0, time: 0)
            enc.endEncoding()
        }
        let image = Self.read(color)
        let w = Self.width, h = Self.height
        // The backing covers the middle (a 4 × 2 cm panel in an 8.4 × 4.2 frame).
        #expect(Self.alpha(image, x: w / 2 - w / 6, y: h / 2 + h / 8) > 40)
        // Outside the panel: untouched.
        #expect(Self.alpha(image, x: 8, y: 8) == 0)
        #expect(Self.alpha(image, x: w - 8, y: h - 8) == 0)
        // The text adds light: some pixel near the centre is bright.
        var peak: UInt8 = 0
        for y in (h / 2 - 10)..<(h / 2 + 10) { for x in (w / 2 - 20)..<(w / 2 + 20) {
            peak = max(peak, image[(y * w + x) * 4 + 2])   // red
        } }
        #expect(peak > 150)
    }

    /// One pass per eye, as the shell draws: two passes in one command
    /// buffer, same scene and slot, each with its own single matrix. Each eye
    /// lands where its own matrix put it (the matrices travel with the call,
    /// not through a buffer the second call would overwrite).
    @Test func perEyePassesEachUseTheirOwnMatrix() throws {
        guard #available(macOS 26.0, iOS 26.0, visionOS 26.0, *), let device = MTLCreateSystemDefaultDevice() else { return }
        let holo = try RAVEHoloRenderer(device: device,
                                        configuration: .init(colorFormat: .bgra8Unorm_srgb, depthFormat: .invalid,
                                                             maxViewCount: 1, slots: 3, depthTest: false),
                                        font: RAVEHoloTests.font)
        let left = try #require(Self.texture(device, .bgra8Unorm_srgb))
        let right = try #require(Self.texture(device, .bgra8Unorm_srgb))
        let scene = Self.scene()
        try Self.run(device) { cb in
            for (target, shift) in [(left, Float(-0.4)), (right, Float(0.4))] {
                let enc = try #require(cb.makeRenderCommandEncoder(descriptor: Self.pass(color: target)))
                Self.setViewport(enc)
                holo.encode(scene, encoder: enc, viewProjections: [Self.viewProjection(shift: shift)], slot: 7, time: 1)
                enc.endEncoding()
            }
        }
        let l = Self.coverage(Self.read(left)), r = Self.coverage(Self.read(right))
        #expect(l.count > 500 && r.count > 500)
        #expect(abs(l.count - r.count) < l.count / 20)
        // 0.4 NDC is a fifth of the width each way.
        let expected = Float(Self.width) * 0.2
        #expect(abs(l.meanX - (Float(Self.width) / 2 - expected)) < 4)
        #expect(abs(r.meanX - (Float(Self.width) / 2 + expected)) < 4)
    }

    /// With a `.depth32Float` attachment and the depth test on (reverse-Z,
    /// `>=`): nearer content already in the pass hides the panel.
    @Test func depthTestHidesThePanelBehindNearerContent() throws {
        guard #available(macOS 26.0, iOS 26.0, visionOS 26.0, *), let device = MTLCreateSystemDefaultDevice() else { return }
        let holo = try RAVEHoloRenderer(device: device,
                                        configuration: .init(colorFormat: .bgra8Unorm_srgb, depthFormat: .depth32Float,
                                                             maxViewCount: 1, slots: 1, depthTest: true, depthWrite: true),
                                        font: RAVEHoloTests.font)
        var counts: [Int] = []
        // Panel at z = 0 → depth 0.5. Cleared to 0 (far): drawn; to 1 (near): hidden.
        for clear in [0.0, 1.0] {
            let color = try #require(Self.texture(device, .bgra8Unorm_srgb))
            let depth = try #require(Self.texture(device, .depth32Float, private: true))
            try Self.run(device) { cb in
                let enc = try #require(cb.makeRenderCommandEncoder(descriptor: Self.pass(color: color, depth: depth, clearDepth: clear)))
                Self.setViewport(enc)
                holo.encode(Self.scene(), encoder: enc, viewProjections: [Self.viewProjection()], slot: 0, time: 0)
                enc.endEncoding()
            }
            counts.append(Self.coverage(Self.read(color)).count)
        }
        #expect(counts[0] > 500)
        #expect(counts[1] == 0)
    }

    /// The font grows after the renderer was made: the Metal 3 path makes the
    /// taller atlas itself (there is no `allocations` step) and the new
    /// glyphs light.
    @Test func newGlyphsLightWithoutAnAllocationsStep() throws {
        guard #available(macOS 26.0, iOS 26.0, visionOS 26.0, *), let device = MTLCreateSystemDefaultDevice() else { return }
        let (font, _) = RAVEHoloFontTests().loggingFont(characters: "")
        let holo = try RAVEHoloRenderer(device: device,
                                        configuration: .init(colorFormat: .bgra8Unorm_srgb, depthFormat: .invalid,
                                                             maxViewCount: 1, slots: 1, depthTest: false),
                                        font: font)
        let many = String((0x4E00..<0x4E00 + 60).compactMap { UnicodeScalar($0).map(Character.init) })
        _ = font.glyphs(for: many)
        var panel = RAVEHoloPanel(transform: matrix_identity_float4x4)
        panel.text("Жé", font: font, x: -0.02, y: -0.008, capHeight: 0.016, color: SIMD4(1, 1, 1, 1))
        #expect(panel.quads.allSatisfy { $0.params.w > 64 })
        var scene = RAVEHoloScene()
        scene.panels = [panel]
        let color = try #require(Self.texture(device, .bgra8Unorm_srgb))
        try Self.run(device) { cb in
            let enc = try #require(cb.makeRenderCommandEncoder(descriptor: Self.pass(color: color)))
            Self.setViewport(enc)
            holo.encode(scene, encoder: enc, viewProjections: [Self.viewProjection()], slot: 0, time: 0)
            enc.endEncoding()
        }
        #expect(Self.coverage(Self.read(color)).count > 100)
    }

    /// The tracking-areas pass through a classic encoder writes each
    /// target's render value where it is drawn, 0 elsewhere.
    @Test func targetPassWritesRenderValues() throws {
        guard #available(macOS 26.0, iOS 26.0, visionOS 26.0, *), let device = MTLCreateSystemDefaultDevice() else { return }
        let holo = try RAVEHoloRenderer(device: device,
                                        configuration: .init(colorFormat: .bgra8Unorm_srgb, depthFormat: .invalid,
                                                             maxViewCount: 1, slots: 1, depthTest: false,
                                                             trackingFormat: .r8Uint),
                                        font: RAVEHoloTests.font)
        var panel = RAVEHoloPanel(transform: matrix_identity_float4x4)
        panel.button(11, label: "A", font: RAVEHoloTests.font, x: -0.04, y: -0.015, width: 0.035, height: 0.03)
        panel.button(12, label: "B", font: RAVEHoloTests.font, x: 0.005, y: -0.015, width: 0.035, height: 0.03)
        var scene = RAVEHoloScene()
        scene.panels = [panel]
        let tracking = try #require(Self.texture(device, .r8Uint))
        var drawn = 0
        try Self.run(device) { cb in
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = tracking
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.colorAttachments[0].storeAction = .store
            let enc = try #require(cb.makeRenderCommandEncoder(descriptor: pass))
            Self.setViewport(enc)
            drawn = holo.encodeTargets(scene, renderValues: [11: 3, 12: 9], encoder: enc,
                                       viewProjections: [Self.viewProjection()], slot: 0)
            enc.endEncoding()
        }
        #expect(drawn == 2)
        let w = Self.width, h = Self.height
        var bytes = [UInt8](repeating: 0, count: w * h)
        bytes.withUnsafeMutableBytes { raw in
            tracking.getBytes(raw.baseAddress!, bytesPerRow: w, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        func value(x: Float, y: Float) -> UInt8 {
            bytes[Int((0.5 - y / 0.042) * Float(h)) * w + Int((x / 0.084 + 0.5) * Float(w))]
        }
        #expect(value(x: -0.0225, y: 0) == 3)
        #expect(value(x: 0.0225, y: 0) == 9)
        #expect(value(x: 0, y: 0.019) == 0)
    }
}
