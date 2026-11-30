//
//  RAVEStageMesh.swift
//  RAVEStage
//
//  What the stage draws: skinned or rigid mesh parts with PBR materials, the
//  pipelines that draw them into any pass (the Compositor Services layer, an
//  offscreen eye), and the per-frame buffers a skinned model needs (a joint
//  palette and blend-shape vertices per in-flight frame).
//
//  The host fills these from whatever reads its files (spatial-ai-character
//  copies them out of RealityKit's loaded entities); the stage names no file
//  format and no animation system. Poses and shape weights arrive per frame.
//
//  Moved from spatial-ai-character's MetalSpace (2026-11-21).
//

import Foundation
import Metal
import simd

public enum RAVEStageError: Error, CustomStringConvertible {
    case noBuffer(String)
    case noFunction(String)

    public var description: String {
        switch self {
        case .noBuffer(let what): "Metal refused \(what)"
        case .noFunction(let name): "the stage's shader has no \(name)"
        }
    }
}

/// One vertex as the stage's shader reads it.
public struct RAVEStageVertex: Sendable {
    public var position: SIMD3<Float>
    public var normal: SIMD3<Float>
    public var uv: SIMD2<Float>
    public var joints: SIMD4<UInt16>
    public var weights: SIMD4<Float>

    public init(position: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float>,
                joints: SIMD4<UInt16> = .zero, weights: SIMD4<Float> = SIMD4(1, 0, 0, 0)) {
        self.position = position; self.normal = normal; self.uv = uv; self.joints = joints; self.weights = weights
    }
}

/// A blend shape of one draw: per-vertex position offsets, and its index in the
/// model's shape-weight array.
public struct RAVEStageBlendShape: @unchecked Sendable {
    public let globalIndex: Int
    public let name: String
    public let positionDeltas: [SIMD3<Float>]

    public init(globalIndex: Int, name: String, positionDeltas: [SIMD3<Float>]) {
        self.globalIndex = globalIndex; self.name = name; self.positionDeltas = positionDeltas
    }
}

/// One mesh part with its material. Immutable after loading.
public struct RAVEStageDraw: @unchecked Sendable {
    public let vertices: MTLBuffer
    /// The vertices on the CPU, kept only for parts with blend shapes.
    public let baseVertices: [RAVEStageVertex]
    public let blendShapes: [RAVEStageBlendShape]
    public let indices: MTLBuffer
    public let indexCount: Int
    public let texture: MTLTexture?
    public let normalTexture: MTLTexture?
    public let roughnessTexture: MTLTexture?
    public let metallicTexture: MTLTexture?
    public let emissiveTexture: MTLTexture?
    public let tint: SIMD4<Float>
    public let roughness: Float
    public let metallic: Float
    public let emissiveColor: SIMD3<Float>
    public let emissiveIntensity: Float
    public let alphaCutoff: Float
    /// Diagnostics only: the texture swizzle the roughness and metallic maps were read with ("rgba", "none").
    public let roughSwizzle: String
    public let metalSwizzle: String
    /// Emission that follows the frame's `RAVEStageGlow`.
    public let emitsGlow: Bool
    public let isUnlit: Bool
    public let isTransparent: Bool
    /// An unskinned part whose vertices carry a colour: `weights` is rgba and `joints.x` the mode (0
    /// multiplies the texture, 1 keeps only its alpha, 2 is flat colour). Set after `init`.
    public var vertexColors = false
    public let cullMode: MTLCullMode
    /// True for a part skinned by the skeleton; false draws it with `rigid`.
    public let skinned: Bool
    /// The part's mesh space into the model's space, for rigid parts and as
    /// the skinned parts' bind space.
    public let rigid: simd_float4x4

    public init(vertices: MTLBuffer, baseVertices: [RAVEStageVertex], blendShapes: [RAVEStageBlendShape],
                indices: MTLBuffer, indexCount: Int, texture: MTLTexture?, normalTexture: MTLTexture?,
                roughnessTexture: MTLTexture?, metallicTexture: MTLTexture?, emissiveTexture: MTLTexture?,
                tint: SIMD4<Float>, roughness: Float, metallic: Float, emissiveColor: SIMD3<Float>,
                emissiveIntensity: Float, alphaCutoff: Float, roughSwizzle: String = "none",
                metalSwizzle: String = "none", emitsGlow: Bool, isUnlit: Bool, isTransparent: Bool,
                cullMode: MTLCullMode, skinned: Bool, rigid: simd_float4x4) {
        self.vertices = vertices; self.baseVertices = baseVertices; self.blendShapes = blendShapes
        self.indices = indices; self.indexCount = indexCount; self.texture = texture
        self.normalTexture = normalTexture; self.roughnessTexture = roughnessTexture
        self.metallicTexture = metallicTexture; self.emissiveTexture = emissiveTexture; self.tint = tint
        self.roughness = roughness; self.metallic = metallic; self.emissiveColor = emissiveColor
        self.emissiveIntensity = emissiveIntensity; self.alphaCutoff = alphaCutoff
        self.roughSwizzle = roughSwizzle; self.metalSwizzle = metalSwizzle; self.emitsGlow = emitsGlow
        self.isUnlit = isUnlit; self.isTransparent = isTransparent; self.cullMode = cullMode
        self.skinned = skinned; self.rigid = rigid
    }
}

/// One model to draw this frame.
public struct RAVEStageModel: @unchecked Sendable {
    public var draws: [RAVEStageDraw]
    /// Per draw, the buffer to read vertices from (`RAVEStageSkin.vertexBuffers`); nil uses each draw's own.
    public var vertexBuffers: [MTLBuffer]?
    /// The joint palette (`RAVEStageSkin.palette(slot:)`); nil for a model with no skinned parts.
    public var palette: MTLBuffer?
    /// The model's space into the world.
    public var transform: simd_float4x4
    /// A tracking area for the model's pixels (system hover, look-and-pinch); 0 for none.
    public var trackingArea: UInt64

    public init(draws: [RAVEStageDraw], vertexBuffers: [MTLBuffer]? = nil, palette: MTLBuffer?,
                transform: simd_float4x4, trackingArea: UInt64 = 0) {
        self.draws = draws; self.vertexBuffers = vertexBuffers; self.palette = palette
        self.transform = transform; self.trackingArea = trackingArea
    }
}

/// Per-draw uniforms; the layout matches `DrawUniforms` in the shader.
public struct RAVEStageDrawUniforms {
    public var model: simd_float4x4
    public var tint: SIMD4<Float>
    public var emissiveColor: SIMD3<Float> = .zero
    public var alphaCutoff: Float = 0
    public var roughness: Float = 0.5
    public var metallic: Float = 0
    public var emissiveIntensity: Float = 1
    public var hasTexture: UInt32 = 0
    public var skinned: UInt32 = 0
    public var flags: UInt32 = 0
    public var trackingValue: UInt16 = 0
    public var pad: UInt16 = 0
}

/// The room mesh's vertex uniforms; the layout matches `RoomUniforms` in the shader.
public struct RAVEStageRoomUniforms {
    public var model: simd_float4x4
    public var stride: UInt32

    public init(model: simd_float4x4, stride: UInt32) { self.model = model; self.stride = stride }
}

/// The mesh pipelines for one pass layout: opaque and blended draws, the depth
/// states (reverse-Z), samplers and a white stand-in texture. Usable for any
/// pass: the Compositor Services layer (with a tracking-area attachment) or an
/// offscreen eye.
public final class RAVEStageMeshPipelines: @unchecked Sendable {
    public let device: MTLDevice
    public let library: MTLLibrary
    public let opaque: MTLRenderPipelineState
    public let transparent: MTLRenderPipelineState
    public let depthWrite: MTLDepthStencilState
    public let depthRead: MTLDepthStencilState
    public let sampler: MTLSamplerState
    public let environmentSampler: MTLSamplerState
    public let white: MTLTexture
    /// `.invalid` when the pass has no tracking-area attachment.
    public let trackingFormat: MTLPixelFormat

    public init(device: MTLDevice, colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat,
                stencilFormat: MTLPixelFormat = .invalid,
                trackingFormat: MTLPixelFormat = .invalid, label: String = "RAVEStage") throws {
        self.device = device
        self.trackingFormat = trackingFormat
        library = try device.makeLibrary(source: RAVEStageShaders.source, options: nil)
        let tracked = trackingFormat != .invalid

        let character = MTLRenderPipelineDescriptor()
        character.label = "\(label) mesh"
        character.vertexFunction = library.makeFunction(name: "character_vertex")
        character.fragmentFunction = library.makeFunction(name: tracked ? "character_fragment_tracked" : "character_fragment")
        character.colorAttachments[0].pixelFormat = colorFormat
        if tracked { character.colorAttachments[1].pixelFormat = trackingFormat }
        character.depthAttachmentPixelFormat = depthFormat
        if stencilFormat != .invalid { character.stencilAttachmentPixelFormat = stencilFormat }
        opaque = try device.makeRenderPipelineState(descriptor: character)

        let blended = character.copy() as! MTLRenderPipelineDescriptor
        blended.label = "\(label) mesh transparent"
        blended.colorAttachments[0].isBlendingEnabled = true
        blended.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        blended.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        blended.colorAttachments[0].sourceAlphaBlendFactor = .one
        blended.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        transparent = try device.makeRenderPipelineState(descriptor: blended)

        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .greater   // reverse-Z
        depth.isDepthWriteEnabled = true
        guard let depthWrite = device.makeDepthStencilState(descriptor: depth) else { throw RAVEStageError.noBuffer("a depth state") }
        self.depthWrite = depthWrite
        depth.isDepthWriteEnabled = false
        guard let depthRead = device.makeDepthStencilState(descriptor: depth) else { throw RAVEStageError.noBuffer("a depth state") }
        self.depthRead = depthRead

        let s = MTLSamplerDescriptor()
        s.minFilter = .linear; s.magFilter = .linear; s.mipFilter = .linear
        s.sAddressMode = .repeat; s.tAddressMode = .repeat
        s.maxAnisotropy = 8
        guard let sampler = device.makeSamplerState(descriptor: s) else { throw RAVEStageError.noBuffer("a sampler") }
        self.sampler = sampler

        let es = MTLSamplerDescriptor()
        es.minFilter = .linear; es.magFilter = .linear; es.mipFilter = .linear
        es.sAddressMode = .clampToEdge; es.tAddressMode = .clampToEdge; es.rAddressMode = .clampToEdge
        guard let envSampler = device.makeSamplerState(descriptor: es) else { throw RAVEStageError.noBuffer("a sampler") }
        environmentSampler = envSampler

        let w = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        guard let white = device.makeTexture(descriptor: w) else { throw RAVEStageError.noBuffer("a texture") }
        var px: [UInt8] = [255, 255, 255, 255]
        white.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        self.white = white
    }

    /// A pipeline from the same library (the room's depth and wireframe passes).
    public func makePipeline(_ configure: (MTLRenderPipelineDescriptor) -> Void) throws -> MTLRenderPipelineState {
        let d = MTLRenderPipelineDescriptor()
        configure(d)
        return try device.makeRenderPipelineState(descriptor: d)
    }

    /// Binds what every mesh draw of a view shares: the view-projection, the
    /// frame's light, the samplers and the two environment cubemaps (current and
    /// the one being faded out).
    public func bindFrame(_ encoder: MTLRenderCommandEncoder, viewProjection: simd_float4x4,
                          frame: RAVEStageFrameUniforms, environment: (current: MTLTexture, previous: MTLTexture)) {
        var viewProjection = viewProjection
        var frame = frame
        encoder.setVertexBytes(&viewProjection, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        encoder.setFragmentBytes(&frame, length: MemoryLayout<RAVEStageFrameUniforms>.stride, index: 4)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.setFragmentSamplerState(environmentSampler, index: 1)
        encoder.setFragmentTexture(environment.current, index: 5)
        encoder.setFragmentTexture(environment.previous, index: 6)
    }

    /// Which parts of a model a call draws.
    public enum Parts: Sendable { case all, opaque, transparent }

    /// Draws a model's parts: opaque first, then transparent ones over them
    /// without writing depth (`parts` draws one group alone, for passes that
    /// put something between the two). `palette` is bound at buffer 3 when given.
    public func encodeModel(_ draws: [RAVEStageDraw], vertexBuffers: [MTLBuffer]? = nil, palette: MTLBuffer?,
                            model: simd_float4x4, trackingValue: UInt16 = 0, parts: Parts = .all,
                            into encoder: MTLRenderCommandEncoder) {
        if let palette { encoder.setVertexBuffer(palette, offset: 0, index: 3) }
        if parts != .transparent {
            encoder.setRenderPipelineState(opaque)
            encoder.setDepthStencilState(depthWrite)
            for (i, draw) in draws.enumerated() where !draw.isTransparent {
                encode(draw, vertexBuffer: vertexBuffers?[i] ?? draw.vertices, model: model * draw.rigid,
                       trackingValue: trackingValue, into: encoder)
            }
        }
        guard parts != .opaque, draws.contains(where: \.isTransparent) else { return }
        encoder.setRenderPipelineState(transparent)
        encoder.setDepthStencilState(depthRead)
        for (i, draw) in draws.enumerated() where draw.isTransparent {
            encode(draw, vertexBuffer: vertexBuffers?[i] ?? draw.vertices, model: model * draw.rigid,
                   trackingValue: trackingValue, into: encoder)
        }
    }

    /// One part, with whatever pipeline and depth state are set.
    public func encode(_ draw: RAVEStageDraw, vertexBuffer: MTLBuffer, model: simd_float4x4,
                       trackingValue: UInt16, into encoder: MTLRenderCommandEncoder) {
        var flags: UInt32 = 0
        if draw.normalTexture != nil { flags |= 1 << 0 }
        if draw.roughnessTexture != nil { flags |= 1 << 1 }
        if draw.metallicTexture != nil { flags |= 1 << 2 }
        if draw.emissiveTexture != nil { flags |= 1 << 3 }
        if draw.emitsGlow { flags |= 1 << 4 }
        if draw.isUnlit { flags |= 1 << 5 }
        if draw.vertexColors { flags |= 1 << 6 }
        var uniforms = RAVEStageDrawUniforms(model: model, tint: draw.tint, emissiveColor: draw.emissiveColor,
                                             alphaCutoff: draw.alphaCutoff, roughness: draw.roughness,
                                             metallic: draw.metallic, emissiveIntensity: draw.emissiveIntensity,
                                             hasTexture: draw.texture != nil ? 1 : 0, skinned: draw.skinned ? 1 : 0,
                                             flags: flags, trackingValue: trackingValue)
        encoder.setCullMode(draw.cullMode)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<RAVEStageDrawUniforms>.stride, index: 2)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<RAVEStageDrawUniforms>.stride, index: 2)
        encoder.setFragmentTexture(draw.texture ?? white, index: 0)
        encoder.setFragmentTexture(draw.normalTexture ?? white, index: 1)
        encoder.setFragmentTexture(draw.roughnessTexture ?? white, index: 2)
        encoder.setFragmentTexture(draw.metallicTexture ?? white, index: 3)
        encoder.setFragmentTexture(draw.emissiveTexture ?? white, index: 4)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: draw.indexCount, indexType: .uint32,
                                      indexBuffer: draw.indices, indexBufferOffset: 0)
    }
}

/// A skinned model's per-frame GPU buffers, one set per frame in flight: the
/// joint palette, and the blend-shaped vertices of the parts that have shapes
/// (accumulated on the CPU). The caller passes the stage's frame slot so a
/// buffer the GPU still reads is never rewritten.
public final class RAVEStageSkin: @unchecked Sendable {
    public static let slots = 3

    private let draws: [RAVEStageDraw]
    private let palettes: [MTLBuffer]
    private let morphs: [[MTLBuffer]?]
    public let jointCount: Int

    public init(device: MTLDevice, draws: [RAVEStageDraw], jointCount: Int) throws {
        self.draws = draws
        self.jointCount = jointCount
        let paletteBytes = max(1, jointCount) * MemoryLayout<simd_float4x4>.stride
        palettes = try (0..<Self.slots).map { _ in
            guard let b = device.makeBuffer(length: paletteBytes, options: .storageModeShared) else {
                throw RAVEStageError.noBuffer("a palette buffer")
            }
            return b
        }
        morphs = try draws.map { draw -> [MTLBuffer]? in
            guard !draw.blendShapes.isEmpty, !draw.baseVertices.isEmpty else { return nil }
            let bytes = draw.baseVertices.count * MemoryLayout<RAVEStageVertex>.stride
            return try (0..<Self.slots).map { _ in
                guard let b = device.makeBuffer(bytes: draw.baseVertices, length: bytes, options: .storageModeShared) else {
                    throw RAVEStageError.noBuffer("a blend-shape buffer")
                }
                return b
            }
        }
    }

    public func palette(slot: Int) -> MTLBuffer { palettes[slot % Self.slots] }

    /// Writes the slot's palette: each joint's model-space transform times its inverse bind.
    public func writePalette(slot: Int, _ body: (UnsafeMutableBufferPointer<simd_float4x4>) -> Void) {
        let buffer = palettes[slot % Self.slots]
        let pointer = buffer.contents().bindMemory(to: simd_float4x4.self, capacity: max(1, jointCount))
        body(UnsafeMutableBufferPointer(start: pointer, count: jointCount))
    }

    /// The vertex buffer for each draw this frame: the base one, or the slot's
    /// copy with the shapes whose weight is above zero added in.
    public func vertexBuffers(slot: Int, shapeWeights: [Float]) -> [MTLBuffer] {
        draws.enumerated().map { index, draw in
            guard let ring = morphs[index] else { return draw.vertices }
            let active = draw.blendShapes.compactMap { shape -> (weight: Float, deltas: [SIMD3<Float>])? in
                guard shape.globalIndex < shapeWeights.count else { return nil }
                let w = shapeWeights[shape.globalIndex]
                return w > 1e-4 ? (w, shape.positionDeltas) : nil
            }
            guard !active.isEmpty else { return draw.vertices }
            let buffer = ring[slot % Self.slots]
            let dst = buffer.contents().bindMemory(to: RAVEStageVertex.self, capacity: draw.baseVertices.count)
            draw.baseVertices.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                dst.update(from: base, count: draw.baseVertices.count)
            }
            for shape in active {
                shape.deltas.withUnsafeBufferPointer { deltas in
                    guard let d = deltas.baseAddress else { return }
                    for i in 0 ..< min(draw.baseVertices.count, deltas.count) {
                        dst[i].position += d[i] * shape.weight
                    }
                }
            }
            return buffer
        }
    }
}
