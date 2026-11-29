//
//  RAVEStageOverlay.swift
//  RAVEStage
//
//  Allows another Compositor Services renderer in the same process (e.g.
//  Longwave Shell A PCVR) to composite registered `RAVEStageModel` overlays
//  (e.g. Glitch's 6-plane rig from spatial-ai-character) into its stereo Metal
//  command buffer without either app module importing the other.
//

import Foundation
import Metal
import os
import simd

/// One stereo eye target handed by a host Compositor Services renderer.
public struct RAVEStageOverlayTarget: @unchecked Sendable {
    public let colorTexture: MTLTexture
    public let colorSlice: Int
    public let depthTexture: MTLTexture?
    public let depthSlice: Int
    public let viewport: MTLViewport
    public let rasterizationRateMap: MTLRasterizationRateMap?
    public let viewProjection: simd_float4x4

    public init(colorTexture: MTLTexture, colorSlice: Int = 0,
                depthTexture: MTLTexture? = nil, depthSlice: Int = 0,
                viewport: MTLViewport, rasterizationRateMap: MTLRasterizationRateMap? = nil,
                viewProjection: simd_float4x4) {
        self.colorTexture = colorTexture
        self.colorSlice = colorSlice
        self.depthTexture = depthTexture
        self.depthSlice = depthSlice
        self.viewport = viewport
        self.rasterizationRateMap = rasterizationRateMap
        self.viewProjection = viewProjection
    }
}

/// A module that contributes `RAVEStageModel` draws into another host's
/// Compositor Services frame (runs on the host's render thread).
public protocol RAVEStageOverlayContributor: AnyObject, Sendable {
    var overlayID: String { get }
    func stageOverlayModels(device: MTLDevice, head: simd_float4x4, deltaTime: Double) -> [RAVEStageModel]
}

/// Process-wide registry connecting Compositor Services hosts and overlay contributors.
public final class RAVEStageOverlayHub: @unchecked Sendable {
    public static let shared = RAVEStageOverlayHub()

    private struct WeakBox {
        weak var value: (any RAVEStageOverlayContributor)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: [String: WeakBox]())

    public init() {}

    public func register(_ contributor: any RAVEStageOverlayContributor) {
        lock.withLock { state in
            state[contributor.overlayID] = WeakBox(value: contributor)
        }
    }

    public func unregister(id: String) {
        lock.withLock { state in
            _ = state.removeValue(forKey: id)
        }
    }

    public var hasContributors: Bool {
        lock.withLock { state in
            state.values.contains { $0.value != nil }
        }
    }

    public func activeContributors() -> [any RAVEStageOverlayContributor] {
        lock.withLock { state in
            var result: [any RAVEStageOverlayContributor] = []
            var stale: [String] = []
            for (key, box) in state {
                if let value = box.value {
                    result.append(value)
                } else {
                    stale.append(key)
                }
            }
            for key in stale { state.removeValue(forKey: key) }
            return result
        }
    }
}

/// Renders `RAVEStageModel` overlays into an existing Compositor Services color
/// (and optional reverse-Z depth) pass with `.load` semantics.
public final class RAVEStageOverlayRenderer: @unchecked Sendable {
    public let device: MTLDevice
    public let colorFormat: MTLPixelFormat
    public let depthFormat: MTLPixelFormat
    public let stencilFormat: MTLPixelFormat

    private let pipelines: RAVEStageMeshPipelines
    private let depthAlways: MTLDepthStencilState
    private let neutralCube: MTLTexture

    public init(device: MTLDevice, colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat,
                stencilFormat: MTLPixelFormat = .invalid) throws {
        self.device = device
        self.colorFormat = colorFormat
        self.depthFormat = depthFormat
        self.stencilFormat = stencilFormat
        pipelines = try RAVEStageMeshPipelines(
            device: device,
            colorFormat: colorFormat,
            depthFormat: depthFormat,
            stencilFormat: stencilFormat,
            trackingFormat: .invalid,
            label: "RAVEStageOverlay")

        let alwaysDesc = MTLDepthStencilDescriptor()
        alwaysDesc.depthCompareFunction = .always
        alwaysDesc.isDepthWriteEnabled = false
        guard let depthAlways = device.makeDepthStencilState(descriptor: alwaysDesc) else {
            throw RAVEStageError.noBuffer("overlay depth state")
        }
        self.depthAlways = depthAlways

        let cubeDesc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rgba8Unorm, size: 1, mipmapped: false)
        cubeDesc.usage = .shaderRead
        guard let cube = device.makeTexture(descriptor: cubeDesc) else {
            throw RAVEStageError.noBuffer("overlay neutral cubemap")
        }
        var px: [UInt8] = [180, 180, 180, 255]
        for slice in 0..<6 {
            cube.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: slice,
                         withBytes: &px, bytesPerRow: 4, bytesPerImage: 4)
        }
        neutralCube = cube
    }

    /// Collects models from all registered contributors and encodes them into `targets`.
    /// When `depthTest` is false (e.g. when the stream carries no game depth buffer),
    /// overlays draw over the frame without depth rejection.
    public func encode(hub: RAVEStageOverlayHub = .shared,
                       head: simd_float4x4,
                       deltaTime: Double,
                       targets: [RAVEStageOverlayTarget],
                       depthTest: Bool = false,
                       commandBuffer: MTLCommandBuffer) {
        guard !targets.isEmpty else { return }
        let contributors = hub.activeContributors()
        guard !contributors.isEmpty else { return }

        var models: [RAVEStageModel] = []
        for contributor in contributors {
            models.append(contentsOf: contributor.stageOverlayModels(
                device: device, head: head, deltaTime: deltaTime))
        }
        guard !models.isEmpty else { return }

        let camPos = SIMD3<Float>(head.columns.3.x, head.columns.3.y, head.columns.3.z)
        let frameUniforms = RAVEStageFrameUniforms(
            cameraPos: camPos,
            keyDir: simd_normalize(SIMD3<Float>(0.25, 0.85, 0.45)),
            keyColor: SIMD3<Float>(repeating: 1.0),
            skyAmbient: SIMD3<Float>(repeating: 0.45),
            groundAmbient: SIMD3<Float>(repeating: 0.25),
            envIntensity: 0.35,
            floorY: -10)

        for target in targets {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target.colorTexture
            pass.colorAttachments[0].slice = target.colorSlice
            pass.colorAttachments[0].loadAction = .load
            pass.colorAttachments[0].storeAction = .store
            if let depthTex = target.depthTexture, depthFormat != .invalid {
                pass.depthAttachment.texture = depthTex
                pass.depthAttachment.slice = target.depthSlice
                pass.depthAttachment.loadAction = .load
                pass.depthAttachment.storeAction = .store
                if stencilFormat != .invalid && depthFormat == .depth32Float_stencil8 {
                    pass.stencilAttachment.texture = depthTex
                    pass.stencilAttachment.slice = target.depthSlice
                    pass.stencilAttachment.loadAction = .load
                    pass.stencilAttachment.storeAction = .store
                }
            }
            if let rateMap = target.rasterizationRateMap {
                pass.rasterizationRateMap = rateMap
            }
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { continue }
            encoder.label = "RAVEStage overlay"
            encoder.setViewport(target.viewport)
            pipelines.bindFrame(
                encoder,
                viewProjection: target.viewProjection,
                frame: frameUniforms,
                environment: (current: neutralCube, previous: neutralCube))

            for model in models {
                if depthTest && target.depthTexture != nil {
                    pipelines.encodeModel(model.draws, vertexBuffers: model.vertexBuffers,
                                          palette: model.palette, model: model.transform,
                                          trackingValue: 0, parts: .all, into: encoder)
                } else {
                    // Overlay pass without scene depth rejection: draw opaque then transparent in order.
                    if let palette = model.palette {
                        encoder.setVertexBuffer(palette, offset: 0, index: 3)
                    }
                    encoder.setDepthStencilState(depthAlways)
                    let opaqueDraws = model.draws.enumerated().filter { !$0.element.isTransparent }
                    if !opaqueDraws.isEmpty {
                        encoder.setRenderPipelineState(pipelines.opaque)
                        for (i, draw) in opaqueDraws {
                            pipelines.encode(draw, vertexBuffer: model.vertexBuffers?[i] ?? draw.vertices,
                                             model: model.transform * draw.rigid, trackingValue: 0, into: encoder)
                        }
                    }
                    let transparentDraws = model.draws.enumerated().filter { $0.element.isTransparent }
                    if !transparentDraws.isEmpty {
                        encoder.setRenderPipelineState(pipelines.transparent)
                        for (i, draw) in transparentDraws {
                            pipelines.encode(draw, vertexBuffer: model.vertexBuffers?[i] ?? draw.vertices,
                                             model: model.transform * draw.rigid, trackingValue: 0, into: encoder)
                        }
                    }
                }
            }
            encoder.endEncoding()
        }
    }
}
