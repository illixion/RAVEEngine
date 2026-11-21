import Metal
import simd

/// Draws a `RAVEHoloScene` into a render pass the host owns.
///
/// The host keeps everything that is specific to how it presents — the pass
/// descriptor, targets, rasterisation rate map, viewports and vertex
/// amplification — and hands this an encoder that is already configured.
/// This keeps the pipeline, the per-slot buffers and the glyph atlas.
///
/// **Two encoder APIs, one renderer.** The shader source, pipelines, buffers,
/// atlas and capacity rules are shared; only the binding differs.
/// - **Metal 4** (`encode(_:encoder: MTL4RenderCommandEncoder, …)`): for a
///   host on `MTL4CommandBuffer` (LambdaVision, Oneiros). Binds through an
///   argument table by GPU address. Every buffer and the atlas are in
///   `allocations`; add them to the residency set the command buffer uses
///   (Metal 4 does no automatic residency), **every frame, after building the
///   scene and before `encode`**: the font adds glyphs as strings ask for
///   them, and an atlas that grew taller becomes new textures the moment
///   `allocations` is read. Device and macOS only: the simulator SDKs have no
///   Metal 4, so there this path (and `allocations`) is compiled out.
/// - **Metal 3** (`encode(_:encoder: any MTLRenderCommandEncoder, …)`): for a
///   host on a classic `MTLCommandBuffer` (Longwave's PCVR shell). Binds with
///   `setVertexBuffer` / `setFragmentBuffer` / `setFragmentTexture`, so
///   residency is automatic and there is no `allocations` step: the atlas
///   grows at the start of `encode`. Replaced atlas textures are kept alive by
///   the command buffer that referenced them, so use a command buffer that
///   retains its references (`makeCommandBuffer()`, not
///   `makeCommandBufferWithUnretainedReferences()`). The view-projections
///   travel with each call (`setVertexBytes`), so a host that draws **one pass
///   per eye** calls `encode` once per pass with that eye's single matrix and
///   the same scene and slot; the panel and quad data both passes read are the
///   same bytes. Builds for the simulator too.
///
/// Configure the pipeline to match the pass: `maxViewCount` 1 for one-view
/// passes (no amplification), `depthFormat` `.invalid` for a pass without a
/// depth attachment (HUD-style, no depth test), or the pass's depth format
/// with `depthTest` / `depthWrite`.
///
/// The atlas is one texture per slot, brought up to the font's `revision` at
/// the start of `encode` for that slot only, so a frame still in flight never
/// has its texture written under it (the same premise as the per-slot
/// buffers: the host does not reuse a slot until its frame is done). A glyph
/// in rows the slot's texture does not have yet (a Metal 4 host read
/// `allocations` before the scene grew the font) is left out for that one
/// frame rather than drawn from texels that are not there.
///
/// Not thread-safe: one render thread owns it (`allocations` included).
///
/// Marked `@available(macOS 26)` (where Metal 4 arrived) rather than raising
/// the package's macOS floor.
@available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
public final class RAVEHoloRenderer {
    public struct Configuration: Sendable {
        public var colorFormat: MTLPixelFormat
        /// The pass's depth attachment, `.invalid` for a pass without one
        /// (then nothing is depth-tested or written, whatever `depthTest` and
        /// `depthWrite` say).
        public var depthFormat: MTLPixelFormat
        public var rasterSampleCount: Int
        /// Views per draw through vertex amplification: 2 for a host that
        /// draws both eyes in one pass, 1 for one pass per eye.
        public var maxViewCount: Int
        /// Frames in flight: one buffer set per slot.
        public var slots: Int
        /// Depth test against the pass (reverse-Z) — nearer content hides the
        /// holograms. Writing depth matters where the compositor reprojects
        /// by the pass's depth.
        public var depthTest: Bool
        public var depthWrite: Bool
        public var maxPanels: Int
        public var maxQuads: Int
        /// The drawable's tracking-areas texture format (`r8Uint` on device),
        /// or `.invalid` for a host without tracking areas. When set,
        /// `encodeTargets` is available.
        public var trackingFormat: MTLPixelFormat
        /// Depth attachment of the target pass, `.invalid` for none. With
        /// one, targets are depth-tested (reverse-Z, `>=`) so a control behind
        /// scene geometry is not selectable — use the pass's depth after the
        /// panels were drawn with `depthWrite`, or the scene's own depth.
        public var trackingDepthFormat: MTLPixelFormat
        public var maxTargets: Int

        public init(colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat, rasterSampleCount: Int = 1,
                    maxViewCount: Int = 2, slots: Int = 3, depthTest: Bool = true, depthWrite: Bool = false,
                    maxPanels: Int = 32, maxQuads: Int = 4096,
                    trackingFormat: MTLPixelFormat = .invalid, trackingDepthFormat: MTLPixelFormat = .invalid,
                    maxTargets: Int = 64) {
            self.colorFormat = colorFormat; self.depthFormat = depthFormat
            self.rasterSampleCount = rasterSampleCount; self.maxViewCount = maxViewCount
            self.slots = slots; self.depthTest = depthTest; self.depthWrite = depthWrite
            self.maxPanels = maxPanels; self.maxQuads = maxQuads
            self.trackingFormat = trackingFormat; self.trackingDepthFormat = trackingDepthFormat
            self.maxTargets = maxTargets
        }
    }

    /// Look knobs, read every encode.
    public struct Style: Sendable {
        /// Scanline pitch across the panel (m) and how much they darken (0…1).
        public var scanlinePitch: Float = 0.0014
        public var scanlineDepth: Float = 0.22
        /// Brightness dip of the flicker (0…1).
        public var flickerDepth: Float = 0.06
        public init() {}
    }

    public enum Error: Swift.Error { case buffer, function(String), texture }

    public let configuration: Configuration
    public let font: RAVEHoloFont
    public var style = Style()

    // Classic pipeline and depth states: both encoder APIs take them.
    private let pipeline: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState
    #if !targetEnvironment(simulator)
    private let arguments: MTL4ArgumentTable
    #endif
    private let device: MTLDevice
    private var atlases: [MTLTexture]
    /// Per slot: the font revision its texture holds, nil for a new blank one.
    private var atlasRevisions: [Int?]
    /// Textures replaced by taller ones, kept alive (and resident) until every
    /// frame that may still sample them is done.
    private var retired: [(texture: MTLTexture, encodesLeft: Int)] = []
    private let frameBuffer: MTLBuffer
    private let panelBuffer: MTLBuffer
    private let quadBuffer: MTLBuffer
    private let targetPipeline: MTLRenderPipelineState?
    private let targetDepthState: MTLDepthStencilState?
    private let targetBuffer: MTLBuffer?

    private static let frameStride = 256
    private static let panelStride = MemoryLayout<PanelGPU>.stride
    private static let quadStride = MemoryLayout<QuadGPU>.stride

    // Shader binding indices (see RAVEHoloShaders): the same for both APIs.
    private enum Bind {
        static let frame = 0, panels = 1, quads = 2, atlas = 0
    }

    public init(device: MTLDevice, configuration: Configuration, font: RAVEHoloFont) throws {
        self.configuration = configuration
        self.font = font
        let library = try device.makeLibrary(source: RAVEHoloShaders.source, options: nil)
        guard let vertex = library.makeFunction(name: "holoVertex") else { throw Error.function("holoVertex") }
        guard let fragment = library.makeFunction(name: "holoFragment") else { throw Error.function("holoFragment") }
        guard let targetFragment = library.makeFunction(name: "holoTargetFragment") else {
            throw Error.function("holoTargetFragment")
        }

        let pd = MTLRenderPipelineDescriptor()
        pd.label = "RAVEHolo"
        pd.vertexFunction = vertex
        pd.fragmentFunction = fragment
        pd.colorAttachments[0].pixelFormat = configuration.colorFormat
        pd.colorAttachments[0].isBlendingEnabled = true
        pd.colorAttachments[0].sourceRGBBlendFactor = .one
        pd.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        pd.colorAttachments[0].sourceAlphaBlendFactor = .one
        pd.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pd.depthAttachmentPixelFormat = configuration.depthFormat
        pd.rasterSampleCount = configuration.rasterSampleCount
        pd.maxVertexAmplificationCount = configuration.maxViewCount
        pipeline = try device.makeRenderPipelineState(descriptor: pd)

        let hasDepth = configuration.depthFormat != .invalid
        let dd = MTLDepthStencilDescriptor()
        dd.depthCompareFunction = hasDepth && configuration.depthTest ? .greaterEqual : .always
        dd.isDepthWriteEnabled = hasDepth && configuration.depthWrite
        guard let ds = device.makeDepthStencilState(descriptor: dd) else { throw Error.buffer }
        depthState = ds

        #if !targetEnvironment(simulator)
        let at = MTL4ArgumentTableDescriptor()
        at.maxBufferBindCount = 3
        at.maxTextureBindCount = 1
        arguments = try device.makeArgumentTable(descriptor: at)
        #endif

        self.device = device
        let slots = configuration.slots
        guard let whole = font.update(since: nil) else { throw Error.texture }
        var textures: [MTLTexture] = []
        for _ in 0..<slots {
            guard let texture = Self.makeAtlas(device: device, whole) else { throw Error.texture }
            textures.append(texture)
        }
        atlases = textures
        atlasRevisions = Array(repeating: Optional(whole.revision), count: slots)

        guard let f = device.makeBuffer(length: Self.frameStride * slots, options: .storageModeShared),
              let p = device.makeBuffer(length: Self.panelStride * configuration.maxPanels * slots, options: .storageModeShared),
              let q = device.makeBuffer(length: Self.quadStride * configuration.maxQuads * slots, options: .storageModeShared)
        else { throw Error.buffer }
        f.label = "RAVEHolo.frame"; p.label = "RAVEHolo.panels"; q.label = "RAVEHolo.quads"
        frameBuffer = f; panelBuffer = p; quadBuffer = q

        // Tracking areas: its own single-sample pass writing each target's
        // render value, so it works whatever the colour pass's sample count
        // (an integer tracking texture cannot join an MSAA pass).
        if configuration.trackingFormat != .invalid {
            let tp = MTLRenderPipelineDescriptor()
            tp.label = "RAVEHolo.targets"
            tp.vertexFunction = vertex
            tp.fragmentFunction = targetFragment
            tp.colorAttachments[0].pixelFormat = configuration.trackingFormat
            tp.depthAttachmentPixelFormat = configuration.trackingDepthFormat
            tp.rasterSampleCount = 1
            tp.maxVertexAmplificationCount = configuration.maxViewCount
            targetPipeline = try device.makeRenderPipelineState(descriptor: tp)
            let td = MTLDepthStencilDescriptor()
            td.depthCompareFunction = configuration.trackingDepthFormat != .invalid ? .greaterEqual : .always
            td.isDepthWriteEnabled = false
            targetDepthState = device.makeDepthStencilState(descriptor: td)
            guard let t = device.makeBuffer(length: Self.quadStride * configuration.maxTargets * slots,
                                            options: .storageModeShared) else { throw Error.buffer }
            t.label = "RAVEHolo.targets"
            targetBuffer = t
        } else {
            targetPipeline = nil; targetDepthState = nil; targetBuffer = nil
        }
    }

    #if !targetEnvironment(simulator)
    /// Everything the Metal 4 draw touches, for the command buffer's
    /// residency set. Read it every frame after building the scene: if the
    /// font grew taller, this is where the taller atlas textures are made.
    /// A Metal 3 host does not need it.
    public var allocations: [MTLAllocation] {
        growAtlasesIfNeeded()
        return atlases + retired.map(\.texture) + [frameBuffer, panelBuffer, quadBuffer]
            + (targetBuffer.map { [$0] } ?? [])
    }
    #endif

    /// New, blank textures at the font's height for every slot. Creating one
    /// writes nothing a frame in flight reads; each is filled when its slot
    /// next encodes.
    private func growAtlasesIfNeeded() {
        let height = font.height
        for slot in atlases.indices where atlases[slot].height < height {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: font.width,
                                                              height: height, mipmapped: false)
            td.usage = .shaderRead
            td.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: td) else { continue }
            texture.label = "RAVEHolo.atlas"
            retired.append((atlases[slot], configuration.slots + 1))
            atlases[slot] = texture
            atlasRevisions[slot] = nil
        }
    }

    /// Bring slot `slot`'s atlas up to the font, as far as its height goes.
    /// Its previous frame is done (the slot is being reused), so writing it
    /// cannot race the GPU.
    private func syncAtlas(slot: Int) {
        retired = retired.compactMap { $0.encodesLeft > 1 ? ($0.texture, $0.encodesLeft - 1) : nil }
        guard var update = font.update(since: atlasRevisions[slot]) else { return }
        let texture = atlases[slot]
        if update.rows.upperBound > texture.height {
            let rows = update.rows.lowerBound..<min(update.rows.upperBound, texture.height)
            update.pixels = Array(update.pixels.prefix(rows.count * update.width))
            update.rows = rows
            // Not caught up: the rest waits for the taller texture.
            Self.write(update, into: texture)
            return
        }
        Self.write(update, into: texture)
        atlasRevisions[slot] = update.revision
    }

    private static func makeAtlas(device: MTLDevice, _ whole: RAVEHoloFont.AtlasUpdate) -> MTLTexture? {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: whole.width,
                                                          height: whole.height, mipmapped: false)
        td.usage = .shaderRead
        td.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: td) else { return nil }
        texture.label = "RAVEHolo.atlas"
        write(whole, into: texture)
        return texture
    }

    private static func write(_ update: RAVEHoloFont.AtlasUpdate, into texture: MTLTexture) {
        guard !update.rows.isEmpty else { return }
        update.pixels.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, update.rows.lowerBound, update.width, update.rows.count),
                            mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: update.width)
        }
    }

    // MARK: Shared preparation

    private func panelOffset(slot: Int) -> Int { slot * configuration.maxPanels * Self.panelStride }
    private func quadOffset(slot: Int) -> Int { slot * configuration.maxQuads * Self.quadStride }
    private func targetOffset(slot: Int) -> Int { slot * configuration.maxTargets * Self.quadStride }

    /// Atlas sync and the panel and quad data for `scene` in `slot`. Returns
    /// the quad count, 0 for nothing to draw. Panels or quads past the
    /// configured capacity are dropped.
    private func prepareScene(_ scene: RAVEHoloScene, slot: Int) -> Int {
        syncAtlas(slot: slot)
        writePanels(scene, slot: slot)
        let quads = (quadBuffer.contents() + quadOffset(slot: slot))
            .bindMemory(to: QuadGPU.self, capacity: configuration.maxQuads)
        var quadCount = 0
        let atlasHeight = Float(atlases[slot].height)
        for (pi, panel) in scene.panels.prefix(configuration.maxPanels).enumerated() {
            for q in panel.quads {
                guard quadCount < configuration.maxQuads else { break }
                if q.kind == .glyph, q.params.w > atlasHeight { continue }
                quads[quadCount] = QuadGPU(rect: q.rect, params: q.params, color: q.color,
                                           panel: UInt32(pi), kind: q.kind.rawValue, pad0: 0, pad1: 0)
                quadCount += 1
            }
        }
        return quadCount
    }

    /// The targets carrying a render value, written into the slot's target
    /// buffer (with the panels they sit on). Returns how many.
    private func prepareTargets(_ scene: RAVEHoloScene, renderValues: [UInt64: UInt32], slot: Int,
                                into targetBuffer: MTLBuffer) -> Int {
        writePanels(scene, slot: slot)
        let out = (targetBuffer.contents() + targetOffset(slot: slot))
            .bindMemory(to: QuadGPU.self, capacity: configuration.maxTargets)
        var count = 0
        for (pi, panel) in scene.panels.prefix(configuration.maxPanels).enumerated() where panel.opacity > 0.01 {
            for t in panel.targets {
                guard count < configuration.maxTargets, let value = renderValues[t.id], value != 0 else { continue }
                out[count] = QuadGPU(rect: t.rect, params: t.wedge ?? SIMD4(t.corner, 0, 0, 0), color: .zero,
                                     panel: UInt32(pi), kind: t.wedge == nil ? 0 : RAVEHoloQuad.Kind.wedge.rawValue,
                                     pad0: value, pad1: 0)
                count += 1
            }
        }
        return count
    }

    /// Per-panel data both passes read. Writing it twice for one slot (the
    /// target pass, or a second per-eye pass) writes the same bytes.
    private func writePanels(_ scene: RAVEHoloScene, slot: Int) {
        let panels = (panelBuffer.contents() + panelOffset(slot: slot))
            .bindMemory(to: PanelGPU.self, capacity: configuration.maxPanels)
        for (pi, panel) in scene.panels.prefix(configuration.maxPanels).enumerated() {
            panels[pi] = PanelGPU(model: panel.transform, params: SIMD4(panel.opacity, panel.seed, max(0, panel.brightness), 0))
        }
    }

    /// Per-frame constants. `viewProjections[1]` (the second amplified view)
    /// falls back to the first for a one-view pass.
    private func frameConstants(viewProjections: [simd_float4x4], time: Float) -> FrameGPU {
        let first = viewProjections[0]
        return FrameGPU(viewProjection: (first, viewProjections.count > 1 ? viewProjections[1] : first),
                        params: SIMD4(time, style.scanlinePitch, style.scanlineDepth, style.flickerDepth))
    }

    // MARK: Metal 4

    #if !targetEnvironment(simulator)
    /// Encode `scene` into a configured Metal 4 encoder. `viewProjections`
    /// are world → clip per view (reverse-Z), indexed by amplification id.
    /// Panels or quads past the configured capacity are dropped.
    public func encode(_ scene: RAVEHoloScene, encoder: MTL4RenderCommandEncoder,
                       viewProjections: [simd_float4x4], slot: Int, time: Float) {
        guard !scene.panels.isEmpty, !viewProjections.isEmpty else { return }
        let slot = slot % configuration.slots
        let quadCount = prepareScene(scene, slot: slot)
        writeFrame(frameConstants(viewProjections: viewProjections, time: time), slot: slot)
        guard quadCount > 0 else { return }

        encoder.pushDebugGroup("RAVEHolo")
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depthState)
        encoder.setCullMode(.none)
        encoder.setArgumentTable(arguments, stages: [.vertex, .fragment])
        arguments.setAddress(frameBuffer.gpuAddress + UInt64(slot * Self.frameStride), index: Bind.frame)
        arguments.setAddress(panelBuffer.gpuAddress + UInt64(panelOffset(slot: slot)), index: Bind.panels)
        arguments.setAddress(quadBuffer.gpuAddress + UInt64(quadOffset(slot: slot)), index: Bind.quads)
        arguments.setTexture(atlases[slot].gpuResourceID, index: Bind.atlas)
        encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: quadCount)
        encoder.popDebugGroup()
    }

    /// Encode the scene's targets into a Metal 4 pass whose colour attachment
    /// 0 is the drawable's tracking-areas texture (cleared to 0), same
    /// layout, viewports, rate map and amplification as the colour pass.
    /// `renderValues` maps a target id to the render value its tracking area
    /// was given this frame (`RAVEHoloCompositor.registerTargets`); targets
    /// without one are skipped. Returns how many were drawn. Call after, or
    /// instead of, `encode` for the same scene and slot.
    @discardableResult
    public func encodeTargets(_ scene: RAVEHoloScene, renderValues: [UInt64: UInt32],
                              encoder: MTL4RenderCommandEncoder,
                              viewProjections: [simd_float4x4], slot: Int) -> Int {
        guard let targetPipeline, let targetDepthState, let targetBuffer,
              !viewProjections.isEmpty, !renderValues.isEmpty else { return 0 }
        let slot = slot % configuration.slots
        // The target pass does not animate: keep the colour pass's time.
        let time = (frameBuffer.contents() + slot * Self.frameStride).bindMemory(to: FrameGPU.self, capacity: 1)
            .pointee.params.x
        writeFrame(frameConstants(viewProjections: viewProjections, time: time), slot: slot)
        let count = prepareTargets(scene, renderValues: renderValues, slot: slot, into: targetBuffer)
        guard count > 0 else { return 0 }
        encoder.pushDebugGroup("RAVEHolo.targets")
        encoder.setRenderPipelineState(targetPipeline)
        encoder.setDepthStencilState(targetDepthState)
        encoder.setCullMode(.none)
        encoder.setArgumentTable(arguments, stages: [.vertex, .fragment])
        arguments.setAddress(frameBuffer.gpuAddress + UInt64(slot * Self.frameStride), index: Bind.frame)
        arguments.setAddress(panelBuffer.gpuAddress + UInt64(panelOffset(slot: slot)), index: Bind.panels)
        arguments.setAddress(targetBuffer.gpuAddress + UInt64(targetOffset(slot: slot)), index: Bind.quads)
        encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
        encoder.popDebugGroup()
        return count
    }

    /// The Metal 4 path reads the frame constants by address, from the slot's
    /// region of the frame buffer.
    private func writeFrame(_ frame: FrameGPU, slot: Int) {
        (frameBuffer.contents() + slot * Self.frameStride).bindMemory(to: FrameGPU.self, capacity: 1).pointee = frame
    }
    #endif

    // MARK: Metal 3

    /// Encode `scene` into a configured classic (Metal 3) encoder.
    /// `viewProjections` are world → clip per view (reverse-Z), indexed by
    /// amplification id: one matrix for a one-view pass (the host's per-eye
    /// passes, `maxViewCount` 1), two for an amplified stereo pass. They are
    /// copied into the encoder (`setVertexBytes`), so calling this once per
    /// eye pass with the same scene and slot draws each eye with its own
    /// matrix. Grows the atlas when the font did (no `allocations` step).
    /// Panels or quads past the configured capacity are dropped.
    public func encode(_ scene: RAVEHoloScene, encoder: any MTLRenderCommandEncoder,
                       viewProjections: [simd_float4x4], slot: Int, time: Float) {
        guard !scene.panels.isEmpty, !viewProjections.isEmpty else { return }
        let slot = slot % configuration.slots
        growAtlasesIfNeeded()
        let quadCount = prepareScene(scene, slot: slot)
        guard quadCount > 0 else { return }
        var frame = frameConstants(viewProjections: viewProjections, time: time)

        encoder.pushDebugGroup("RAVEHolo")
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depthState)
        encoder.setCullMode(.none)
        encoder.setVertexBytes(&frame, length: MemoryLayout<FrameGPU>.stride, index: Bind.frame)
        encoder.setFragmentBytes(&frame, length: MemoryLayout<FrameGPU>.stride, index: Bind.frame)
        encoder.setVertexBuffer(panelBuffer, offset: panelOffset(slot: slot), index: Bind.panels)
        encoder.setFragmentBuffer(panelBuffer, offset: panelOffset(slot: slot), index: Bind.panels)
        encoder.setVertexBuffer(quadBuffer, offset: quadOffset(slot: slot), index: Bind.quads)
        encoder.setFragmentBuffer(quadBuffer, offset: quadOffset(slot: slot), index: Bind.quads)
        encoder.setFragmentTexture(atlases[slot], index: Bind.atlas)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: quadCount)
        encoder.popDebugGroup()
    }

    /// Encode the scene's targets into a classic (Metal 3) pass whose colour
    /// attachment 0 is the drawable's tracking-areas texture (cleared to 0),
    /// same layout, viewport and rate map as the colour pass; one call per
    /// eye pass for a per-eye host, like `encode`. `renderValues` maps a
    /// target id to the render value its tracking area was given this frame
    /// (`RAVEHoloCompositor.registerTargets`); targets without one are
    /// skipped. Returns how many were drawn.
    @discardableResult
    public func encodeTargets(_ scene: RAVEHoloScene, renderValues: [UInt64: UInt32],
                              encoder: any MTLRenderCommandEncoder,
                              viewProjections: [simd_float4x4], slot: Int) -> Int {
        guard let targetPipeline, let targetDepthState, let targetBuffer,
              !viewProjections.isEmpty, !renderValues.isEmpty else { return 0 }
        let slot = slot % configuration.slots
        let count = prepareTargets(scene, renderValues: renderValues, slot: slot, into: targetBuffer)
        guard count > 0 else { return 0 }
        // Only the vertex stage reads the frame; time does not matter here.
        var frame = frameConstants(viewProjections: viewProjections, time: 0)
        encoder.pushDebugGroup("RAVEHolo.targets")
        encoder.setRenderPipelineState(targetPipeline)
        encoder.setDepthStencilState(targetDepthState)
        encoder.setCullMode(.none)
        encoder.setVertexBytes(&frame, length: MemoryLayout<FrameGPU>.stride, index: Bind.frame)
        encoder.setVertexBuffer(panelBuffer, offset: panelOffset(slot: slot), index: Bind.panels)
        encoder.setVertexBuffer(targetBuffer, offset: targetOffset(slot: slot), index: Bind.quads)
        encoder.setFragmentBuffer(targetBuffer, offset: targetOffset(slot: slot), index: Bind.quads)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
        encoder.popDebugGroup()
        return count
    }

    // Mirrors HoloFrame / HoloPanelGPU / HoloQuadGPU in the shader source.
    private struct FrameGPU {
        var viewProjection: (simd_float4x4, simd_float4x4)
        var params: SIMD4<Float>
    }
    private struct PanelGPU {
        var model: simd_float4x4
        var params: SIMD4<Float>
    }
    private struct QuadGPU {
        var rect: SIMD4<Float>
        var params: SIMD4<Float>
        var color: SIMD4<Float>
        var panel: UInt32
        var kind: UInt32
        var pad0: UInt32
        var pad1: UInt32
    }
}
