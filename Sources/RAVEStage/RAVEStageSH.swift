//
//  RAVEStageSH.swift
//  RAVEStage
//
//  L2 spherical-harmonic diffuse irradiance, the form the stage's shader reads.
//  Foundation + simd, host-tested.
//

import simd

/// Pre-convolved L2 Spherical Harmonics diffuse irradiance (`E(N) / pi`) in
/// linear sRGB, with basis constants folded in so the fragment shader only
/// evaluates 9 FMAs.
public struct RAVEStageSH: Sendable, Equatable {
    public var c0: SIMD3<Float> = .zero
    public var c1: SIMD3<Float> = .zero
    public var c2: SIMD3<Float> = .zero
    public var c3: SIMD3<Float> = .zero
    public var c4: SIMD3<Float> = .zero
    public var c5: SIMD3<Float> = .zero
    public var c6: SIMD3<Float> = .zero
    public var c7: SIMD3<Float> = .zero
    public var c8: SIMD3<Float> = .zero

    public init(c0: SIMD3<Float> = .zero, c1: SIMD3<Float> = .zero, c2: SIMD3<Float> = .zero,
                c3: SIMD3<Float> = .zero, c4: SIMD3<Float> = .zero, c5: SIMD3<Float> = .zero,
                c6: SIMD3<Float> = .zero, c7: SIMD3<Float> = .zero, c8: SIMD3<Float> = .zero) {
        self.c0 = c0; self.c1 = c1; self.c2 = c2; self.c3 = c3; self.c4 = c4
        self.c5 = c5; self.c6 = c6; self.c7 = c7; self.c8 = c8
    }

    /// Exact SH irradiance for a sky/ground hemisphere ambient (`mix(ground, sky, N.y * 0.5 + 0.5)`).
    public static func hemisphere(sky: SIMD3<Float>, ground: SIMD3<Float>) -> RAVEStageSH {
        RAVEStageSH(c0: (sky + ground) * 0.5, c1: (sky - ground) * 0.5)
    }

    public static func lerp(_ a: RAVEStageSH, _ b: RAVEStageSH, t: Float) -> RAVEStageSH {
        let s = SIMD3<Float>(repeating: simd_clamp(t, 0, 1))
        return RAVEStageSH(
            c0: simd_mix(a.c0, b.c0, s), c1: simd_mix(a.c1, b.c1, s), c2: simd_mix(a.c2, b.c2, s),
            c3: simd_mix(a.c3, b.c3, s), c4: simd_mix(a.c4, b.c4, s), c5: simd_mix(a.c5, b.c5, s),
            c6: simd_mix(a.c6, b.c6, s), c7: simd_mix(a.c7, b.c7, s), c8: simd_mix(a.c8, b.c8, s))
    }

    public mutating func accumulate(_ other: RAVEStageSH, weight: Float) {
        c0 += other.c0 * weight; c1 += other.c1 * weight; c2 += other.c2 * weight
        c3 += other.c3 * weight; c4 += other.c4 * weight; c5 += other.c5 * weight
        c6 += other.c6 * weight; c7 += other.c7 * weight; c8 += other.c8 * weight
    }

    public func scaled(by factor: Float) -> RAVEStageSH {
        RAVEStageSH(c0: c0 * factor, c1: c1 * factor, c2: c2 * factor,
                    c3: c3 * factor, c4: c4 * factor, c5: c5 * factor,
                    c6: c6 * factor, c7: c7 * factor, c8: c8 * factor)
    }

    public func tinted(by gain: SIMD3<Float>) -> RAVEStageSH {
        RAVEStageSH(c0: c0 * gain, c1: c1 * gain, c2: c2 * gain,
                    c3: c3 * gain, c4: c4 * gain, c5: c5 * gain,
                    c6: c6 * gain, c7: c7 * gain, c8: c8 * gain)
    }

    /// Attenuates higher-order directional bands (L1 and L2) when the nearest
    /// probe is far from the lit object, keeping soft ambient bounce accurate
    /// without projecting a distant ceiling lamp from the wearer's location.
    public func attenuatingDirectionality(band1Scale: Float, band2Scale: Float) -> RAVEStageSH {
        RAVEStageSH(c0: c0,
                    c1: c1 * band1Scale, c2: c2 * band1Scale, c3: c3 * band1Scale,
                    c4: c4 * band2Scale, c5: c5 * band2Scale, c6: c6 * band2Scale,
                    c7: c7 * band2Scale, c8: c8 * band2Scale)
    }

    /// Evaluates `E(N) / pi` for a unit world-space normal (matches the Metal shader).
    public func evaluate(normal n: SIMD3<Float>) -> SIMD3<Float> {
        var r = c0
        r += c1 * n.y
        r += c2 * n.z
        r += c3 * n.x
        r += c4 * (n.x * n.y)
        r += c5 * (n.y * n.z)
        r += c6 * (3 * n.z * n.z - 1)
        r += c7 * (n.x * n.z)
        r += c8 * (n.x * n.x - n.y * n.y)
        return simd_max(r, .zero)
    }
}

/// Half-float bits without `Float16`, which macOS on Intel lacks.
enum RAVEStageHalf {
    static func bits(_ value: Float) -> UInt16 {
        let f = value.bitPattern
        let sign = UInt16((f >> 16) & 0x8000)
        let exponent = Int((f >> 23) & 0xFF) - 127 + 15
        let mantissa = f & 0x7F_FFFF
        if (f & 0x7FFF_FFFF) > 0x7F80_0000 { return sign | 0x7E00 }          // NaN
        if exponent >= 31 { return sign | 0x7C00 }                            // overflow → inf
        if exponent <= 0 {
            guard exponent >= -10 else { return sign }                        // underflow → 0
            let m = (mantissa | 0x80_0000) >> UInt32(1 - exponent)
            return sign | UInt16((m + 0x1000) >> 13)
        }
        // `+`, not `|`: a mantissa that rounds up carries into the exponent.
        let rounded = (UInt32(exponent) << 10) + ((mantissa + 0x1000) >> 13)
        return sign | UInt16(truncatingIfNeeded: min(rounded, 0x7C00))
    }

    static func value(_ bits: UInt16) -> Float {
        let sign: Float = (bits & 0x8000) != 0 ? -1 : 1
        let exponent = Int((bits >> 10) & 0x1F)
        let mantissa = Float(bits & 0x3FF)
        if exponent == 0 { return sign * mantissa * powf(2, -24) }
        if exponent == 31 { return mantissa == 0 ? sign * .infinity : .nan }
        return sign * (1 + mantissa / 1024) * powf(2, Float(exponent - 15))
    }
}
