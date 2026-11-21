//
//  RAVEStageEnvironment.swift
//  RAVEStage
//
//  Live surrounding light for a Metal stage, from ARKit's environment probes
//  (`EnvironmentProbeAnchor`: an 8x8-per-face linear HDR Display P3 cubemap,
//  4 mips, rgba16Float, roughly every 5 s at the headset's position). Plain
//  Metal + simd, so it builds and is tested on the Mac; the ARKit half is in
//  `RAVEStageRenderer`. To light a character realistically even when it
//  stands away from the wearer:
//    1. Partial Von Kries chromatic adaptation matches Vision Pro passthrough's
//       white balance so warm indoor lights (~2700K) look naturally warm instead
//       of turning neutral surfaces neon yellow, while keeping directional color
//       contrast and overall room brightness intact.
//    2. L2 Spherical Harmonics (9 RGB coefficients, cosine-convolved) for smooth
//       360-degree diffuse irradiance.
//    3. Energy-conserving dominant directional light extraction for crisp GGX
//       specular highlights aligned with the room's ceiling lights or windows.
//    4. World-space spatial probe cache (up to 24 probes): queries and
//       inverse-distance blends probes around the lit object's world position
//       rather than the wearer's, with parallax-corrected specular cubemap lookup
//       and distance-based directional attenuation for unvisited areas.
//
//  Moved from spatial-ai-character's MetalSpace (2026-11-21).
//

import Foundation
import Metal
import QuartzCore
import simd

/// One processed `EnvironmentProbeAnchor` snapshot, anchored at the world
/// position where ARKit captured it.
public struct RAVEStageLightSample: @unchecked Sendable {
    public let sh: RAVEStageSH
    public let dominantDirection: SIMD3<Float>
    /// Excess linear sRGB irradiance of the brightest room light source (after chromatic adaptation).
    public let dominantColor: SIMD3<Float>
    /// Raw linear sRGB mean radiance before chromatic adaptation (for telemetry & light-switch detection).
    public let meanRadiance: SIMD3<Float>
    public let peakRadiance: Float
    public let cameraScaleReference: Float
    /// Partial Von Kries white-balance gain applied to SH/dominant light and passed
    /// to the fragment shader for matching specular cubemap chromaticity.
    public let whiteBalanceGain: SIMD3<Float>
    /// World position where this probe was captured (`originFromAnchorTransform.columns.3`).
    public let worldPosition: SIMD3<Float>
    /// Capture timestamp (`CACurrentMediaTime()`).
    public let timestamp: Double
    /// Rows of the inverse 3x3 rotation (`anchorFromOrigin`), transforming a world
    /// reflection direction into probe-local cubemap coordinates.
    public let probeInvRot0: SIMD3<Float>
    public let probeInvRot1: SIMD3<Float>
    public let probeInvRot2: SIMD3<Float>
    public let texture: MTLTexture?
    public let textureSize: Int
    public let mipCount: Int
}

public enum RAVEStageProbeProcessor {

    /// Partial chromatic adaptation toward neutral white (0 = raw probe, 1 = full white balance).
    /// Vision Pro passthrough white-balances warm indoor lamps so walls look neutral-warm
    /// rather than orange-yellow; 0.65 preserves room warmth/coolness and directional color
    /// contrast without over-yellowing neutral surfaces.
    public static let defaultWhiteBalanceStrength: Float = 0.65

    /// Linear Display P3 to linear sRGB (clamped non-negative so saturated P3
    /// lights don't produce negative sRGB channels).
    public static func p3ToLinearSRGB(_ p3: SIMD3<Float>) -> SIMD3<Float> {
        let r =  1.2249401 * p3.x - 0.2249401 * p3.y
        let g = -0.0420569 * p3.x + 1.0420569 * p3.y
        let b = -0.0196376 * p3.x - 0.0786361 * p3.y + 1.0982737 * p3.z
        return simd_max(SIMD3(r, g, b), .zero)
    }

    /// Computes a clamped partial Von Kries white-balance gain from the probe's
    /// mean linear sRGB radiance, preserving overall luminance while softening
    /// extreme color casts (e.g. 2500K tungsten bulbs).
    /// Below this mean luminance a probe gets no white balance, fading in up to `adaptationFullLuma`:
    /// in a dim room the 8x8 probe's colour is mostly a weak warm lamp and noise, so neutralising it
    /// turned the character blue (a dark bathroom, 2026-11-21), and passthrough doesn't neutralise
    /// dim scenes that way either.
    public static let adaptationMinLuma: Float = 0.004
    public static let adaptationFullLuma: Float = 0.03

    public static func chromaticAdaptationGain(meanRGB: SIMD3<Float>,
                                        strength: Float = defaultWhiteBalanceStrength) -> SIMD3<Float> {
        let luma = 0.2126 * meanRGB.x + 0.7152 * meanRGB.y + 0.0722 * meanRGB.z
        let t = simd_clamp((luma - adaptationMinLuma) / (adaptationFullLuma - adaptationMinLuma), 0, 1)
        let strength = strength * t * t * (3 - 2 * t)
        guard luma > 1e-4, strength > 0 else { return .one }
        let full = SIMD3<Float>(
            luma / max(meanRGB.x, luma * 0.15),
            luma / max(meanRGB.y, luma * 0.15),
            luma / max(meanRGB.z, luma * 0.15)
        )
        let clamped = simd_clamp(full, SIMD3(repeating: 0.5), SIMD3(repeating: 2.0))
        let blended = simd_mix(SIMD3<Float>(repeating: 1.0), clamped, SIMD3(repeating: simd_clamp(strength, 0, 1)))
        // Re-normalize gain so mean luminance stays identical before and after white balance.
        let adapted = meanRGB * blended
        let adaptedLuma = 0.2126 * adapted.x + 0.7152 * adapted.y + 0.0722 * adapted.z
        let norm = adaptedLuma > 1e-4 ? (luma / adaptedLuma) : 1.0
        return blended * norm
    }

    /// Reads an ARKit `EnvironmentProbeAnchor.environmentTexture` (cube, usually
    /// 8x8 rgba16Float) and projects it into L2 SH + a dominant directional light.
    public static func process(texture: MTLTexture,
                        originFromAnchor: simd_float4x4,
                        cameraScaleReference: Float,
                        device: MTLDevice,
                        commandQueue: MTLCommandQueue,
                        timestamp: Double = CACurrentMediaTime()) -> RAVEStageLightSample? {
        guard texture.textureType == .typeCube || texture.textureType == .typeCubeArray,
              texture.width > 0, texture.width == texture.height else {
            return nil
        }
        var mip = 0
        while mip + 1 < texture.mipmapLevelCount, (texture.width >> mip) > 16 {
            mip += 1
        }
        let size = max(1, texture.width >> mip)
        guard let faces = readCubeFaces(texture, mip: mip, size: size, device: device, commandQueue: commandQueue) else {
            return nil
        }
        let sample = processCubeFaces(faces, size: size, originFromAnchor: originFromAnchor,
                                      cameraScaleReference: cameraScaleReference,
                                      isDisplayP3: true, timestamp: timestamp)
        return RAVEStageLightSample(
            sh: sample.sh,
            dominantDirection: sample.dominantDirection,
            dominantColor: sample.dominantColor,
            meanRadiance: sample.meanRadiance,
            peakRadiance: sample.peakRadiance,
            cameraScaleReference: sample.cameraScaleReference,
            whiteBalanceGain: sample.whiteBalanceGain,
            worldPosition: sample.worldPosition,
            timestamp: sample.timestamp,
            probeInvRot0: sample.probeInvRot0,
            probeInvRot1: sample.probeInvRot1,
            probeInvRot2: sample.probeInvRot2,
            texture: texture,
            textureSize: texture.width,
            mipCount: texture.mipmapLevelCount
        )
    }

    /// Pure-CPU projection of 6 cube faces (`+X, -X, +Y, -Y, +Z, -Z`, row-major,
    /// top-to-bottom) into L2 SH diffuse irradiance and an energy-conserving
    /// dominant directional light.
    public static func processCubeFaces(_ faces: [[SIMD3<Float>]],
                                 size: Int,
                                 originFromAnchor: simd_float4x4,
                                 cameraScaleReference: Float,
                                 isDisplayP3: Bool = true,
                                 whiteBalanceStrength: Float = defaultWhiteBalanceStrength,
                                 timestamp: Double = CACurrentMediaTime()) -> RAVEStageLightSample {
        let col0 = normalizeOr(SIMD3(originFromAnchor.columns.0.x, originFromAnchor.columns.0.y, originFromAnchor.columns.0.z),
                               fallback: SIMD3(1, 0, 0))
        let col1 = normalizeOr(SIMD3(originFromAnchor.columns.1.x, originFromAnchor.columns.1.y, originFromAnchor.columns.1.z),
                               fallback: SIMD3(0, 1, 0))
        let col2 = normalizeOr(SIMD3(originFromAnchor.columns.2.x, originFromAnchor.columns.2.y, originFromAnchor.columns.2.z),
                               fallback: SIMD3(0, 0, 1))
        let rot = simd_float3x3(columns: (col0, col1, col2))
        let worldPos = SIMD3(originFromAnchor.columns.3.x, originFromAnchor.columns.3.y, originFromAnchor.columns.3.z)

        let kY0: Float = 0.28209479     // 1 / (2 * sqrt(pi))
        let kY1: Float = 0.48860251     // sqrt(3 / (4 * pi))
        let kY2xy: Float = 1.09254843   // sqrt(15 / (4 * pi))
        let kY2z2: Float = 0.31539157   // sqrt(5 / (16 * pi))
        let kY2x2: Float = 0.54627422   // sqrt(15 / (16 * pi))

        struct Texel {
            let dir: SIMD3<Float>
            let rgb: SIMD3<Float>
            let luma: Float
            let dOmega: Float
        }

        var texels: [Texel] = []
        texels.reserveCapacity(6 * size * size)
        var totalWeight: Float = 0
        var sumRGB = SIMD3<Float>.zero
        var peakLuma: Float = 0
        var peakRadiance: Float = 0
        var peakDir = SIMD3<Float>(0, 1, 0)

        let invSize = 1.0 / Float(size)
        let texelArea = 4.0 * invSize * invSize

        for face in 0..<min(6, faces.count) {
            let pixels = faces[face]
            guard pixels.count == size * size else { continue }
            for y in 0..<size {
                let v = (Float(y) + 0.5) * invSize * 2.0 - 1.0
                for x in 0..<size {
                    let u = (Float(x) + 0.5) * invSize * 2.0 - 1.0
                    let localDir = cubeFaceDirection(face: face, u: u, v: v)
                    let worldDir = simd_normalize(rot * localDir)
                    let dist2 = 1.0 + u * u + v * v
                    let dOmega = texelArea / (dist2 * sqrt(dist2))

                    let raw = pixels[y * size + x]
                    let clean = SIMD3<Float>(
                        raw.x.isFinite ? max(0, min(raw.x, 32)) : 0,
                        raw.y.isFinite ? max(0, min(raw.y, 32)) : 0,
                        raw.z.isFinite ? max(0, min(raw.z, 32)) : 0
                    )
                    let rgb = isDisplayP3 ? p3ToLinearSRGB(clean) : clean
                    let luma = 0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z

                    texels.append(Texel(dir: worldDir, rgb: rgb, luma: luma, dOmega: dOmega))
                    totalWeight += dOmega
                    sumRGB += rgb * dOmega
                    peakRadiance = max(peakRadiance, max(rgb.x, max(rgb.y, rgb.z)))
                    if luma > peakLuma {
                        peakLuma = luma
                        peakDir = worldDir
                    }
                }
            }
        }

        let normScale = totalWeight > 0 ? (4.0 * Float.pi / totalWeight) : 1.0
        let meanRGB = totalWeight > 0 ? (sumRGB / totalWeight) : .zero
        let meanLuma = 0.2126 * meanRGB.x + 0.7152 * meanRGB.y + 0.0722 * meanRGB.z
        let wbGain = chromaticAdaptationGain(meanRGB: meanRGB, strength: whiteBalanceStrength)

        var l00 = SIMD3<Float>.zero
        var l1m1 = SIMD3<Float>.zero, l10 = SIMD3<Float>.zero, l11 = SIMD3<Float>.zero
        var l2m2 = SIMD3<Float>.zero, l2m1 = SIMD3<Float>.zero, l20 = SIMD3<Float>.zero
        var l21 = SIMD3<Float>.zero, l22 = SIMD3<Float>.zero

        for t in texels {
            let w = t.dOmega * normScale
            let c = (t.rgb * wbGain) * w
            let d = t.dir
            l00  += c * kY0
            l1m1 += c * (kY1 * d.y)
            l10  += c * (kY1 * d.z)
            l11  += c * (kY1 * d.x)
            l2m2 += c * (kY2xy * d.x * d.y)
            l2m1 += c * (kY2xy * d.y * d.z)
            l20  += c * (kY2z2 * (3 * d.z * d.z - 1))
            l21  += c * (kY2xy * d.x * d.z)
            l22  += c * (kY2x2 * (d.x * d.x - d.y * d.y))
        }

        var dominantDir = peakDir
        var dominantColor = SIMD3<Float>.zero
        if peakLuma > max(meanLuma * 1.25, 1e-4) {
            let clusterThreshold = max(meanLuma * 1.15, peakLuma * 0.35)
            var dirAccum = SIMD3<Float>.zero
            var irradAccum = SIMD3<Float>.zero
            for t in texels where simd_dot(t.dir, peakDir) > 0.80 && t.luma > clusterThreshold {
                let excess = simd_max(t.rgb - meanRGB, .zero) * wbGain
                let excessLuma = 0.2126 * excess.x + 0.7152 * excess.y + 0.0722 * excess.z
                let w = t.dOmega * normScale
                dirAccum += t.dir * (excessLuma * w)
                irradAccum += excess * w
            }
            if simd_length_squared(dirAccum) > 1e-8 {
                dominantDir = simd_normalize(dirAccum)
                let extractFraction: Float = 0.60
                let extracted = irradAccum * extractFraction
                dominantColor = extracted
                let d = dominantDir
                l00  -= extracted * kY0
                l1m1 -= extracted * (kY1 * d.y)
                l10  -= extracted * (kY1 * d.z)
                l11  -= extracted * (kY1 * d.x)
                l2m2 -= extracted * (kY2xy * d.x * d.y)
                l2m1 -= extracted * (kY2xy * d.y * d.z)
                l20  -= extracted * (kY2z2 * (3 * d.z * d.z - 1))
                l21  -= extracted * (kY2xy * d.x * d.z)
                l22  -= extracted * (kY2x2 * (d.x * d.x - d.y * d.y))
                l00 = simd_max(l00, .zero)
            }
        }

        let a0: Float = 1.0
        let a1: Float = 2.0 / 3.0
        let a2: Float = 0.25 * 0.85

        let sh = RAVEStageSH(
            c0: l00  * (a0 * kY0),
            c1: l1m1 * (a1 * kY1),
            c2: l10  * (a1 * kY1),
            c3: l11  * (a1 * kY1),
            c4: l2m2 * (a2 * kY2xy),
            c5: l2m1 * (a2 * kY2xy),
            c6: l20  * (a2 * kY2z2),
            c7: l21  * (a2 * kY2xy),
            c8: l22  * (a2 * kY2x2)
        )

        return RAVEStageLightSample(
            sh: sh,
            dominantDirection: dominantDir,
            dominantColor: dominantColor,
            meanRadiance: meanRGB,
            peakRadiance: peakRadiance,
            cameraScaleReference: cameraScaleReference,
            whiteBalanceGain: wbGain,
            worldPosition: worldPos,
            timestamp: timestamp,
            probeInvRot0: col0,
            probeInvRot1: col1,
            probeInvRot2: col2,
            texture: nil,
            textureSize: size,
            mipCount: 1
        )
    }

    /// Generates a small 16x16x6 mipmapped `rgba16Float` cubemap matching a static
    /// `LightRig` so the simulator and manual presets share the exact same specular
    /// IBL pipeline as live ARKit probes.
    public static func makeProceduralCubemap(device: MTLDevice,
                                      commandQueue: MTLCommandQueue,
                                      rig: RAVEStageLightRig) -> MTLTexture? {
        let size = 16
        let desc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rgba16Float, size: size, mipmapped: true)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }

        let keyDir = simd_normalize(rig.keyDirection)
        let fillDir = simd_normalize(rig.fillDirection)
        let rimDir = simd_normalize(rig.rimDirection)
        let invSize = 1.0 / Float(size)

        var halfPixels = [UInt16](repeating: 0, count: size * size * 4)
        for face in 0..<6 {
            for y in 0..<size {
                let v = (Float(y) + 0.5) * invSize * 2.0 - 1.0
                for x in 0..<size {
                    let u = (Float(x) + 0.5) * invSize * 2.0 - 1.0
                    let d = simd_normalize(cubeFaceDirection(face: face, u: u, v: v))
                    var c = simd_mix(rig.groundAmbient, rig.skyAmbient, SIMD3(repeating: d.y * 0.5 + 0.5))
                    let k = pow(max(0, simd_dot(d, keyDir)), 12)
                    let f = pow(max(0, simd_dot(d, fillDir)), 8)
                    let r = pow(max(0, simd_dot(d, rimDir)), 10)
                    c += rig.keyColor * rig.keyIntensity * (k * 0.45)
                    c += rig.fillColor * rig.fillIntensity * (f * 0.35)
                    c += rig.rimColor * rig.rimIntensity * (r * 0.35)
                    let idx = (y * size + x) * 4
                    halfPixels[idx + 0] = RAVEStageHalf.bits(c.x)
                    halfPixels[idx + 1] = RAVEStageHalf.bits(c.y)
                    halfPixels[idx + 2] = RAVEStageHalf.bits(c.z)
                    halfPixels[idx + 3] = RAVEStageHalf.bits(1.0)
                }
            }
            halfPixels.withUnsafeBytes { bytes in
                texture.replace(
                    region: MTLRegionMake2D(0, 0, size, size),
                    mipmapLevel: 0,
                    slice: face,
                    withBytes: bytes.baseAddress!,
                    bytesPerRow: size * 8,
                    bytesPerImage: size * size * 8
                )
            }
        }
        if let commands = commandQueue.makeCommandBuffer(),
           let blit = commands.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
        }
        return texture
    }

    // MARK: - Cube helpers

    private static func cubeFaceDirection(face: Int, u: Float, v: Float) -> SIMD3<Float> {
        switch face {
        case 0: SIMD3( 1, -v, -u) // +X
        case 1: SIMD3(-1, -v,  u) // -X
        case 2: SIMD3( u,  1,  v) // +Y
        case 3: SIMD3( u, -1, -v) // -Y
        case 4: SIMD3( u, -v,  1) // +Z
        default: SIMD3(-u, -v, -1) // -Z
        }
    }

    private static func normalizeOr(_ v: SIMD3<Float>, fallback: SIMD3<Float>) -> SIMD3<Float> {
        let len = simd_length(v)
        return len.isFinite && len > 1e-4 ? v / len : fallback
    }

    private static func bytesPerPixel(_ format: MTLPixelFormat) -> Int? {
        switch format {
        case .rgba16Float: 8
        case .rgba32Float: 16
        case .rg11b10Float, .rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb: 4
        default: nil
        }
    }

    private static func readCubeFaces(_ texture: MTLTexture, mip: Int, size: Int,
                                      device: MTLDevice, commandQueue: MTLCommandQueue) -> [[SIMD3<Float>]]? {
        guard let bpp = bytesPerPixel(texture.pixelFormat) else { return nil }
        let bytesPerRow = size * bpp
        let bytesPerFace = bytesPerRow * size
        let totalBytes = bytesPerFace * 6

        var rawData = [UInt8](repeating: 0, count: totalBytes)
        if texture.storageMode == .shared {
            rawData.withUnsafeMutableBytes { dst in
                guard let base = dst.baseAddress else { return }
                for face in 0..<6 {
                    texture.getBytes(
                        base.advanced(by: face * bytesPerFace),
                        bytesPerRow: bytesPerRow,
                        bytesPerImage: bytesPerFace,
                        from: MTLRegionMake2D(0, 0, size, size),
                        mipmapLevel: mip,
                        slice: face
                    )
                }
            }
        } else {
            guard let staging = device.makeBuffer(length: totalBytes, options: .storageModeShared),
                  let commands = commandQueue.makeCommandBuffer(),
                  let blit = commands.makeBlitCommandEncoder() else {
                return nil
            }
            for face in 0..<6 {
                blit.copy(
                    from: texture, sourceSlice: face, sourceLevel: mip,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: size, height: size, depth: 1),
                    to: staging, destinationOffset: face * bytesPerFace,
                    destinationBytesPerRow: bytesPerRow,
                    destinationBytesPerImage: bytesPerFace
                )
            }
            blit.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            if commands.error != nil { return nil }
            memcpy(&rawData, staging.contents(), totalBytes)
        }

        let count = size * size
        return rawData.withUnsafeBytes { bytes -> [[SIMD3<Float>]] in
            guard let base = bytes.baseAddress else { return [] }
            return (0..<6).map { face in
                decodePixels(base.advanced(by: face * bytesPerFace), count: count, format: texture.pixelFormat)
            }
        }
    }

    private static func decodePixels(_ raw: UnsafeRawPointer, count: Int, format: MTLPixelFormat) -> [SIMD3<Float>] {
        var out = [SIMD3<Float>](repeating: .zero, count: count)
        switch format {
        case .rgba16Float:
            let p = raw.assumingMemoryBound(to: UInt16.self)
            for i in 0..<count {
                out[i] = SIMD3(
                    RAVEStageHalf.value(p[i * 4]),
                    RAVEStageHalf.value(p[i * 4 + 1]),
                    RAVEStageHalf.value(p[i * 4 + 2])
                )
            }
        case .rgba32Float:
            let p = raw.assumingMemoryBound(to: Float.self)
            for i in 0..<count {
                out[i] = SIMD3(p[i * 4], p[i * 4 + 1], p[i * 4 + 2])
            }
        case .rg11b10Float:
            let p = raw.assumingMemoryBound(to: UInt32.self)
            for i in 0..<count {
                let v = p[i]
                out[i] = SIMD3(
                    smallFloat(v & 0x7FF, mantissaBits: 6),
                    smallFloat((v >> 11) & 0x7FF, mantissaBits: 6),
                    smallFloat((v >> 22) & 0x3FF, mantissaBits: 5)
                )
            }
        case .rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb:
            let p = raw.assumingMemoryBound(to: UInt8.self)
            let bgr = format == .bgra8Unorm || format == .bgra8Unorm_srgb
            let srgb = format == .rgba8Unorm_srgb || format == .bgra8Unorm_srgb
            for i in 0..<count {
                var c = SIMD3(Float(p[i * 4]), Float(p[i * 4 + 1]), Float(p[i * 4 + 2])) / 255
                if bgr { c = SIMD3(c.z, c.y, c.x) }
                if srgb { c = SIMD3(srgbToLinear(c.x), srgbToLinear(c.y), srgbToLinear(c.z)) }
                out[i] = c
            }
        default:
            break
        }
        return out
    }

    private static func smallFloat(_ bits: UInt32, mantissaBits: UInt32) -> Float {
        let exponent = Int(bits >> mantissaBits)
        let mantissa = Float(bits & ((1 << mantissaBits) - 1)) / Float(1 << mantissaBits)
        if exponent == 0 { return powf(2, -14) * mantissa }
        if exponent == 31 { return 0 }
        return powf(2, Float(exponent - 15)) * (1 + mantissa)
    }

    private static func srgbToLinear(_ v: Float) -> Float {
        v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4)
    }
}

/// Render-thread spatial probe cache and temporal smoother.
///
/// Caches up to 24 probes captured at different world positions as the wearer
/// moves around, and evaluates lighting at the *character's* world position via
/// inverse-distance weighting so walking away from the character doesn't pull
/// your new location's lighting onto a distant character.
public final class RAVEStageEnvironmentLighting {
    public init() {}

    private static let maxCachedProbes = 24
    private static let cellMergeRadius: Float = 0.65
    private static let switchStillRadius: Float = 0.35
    private static let switchReach: Float = 4.0
    /// A probe whose line to the lit point crosses a wall counts this much.
    static let blockedWeight: Float = 0.02

    static func luma(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

    private var cache: [RAVEStageLightSample] = []
    /// The last probe ARKit sent: a light switch is a change while the wearer stays put.
    private var lastIngested: RAVEStageLightSample?
    /// Whether each cached probe (by timestamp) sees the lit point, refreshed every so often.
    private var visibility: [Double: Bool] = [:]
    private var visibilityPoint: SIMD3<Float>?
    private var visibilityAt: Double = 0
    public private(set) var visibleProbeCount = 0
    public private(set) var activeProbe: RAVEStageLightSample?
    public private(set) var previousTexture: MTLTexture?
    private(set) var previousInvRot0 = SIMD3<Float>(1, 0, 0)
    private(set) var previousInvRot1 = SIMD3<Float>(0, 1, 0)
    private(set) var previousInvRot2 = SIMD3<Float>(0, 0, 1)
    private(set) var previousProbePos = SIMD3<Float>.zero
    private(set) var previousWbGain = SIMD3<Float>.one
    private(set) var previousMaxMip: Float = 3.0

    public private(set) var smoothedSH = RAVEStageSH()
    public private(set) var smoothedKeyDir = simd_normalize(SIMD3<Float>(0.3, 0.9, 0.3))
    public private(set) var smoothedKeyColor = SIMD3<Float>.zero
    public private(set) var smoothedWbGain = SIMD3<Float>.one
    public private(set) var probeBlend: Float = 1.0
    public private(set) var nearestProbeDistance: Float = 0
    private var hasInitializedSmoothing = false

    public var cachedProbeCount: Int { cache.count }

    /// Each cached probe: where it was captured, how old, how bright, and whether it sees the lit point.
    public func probeSummaries(now: Double = CACurrentMediaTime()) -> [(position: SIMD3<Float>, age: Double, luma: Float, seen: Bool)] {
        cache.map { ($0.worldPosition, now - $0.timestamp, Self.luma($0.meanRadiance), visibility[$0.timestamp] ?? true) }
    }
    public var hasLiveProbe: Bool { activeProbe?.texture != nil }

    public func ingest(_ sample: RAVEStageLightSample) {
        // A light switched on or off: the brightness changed by >40% while the wearer
        // stayed put. Walking from a lit corridor into a dark bathroom changes it as much,
        // but by moving; comparing against the nearest cached probe (as before) took that
        // for a switch and dropped every older probe, the corridor's included.
        if let last = lastIngested,
           simd_distance(last.worldPosition, sample.worldPosition) < Self.switchStillRadius,
           sample.timestamp - last.timestamp < 8 {
            let oldLuma = max(Self.luma(last.meanRadiance), 1e-4)
            let newLuma = max(Self.luma(sample.meanRadiance), 1e-4)
            if max(newLuma / oldLuma, oldLuma / newLuma) > 1.4 {
                // The switch lights its own surroundings: forget older probes near it only.
                cache.removeAll {
                    sample.timestamp - $0.timestamp > 12.0
                        && simd_distance($0.worldPosition, sample.worldPosition) < Self.switchReach
                }
            }
        }
        lastIngested = sample

        // Replace an existing probe in the same spatial cell, else append.
        if let idx = cache.firstIndex(where: { simd_distance($0.worldPosition, sample.worldPosition) < Self.cellMergeRadius }) {
            cache[idx] = sample
        } else {
            cache.append(sample)
            if cache.count > Self.maxCachedProbes {
                if let oldest = cache.indices.min(by: { cache[$0].timestamp < cache[$1].timestamp }) {
                    cache.remove(at: oldest)
                }
            }
        }
    }

    /// Evaluates the spatial probe cache at `characterPos` and advances temporal
    /// smoothing by `dt` seconds.
    /// `lineOfSight(probe, point)` says whether nothing solid (the room's walls) stands between a
    /// probe's position and the lit point; nil treats every probe as seeing it. ARKit places every
    /// probe where the headset was, so a probe from the next room describes that room, not the
    /// character's: it then counts `blockedWeight` as much.
    public func step(dt: Float, characterPos: SIMD3<Float>, now: Double = CACurrentMediaTime(),
                     lineOfSight: ((SIMD3<Float>, SIMD3<Float>) -> Bool)? = nil) {
        guard !cache.isEmpty else { return }
        refreshVisibility(at: characterPos, now: now, lineOfSight: lineOfSight)

        // Rank cached probes by distance to the character's position, those it can't see last.
        let ranked = cache.map { probe -> (probe: RAVEStageLightSample, dist: Float, seen: Bool) in
            (probe, simd_distance(characterPos, probe.worldPosition), visibility[probe.timestamp] ?? true)
        }.sorted { ($0.seen ? 0 : 1, $0.dist) < ($1.seen ? 0 : 1, $1.dist) }

        let nearest = ranked[0]
        nearestProbeDistance = nearest.dist

        // Switch active specular cubemap when the nearest probe (or its texture) changes.
        let currentTexID = activeProbe?.texture.map { ObjectIdentifier($0 as AnyObject) }
        let nearestTexID = nearest.probe.texture.map { ObjectIdentifier($0 as AnyObject) }
        if activeProbe == nil || currentTexID != nearestTexID {
            if let prev = activeProbe, let prevTex = prev.texture {
                previousTexture = prevTex
                previousInvRot0 = prev.probeInvRot0
                previousInvRot1 = prev.probeInvRot1
                previousInvRot2 = prev.probeInvRot2
                previousProbePos = prev.worldPosition
                previousWbGain = prev.whiteBalanceGain
                previousMaxMip = Float(max(0, prev.mipCount - 1))
                probeBlend = 0.0
            } else {
                previousTexture = nearest.probe.texture
                previousInvRot0 = nearest.probe.probeInvRot0
                previousInvRot1 = nearest.probe.probeInvRot1
                previousInvRot2 = nearest.probe.probeInvRot2
                previousProbePos = nearest.probe.worldPosition
                previousWbGain = nearest.probe.whiteBalanceGain
                previousMaxMip = Float(max(0, nearest.probe.mipCount - 1))
                probeBlend = 1.0
            }
            activeProbe = nearest.probe
        }

        // Inverse-distance + gentle recency blend over up to the 4 nearest probes.
        var targetSH = RAVEStageSH()
        var targetKeyDir = SIMD3<Float>.zero
        var targetKeyColor = SIMD3<Float>.zero
        var targetWbGain = SIMD3<Float>.zero
        var totalWeight: Float = 0

        for entry in ranked.prefix(4) {
            let age = Float(max(0, now - entry.probe.timestamp))
            let wDist = 1.0 / (entry.dist * entry.dist + 0.25)
            let wAge = expf(-age / 240.0)
            let w = wDist * wAge * (entry.seen ? 1 : Self.blockedWeight)
            targetSH.accumulate(entry.probe.sh, weight: w)
            targetKeyDir += entry.probe.dominantDirection * w
            targetKeyColor += entry.probe.dominantColor * w
            targetWbGain += entry.probe.whiteBalanceGain * w
            totalWeight += w
        }

        if totalWeight > 0 {
            let invW = 1.0 / totalWeight
            targetSH = targetSH.scaled(by: invW)
            targetKeyColor *= invW
            targetWbGain *= invW
            let len = simd_length(targetKeyDir)
            targetKeyDir = len > 1e-4 ? (targetKeyDir / len) : nearest.probe.dominantDirection
        }

        // If the character is far from every captured probe (> 2 m), soften
        // directional specificity so a ceiling lamp directly over the wearer
        // doesn't project a mismatched highlight onto a distant character.
        let distFade = simd_clamp((nearest.dist - 2.0) / 4.0, 0, 1)
        if distFade > 0 {
            targetSH = targetSH.attenuatingDirectionality(
                band1Scale: 1.0 - 0.35 * distFade,
                band2Scale: 1.0 - 0.75 * distFade
            )
            targetKeyColor *= (1.0 - 0.70 * distFade)
        }

        if !hasInitializedSmoothing {
            smoothedSH = targetSH
            smoothedKeyDir = targetKeyDir
            smoothedKeyColor = targetKeyColor
            smoothedWbGain = targetWbGain
            hasInitializedSmoothing = true
            return
        }

        let clampedDt = max(0, min(dt, 0.25))
        let alpha = 1.0 - expf(-clampedDt / 0.35)
        smoothedSH = RAVEStageSH.lerp(smoothedSH, targetSH, t: alpha)
        let mixedDir = simd_mix(smoothedKeyDir, targetKeyDir, SIMD3(repeating: alpha))
        let len = simd_length(mixedDir)
        smoothedKeyDir = len > 1e-4 ? mixedDir / len : targetKeyDir
        smoothedKeyColor = simd_mix(smoothedKeyColor, targetKeyColor, SIMD3(repeating: alpha))
        smoothedWbGain = simd_mix(smoothedWbGain, targetWbGain, SIMD3(repeating: alpha))
        if probeBlend < 1.0 {
            probeBlend = min(1.0, probeBlend + clampedDt / 0.45)
        }
    }

    /// Line-of-sight tests are a few thousand ray-triangle tests each, so they run at most twice a
    /// second, or when the lit point moves 30 cm or a probe arrives.
    private func refreshVisibility(at point: SIMD3<Float>, now: Double,
                                   lineOfSight: ((SIMD3<Float>, SIMD3<Float>) -> Bool)?) {
        guard let lineOfSight else {
            visibility.removeAll()
            visibleProbeCount = cache.count
            return
        }
        let moved = visibilityPoint.map { simd_distance($0, point) > 0.3 } ?? true
        let unknown = cache.contains { visibility[$0.timestamp] == nil }
        guard moved || unknown || now - visibilityAt > 0.5 else { return }
        var next: [Double: Bool] = [:]
        for probe in cache { next[probe.timestamp] = lineOfSight(probe.worldPosition, point) }
        visibility = next
        visibilityPoint = point
        visibilityAt = now
        visibleProbeCount = next.values.filter { $0 }.count
    }

    public func textures(fallback: MTLTexture) -> (current: MTLTexture, previous: MTLTexture) {
        guard let tex = activeProbe?.texture else { return (fallback, fallback) }
        return (tex, previousTexture ?? tex)
    }

    public func apply(to uniforms: inout RAVEStageFrameUniforms,
               envIntensity: Float) {
        guard let sample = activeProbe else { return }
        let sh = smoothedSH.scaled(by: envIntensity)
        uniforms.sh0 = sh.c0; uniforms.sh1 = sh.c1; uniforms.sh2 = sh.c2
        uniforms.sh3 = sh.c3; uniforms.sh4 = sh.c4; uniforms.sh5 = sh.c5
        uniforms.sh6 = sh.c6; uniforms.sh7 = sh.c7; uniforms.sh8 = sh.c8
        uniforms.keyDir = smoothedKeyDir
        uniforms.keyColor = smoothedKeyColor * envIntensity
        uniforms.fillColor = .zero
        uniforms.rimColor = .zero
        uniforms.probeInvRot0 = sample.probeInvRot0
        uniforms.probeInvRot1 = sample.probeInvRot1
        uniforms.probeInvRot2 = sample.probeInvRot2
        uniforms.prevProbeInvRot0 = previousInvRot0
        uniforms.prevProbeInvRot1 = previousInvRot1
        uniforms.prevProbeInvRot2 = previousInvRot2
        uniforms.wbGain = sample.whiteBalanceGain
        uniforms.prevWbGain = previousWbGain
        uniforms.probePos = sample.worldPosition
        uniforms.prevProbePos = previousProbePos
        uniforms.envMode = 1
        uniforms.envBlend = probeBlend
        uniforms.envIntensity = envIntensity
        uniforms.envMaxMip = Float(max(0, sample.mipCount - 1))
        uniforms.prevEnvMaxMip = previousMaxMip
        uniforms.exposure = 1.0
    }
}

