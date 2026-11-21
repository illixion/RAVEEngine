import Foundation
import Metal
import Testing
import simd
@testable import RAVEStage

@Suite struct RAVEStageLightingTests {
    /// A constant-radiance sky: every texel the same colour.
    private func constantFaces(_ rgb: SIMD3<Float>, size: Int) -> [[SIMD3<Float>]] {
        Array(repeating: Array(repeating: rgb, count: size * size), count: 6)
    }

    @Test func constantCubemapProjectsToFlatIrradiance() {
        let radiance = SIMD3<Float>(0.5, 0.5, 0.5)
        let sample = RAVEStageProbeProcessor.processCubeFaces(
            constantFaces(radiance, size: 8), size: 8, originFromAnchor: matrix_identity_float4x4,
            cameraScaleReference: 1, isDisplayP3: false, whiteBalanceStrength: 0)
        // A uniform sky gives E(N)/pi = L in every direction and no directional bands.
        for n in [SIMD3<Float>(0, 1, 0), SIMD3(0, -1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, -1)] {
            let e = sample.sh.evaluate(normal: n)
            #expect(simd_distance(e, radiance) < 0.02, "E(\(n)) = \(e)")
        }
        #expect(simd_length(sample.sh.c1) < 1e-3)
        #expect(simd_length(sample.sh.c3) < 1e-3)
        #expect(simd_length(sample.dominantColor) < 1e-6)   // nothing brighter than the mean
        #expect(simd_distance(sample.meanRadiance, radiance) < 1e-4)
    }

    @Test func neutralLightKeepsWhiteBalance() {
        let gain = RAVEStageProbeProcessor.chromaticAdaptationGain(meanRGB: SIMD3(0.4, 0.4, 0.4))
        #expect(simd_distance(gain, .one) < 1e-4)
        // A warm cast is pulled toward neutral without changing luminance.
        let warm = SIMD3<Float>(0.8, 0.5, 0.2)
        let g = RAVEStageProbeProcessor.chromaticAdaptationGain(meanRGB: warm)
        let luma = { (c: SIMD3<Float>) in 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }
        #expect(abs(luma(warm * g) - luma(warm)) < 1e-4)
        #expect(g.z > 1 && g.x < 1)
    }

    @Test func dimLightKeepsItsColour() {
        // A dark bathroom's probe: a weak warm lamp. Neutralising it turned the character blue.
        let dim = SIMD3<Float>(0.004, 0.002, 0.001)
        #expect(simd_distance(RAVEStageProbeProcessor.chromaticAdaptationGain(meanRGB: dim), .one) < 1e-4)
        // However strong the cast, no channel more than doubles.
        let orange = SIMD3<Float>(0.9, 0.3, 0.01)
        #expect(RAVEStageProbeProcessor.chromaticAdaptationGain(meanRGB: orange, strength: 1).max() <= 2.0 * 1.6)
    }

    private func probe(at x: Float, _ rgb: SIMD3<Float>, t: Double) -> RAVEStageLightSample {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4(x, 1.5, 0, 1)
        return RAVEStageProbeProcessor.processCubeFaces(constantFaces(rgb, size: 4), size: 4,
                                                         originFromAnchor: m, cameraScaleReference: 1,
                                                         isDisplayP3: false, whiteBalanceStrength: 0, timestamp: t)
    }

    @Test func walkingIntoADarkRoomKeepsTheLitOne() {
        // Corridor probes at x 0 and 1, then the wearer walks into a dark room at x 2 and 2.8.
        let state = RAVEStageEnvironmentLighting()
        state.ingest(probe(at: 0, SIMD3(1, 1, 1), t: 0))
        state.ingest(probe(at: 1, SIMD3(1, 1, 1), t: 2))
        state.ingest(probe(at: 2.0, SIMD3(0.05, 0.05, 0.05), t: 30))
        state.ingest(probe(at: 2.8, SIMD3(0.05, 0.05, 0.05), t: 31))
        #expect(state.cachedProbeCount == 4)
    }

    @Test func aLightSwitchForgetsOlderProbesNearby() {
        let state = RAVEStageEnvironmentLighting()
        state.ingest(probe(at: 0, SIMD3(1, 1, 1), t: 0))
        state.ingest(probe(at: 10, SIMD3(1, 1, 1), t: 1))
        state.ingest(probe(at: 1, SIMD3(1, 1, 1), t: 20))
        state.ingest(probe(at: 1.1, SIMD3(0.05, 0.05, 0.05), t: 22))  // standing still, lights off
        // The probe at 0 (older, near) goes; the far one at 10 stays; 1.1 merged into 1's cell.
        #expect(state.cachedProbeCount == 2)
    }

    @Test func aProbeBehindAWallBarelyCounts() {
        // Character in the lit corridor at x 0; the wearer, in a dark room behind a wall at x 1.5,
        // sent the newest probe. The corridor probe is older and farther but in sight.
        let state = RAVEStageEnvironmentLighting()
        state.ingest(probe(at: -1.2, SIMD3(1, 1, 1), t: 0))
        state.ingest(probe(at: 2.0, SIMD3(0.02, 0.02, 0.02), t: 60))
        let wallX: Float = 1.5
        state.step(dt: 0.016, characterPos: SIMD3(0.8, 1, 0), now: 60) { probe, point in
            (probe.x - wallX) * (point.x - wallX) > 0
        }
        #expect(state.visibleProbeCount == 1)
        #expect(state.smoothedSH.c0.x > 0.5)
    }

    @Test func hemisphereMatchesSkyAndGround() {
        let sh = RAVEStageSH.hemisphere(sky: SIMD3(1, 1, 1), ground: SIMD3(0, 0, 0))
        #expect(simd_distance(sh.evaluate(normal: SIMD3(0, 1, 0)), SIMD3(1, 1, 1)) < 1e-6)
        #expect(simd_distance(sh.evaluate(normal: SIMD3(0, -1, 0)), .zero) < 1e-6)
    }

    @Test func presetsAreKeyedByTheirOwnName() {
        for (name, rig) in RAVEStageLightRig.presets { #expect(rig.preset == name) }
        #expect(RAVEStageLightRig.presets["auto"]?.useLiveEnvironment == true)
        #expect(RAVEStageLightRig.presets["studio"]?.useLiveEnvironment == false)
        #expect(RAVEStageLightRig.presets["nope"] == nil)
    }

    @Test func glowMapsToShaderModes() {
        let rig = RAVEStageLightRig()
        #expect(rig.frameUniforms(cameraPos: .zero, glow: .original).glowMode == 0)
        #expect(rig.frameUniforms(cameraPos: .zero, glow: .off).glowMode == 1)
        let tinted = rig.frameUniforms(cameraPos: .zero, glow: .tint(SIMD3(1, 0, 0)))
        #expect(tinted.glowMode == 2 && tinted.glowTint == SIMD3(1, 0, 0))
    }

    @Test func probeCacheFollowsTheNearestProbe() {
        let state = RAVEStageEnvironmentLighting()
        func probe(at x: Float, _ rgb: SIMD3<Float>, t: Double) -> RAVEStageLightSample {
            var m = matrix_identity_float4x4
            m.columns.3 = SIMD4(x, 1.5, 0, 1)
            return RAVEStageProbeProcessor.processCubeFaces(constantFaces(rgb, size: 4), size: 4,
                                                             originFromAnchor: m, cameraScaleReference: 1,
                                                             isDisplayP3: false, whiteBalanceStrength: 0,
                                                             timestamp: t)
        }
        state.ingest(probe(at: 0, SIMD3(1, 1, 1), t: 100))
        state.ingest(probe(at: 6, SIMD3(0.1, 0.1, 0.1), t: 100))
        #expect(state.cachedProbeCount == 2)
        state.step(dt: 0.016, characterPos: SIMD3(0, 1, 0), now: 100)
        #expect(state.nearestProbeDistance < 1)
        #expect(state.smoothedSH.c0.x > 0.5)
    }

    @Test func halfFloatsRoundTrip() {
        for v: Float in [0, 1, -2.5, 0.333, 65504, 1e-5] {
            let back = RAVEStageHalf.value(RAVEStageHalf.bits(v))
            #expect(abs(back - v) <= max(abs(v) * 1e-3, 1e-7), "\(v) → \(back)")
        }
        #expect(RAVEStageHalf.bits(1) == 0x3C00)
    }
}

@Suite struct RAVEStageRaycastTests {
    /// A 4 × 4 m floor at y = 0 (two triangles) and a 1 m table top at y = 0.75.
    private func room() -> [RAVEStageRoomChunk] {
        let floor = RAVEStageRoomChunk(
            id: UUID(), worldVertices: [SIMD3(-2, 0, -2), SIMD3(2, 0, -2), SIMD3(2, 0, 2), SIMD3(-2, 0, 2)],
            indices: [0, 1, 2, 0, 2, 3]) { _ in true }
        let table = RAVEStageRoomChunk(
            id: UUID(), worldVertices: [SIMD3(0, 0.75, 0), SIMD3(1, 0.75, 0), SIMD3(1, 0.75, 1), SIMD3(0, 0.75, 1)],
            indices: [0, 1, 2, 0, 2, 3]) { _ in false }
        return [floor, table]
    }

    @Test func aWallBlocksTheSegmentButNotItsEnds() {
        let wall = RAVEStageRoomChunk(
            id: UUID(), worldVertices: [SIMD3(1, 0, -2), SIMD3(1, 0, 2), SIMD3(1, 3, 2), SIMD3(1, 3, -2)],
            indices: [0, 1, 2, 0, 2, 3], walkable: { _ in false }, architecture: { _ in true })
        #expect(RAVEStageRaycast.architectureBlocks(from: SIMD3(0, 1.5, 0), to: SIMD3(2, 1, 0), chunks: [wall]))
        #expect(!RAVEStageRaycast.architectureBlocks(from: SIMD3(0, 1.5, 0), to: SIMD3(0.9, 1, 0), chunks: [wall]))
        // Furniture isn't architecture.
        #expect(!RAVEStageRaycast.architectureBlocks(from: SIMD3(0, 1, 0.5), to: SIMD3(0, 0.5, 0.5), chunks: room()))
    }

    @Test func rayFromTheEyeLandsOnTheFloor() {
        let hit = RAVEStageRaycast.raycastWalkable(origin: SIMD3(0, 1.6, 0), direction: SIMD3(0, -1, -1),
                                                   chunks: room())
        #expect(hit != nil)
        if let hit { #expect(simd_distance(hit, SIMD3(0, 0, -1.6)) < 1e-4) }
    }

    @Test func tableIsNotWalkableButHoldsADraggedBody() {
        // A ray straight down onto the table skips it (not walkable) and finds the floor.
        let down = RAVEStageRaycast.raycastWalkable(origin: SIMD3(0.5, 2, 0.5), direction: SIMD3(0, -1, 0),
                                                    chunks: room())
        #expect(down.map { abs($0.y) < 1e-4 } == true)
        // Snapping a dragged body above the table puts its feet on the table top.
        let snapped = RAVEStageRaycast.snapToSurface(SIMD3(0.5, 0.9, 0.5), chunks: room(), fallbackY: -9)
        #expect(abs(snapped.y - 0.75) < 1e-4)
        // Outside every chunk it falls back.
        let off = RAVEStageRaycast.snapToSurface(SIMD3(9, 0, 9), chunks: room(), fallbackY: -9)
        #expect(off.y == -9)
    }

    @Test func triangleHitIsTwoSided() {
        let t = RAVEStageRaycast.intersectTriangle(origin: SIMD3(0.2, -1, 0.2), dir: SIMD3(0, 1, 0),
                                                   v0: .zero, v1: SIMD3(1, 0, 0), v2: SIMD3(0, 0, 1))
        #expect(t.map { abs($0 - 1) < 1e-5 } == true)
        let miss = RAVEStageRaycast.intersectTriangle(origin: SIMD3(2, -1, 2), dir: SIMD3(0, 1, 0),
                                                      v0: .zero, v1: SIMD3(1, 0, 0), v2: SIMD3(0, 0, 1))
        #expect(miss == nil)
    }

    @Test func capsuleCatchesARayThroughTheBody() {
        let t = RAVEStageRaycast.rayHitsCharacter(origin: SIMD3(0, 1, 3), direction: SIMD3(0, 0, -1),
                                                  feet: .zero, height: 1.8, radius: 0.3)
        #expect(t.map { abs($0 - 2.7) < 1e-4 } == true)
        let over = RAVEStageRaycast.rayHitsCharacter(origin: SIMD3(0, 2.5, 3), direction: SIMD3(0, 0, -1),
                                                     feet: .zero, height: 1.8, radius: 0.3)
        #expect(over == nil)
    }
}

@Suite struct RAVEStageMeshTests {
    @Test func uniformLayoutsMatchTheShader() {
        // float4x4 (64) + float4 (16) + float3 (16) + 4 floats + 3 uints + 2 ushorts = 128.
        #expect(MemoryLayout<RAVEStageDrawUniforms>.stride == 128)
        #expect(MemoryLayout<RAVEStageVertex>.stride == 64)
    }

    @Test func pipelinesCompileAndSkinShapesVertices() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        _ = try RAVEStageMeshPipelines(device: device, colorFormat: .bgra8Unorm_srgb, depthFormat: .depth32Float)
        _ = try RAVEStageMeshPipelines(device: device, colorFormat: .bgra8Unorm_srgb, depthFormat: .depth32Float,
                                       trackingFormat: .r8Uint)
        let base = [RAVEStageVertex(position: .zero, normal: SIMD3(0, 1, 0), uv: .zero)]
        let vb = try #require(device.makeBuffer(bytes: base, length: MemoryLayout<RAVEStageVertex>.stride))
        let ib = try #require(device.makeBuffer(length: 12))
        let draw = RAVEStageDraw(vertices: vb, baseVertices: base,
                                 blendShapes: [RAVEStageBlendShape(globalIndex: 1, name: "jaw", positionDeltas: [SIMD3(0, 1, 0)])],
                                 indices: ib, indexCount: 3, texture: nil, normalTexture: nil, roughnessTexture: nil,
                                 metallicTexture: nil, emissiveTexture: nil, tint: .one, roughness: 0.5, metallic: 0,
                                 emissiveColor: .zero, emissiveIntensity: 1, alphaCutoff: 0, emitsGlow: false,
                                 isUnlit: false, isTransparent: false, cullMode: .none, skinned: true,
                                 rigid: matrix_identity_float4x4)
        let skin = try RAVEStageSkin(device: device, draws: [draw], jointCount: 2)
        #expect(skin.vertexBuffers(slot: 0, shapeWeights: [1, 0])[0] === vb)     // no weight: the base buffer
        let shaped = skin.vertexBuffers(slot: 1, shapeWeights: [0, 0.5])[0]
        #expect(shaped !== vb)
        let y = shaped.contents().bindMemory(to: RAVEStageVertex.self, capacity: 1)[0].position.y
        #expect(abs(y - 0.5) < 1e-6)
        skin.writePalette(slot: 2) { $0[1] = matrix_identity_float4x4 * 2 }
        #expect(skin.palette(slot: 2).contents().bindMemory(to: simd_float4x4.self, capacity: 2)[1].columns.0.x == 2)
    }
}
