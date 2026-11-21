//
//  RAVEStageLightRig.swift
//  RAVEStage
//
//  The analytic light rigs (a key, a fill and a rim plus a sky/ground
//  ambient), the per-frame uniforms the shader reads, and emissive glow as
//  plain values. Foundation + simd, host-tested.
//

import simd

/// What the shader does with a material's emissive part this frame.
public enum RAVEStageGlow: Sendable, Equatable {
    /// As authored.
    case original
    /// No emission at all.
    case off
    /// The emissive brightness kept, its colour replaced (linear sRGB).
    case tint(SIMD3<Float>)

    var uniforms: (mode: UInt32, tint: SIMD3<Float>) {
        switch self {
        case .original: (0, .one)
        case .off: (1, .zero)
        case .tint(let c): (2, c)
        }
    }
}

/// A three-light rig with a hemisphere ambient, or the live room light
/// (`useLiveEnvironment`) with the rig as its fallback before a probe arrives.
public struct RAVEStageLightRig: Sendable, Equatable {
    public var preset: String = "studio"
    public var useLiveEnvironment: Bool = false
    public var keyDirection: SIMD3<Float> = simd_normalize(SIMD3(0.45, 0.85, 0.55))
    public var keyColor: SIMD3<Float> = SIMD3(1.0, 0.97, 0.93)
    public var keyIntensity: Float = 2.4
    public var fillDirection: SIMD3<Float> = simd_normalize(SIMD3(-0.7, 0.35, 0.35))
    public var fillColor: SIMD3<Float> = SIMD3(0.65, 0.78, 1.0)
    public var fillIntensity: Float = 0.85
    public var rimDirection: SIMD3<Float> = simd_normalize(SIMD3(-0.2, 0.5, -0.85))
    public var rimColor: SIMD3<Float> = SIMD3(0.95, 0.96, 1.0)
    public var rimIntensity: Float = 0.9
    public var skyAmbient: SIMD3<Float> = SIMD3(0.26, 0.29, 0.35)
    public var groundAmbient: SIMD3<Float> = SIMD3(0.11, 0.10, 0.12)
    public var exposure: Float = 1.0

    public init(preset: String = "studio", useLiveEnvironment: Bool = false,
                keyDirection: SIMD3<Float> = simd_normalize(SIMD3(0.45, 0.85, 0.55)),
                keyColor: SIMD3<Float> = SIMD3(1.0, 0.97, 0.93), keyIntensity: Float = 2.4,
                fillDirection: SIMD3<Float> = simd_normalize(SIMD3(-0.7, 0.35, 0.35)),
                fillColor: SIMD3<Float> = SIMD3(0.65, 0.78, 1.0), fillIntensity: Float = 0.85,
                rimDirection: SIMD3<Float> = simd_normalize(SIMD3(-0.2, 0.5, -0.85)),
                rimColor: SIMD3<Float> = SIMD3(0.95, 0.96, 1.0), rimIntensity: Float = 0.9,
                skyAmbient: SIMD3<Float> = SIMD3(0.26, 0.29, 0.35),
                groundAmbient: SIMD3<Float> = SIMD3(0.11, 0.10, 0.12), exposure: Float = 1.0) {
        self.preset = preset; self.useLiveEnvironment = useLiveEnvironment
        self.keyDirection = keyDirection; self.keyColor = keyColor; self.keyIntensity = keyIntensity
        self.fillDirection = fillDirection; self.fillColor = fillColor; self.fillIntensity = fillIntensity
        self.rimDirection = rimDirection; self.rimColor = rimColor; self.rimIntensity = rimIntensity
        self.skyAmbient = skyAmbient; self.groundAmbient = groundAmbient; self.exposure = exposure
    }

    /// Live room light (ARKit's environment probes), falling back to `room`.
    /// The dimmer values match the room's passthrough brightness (owner, 2026-11-20).
    public static let auto = RAVEStageLightRig(preset: "auto", useLiveEnvironment: true,
                                               keyIntensity: 1.7, fillIntensity: 0.65, rimIntensity: 0.45,
                                               skyAmbient: SIMD3(0.19, 0.21, 0.24),
                                               groundAmbient: SIMD3(0.08, 0.08, 0.09), exposure: 0.72)

    public static let room = RAVEStageLightRig(preset: "room", keyIntensity: 1.7, fillIntensity: 0.65,
                                               rimIntensity: 0.45, skyAmbient: SIMD3(0.19, 0.21, 0.24),
                                               groundAmbient: SIMD3(0.08, 0.08, 0.09), exposure: 0.72)

    public static let presets: [String: RAVEStageLightRig] = [
        "auto": .auto,
        "room": .room,
        "studio": RAVEStageLightRig(),
        "bright": RAVEStageLightRig(preset: "bright", keyIntensity: 3.2, fillIntensity: 1.3, rimIntensity: 1.1,
                                    skyAmbient: SIMD3(0.38, 0.40, 0.44), groundAmbient: SIMD3(0.18, 0.18, 0.20),
                                    exposure: 1.15),
        "warm": RAVEStageLightRig(preset: "warm", keyColor: SIMD3(1.0, 0.86, 0.68), keyIntensity: 2.6,
                                  fillColor: SIMD3(0.55, 0.68, 0.95), fillIntensity: 0.7,
                                  skyAmbient: SIMD3(0.28, 0.24, 0.22), groundAmbient: SIMD3(0.12, 0.08, 0.06)),
        "moody": RAVEStageLightRig(preset: "moody", keyIntensity: 2.2, fillIntensity: 0.35, rimIntensity: 1.4,
                                   skyAmbient: SIMD3(0.10, 0.12, 0.18), groundAmbient: SIMD3(0.04, 0.04, 0.06),
                                   exposure: 0.9),
    ]

    public func frameUniforms(cameraPos: SIMD3<Float>, glow: RAVEStageGlow = .original,
                              floorY: Float = 0) -> RAVEStageFrameUniforms {
        let g = glow.uniforms
        let sh = RAVEStageSH.hemisphere(sky: skyAmbient, ground: groundAmbient)
        return RAVEStageFrameUniforms(
            cameraPos: cameraPos,
            keyDir: keyDirection, keyColor: keyColor * keyIntensity,
            fillDir: fillDirection, fillColor: fillColor * fillIntensity,
            rimDir: rimDirection, rimColor: rimColor * rimIntensity,
            skyAmbient: skyAmbient, groundAmbient: groundAmbient,
            glowTint: g.tint,
            sh0: sh.c0, sh1: sh.c1, sh2: sh.c2, sh3: sh.c3,
            sh4: sh.c4, sh5: sh.c5, sh6: sh.c6, sh7: sh.c7, sh8: sh.c8,
            glowMode: g.mode, exposure: exposure,
            envMode: 0, envBlend: 1.0, envIntensity: 1.0,
            envMaxMip: 4.0, prevEnvMaxMip: 4.0, floorY: floorY)
    }
}

/// The per-frame fragment uniforms; the layout matches `FrameUniforms` in
/// `RAVEStageShaders.source` field for field.
public struct RAVEStageFrameUniforms: Sendable {
    public var cameraPos: SIMD3<Float> = .zero
    public var keyDir: SIMD3<Float> = .zero
    public var keyColor: SIMD3<Float> = .zero
    public var fillDir: SIMD3<Float> = .zero
    public var fillColor: SIMD3<Float> = .zero
    public var rimDir: SIMD3<Float> = .zero
    public var rimColor: SIMD3<Float> = .zero
    public var skyAmbient: SIMD3<Float> = .zero
    public var groundAmbient: SIMD3<Float> = .zero
    public var glowTint: SIMD3<Float> = .one
    public var sh0: SIMD3<Float> = .zero
    public var sh1: SIMD3<Float> = .zero
    public var sh2: SIMD3<Float> = .zero
    public var sh3: SIMD3<Float> = .zero
    public var sh4: SIMD3<Float> = .zero
    public var sh5: SIMD3<Float> = .zero
    public var sh6: SIMD3<Float> = .zero
    public var sh7: SIMD3<Float> = .zero
    public var sh8: SIMD3<Float> = .zero
    public var probeInvRot0: SIMD3<Float> = SIMD3(1, 0, 0)
    public var probeInvRot1: SIMD3<Float> = SIMD3(0, 1, 0)
    public var probeInvRot2: SIMD3<Float> = SIMD3(0, 0, 1)
    public var prevProbeInvRot0: SIMD3<Float> = SIMD3(1, 0, 0)
    public var prevProbeInvRot1: SIMD3<Float> = SIMD3(0, 1, 0)
    public var prevProbeInvRot2: SIMD3<Float> = SIMD3(0, 0, 1)
    public var wbGain: SIMD3<Float> = .one
    public var prevWbGain: SIMD3<Float> = .one
    public var probePos: SIMD3<Float> = .zero
    public var prevProbePos: SIMD3<Float> = .zero
    public var glowMode: UInt32 = 0
    public var exposure: Float = 1.0
    public var envMode: UInt32 = 0
    public var envBlend: Float = 1.0
    public var envIntensity: Float = 2.0
    public var envMaxMip: Float = 3.0
    public var prevEnvMaxMip: Float = 3.0
    public var floorY: Float = 0.0

    public init(cameraPos: SIMD3<Float> = .zero, keyDir: SIMD3<Float> = .zero, keyColor: SIMD3<Float> = .zero,
                fillDir: SIMD3<Float> = .zero, fillColor: SIMD3<Float> = .zero, rimDir: SIMD3<Float> = .zero,
                rimColor: SIMD3<Float> = .zero, skyAmbient: SIMD3<Float> = .zero,
                groundAmbient: SIMD3<Float> = .zero, glowTint: SIMD3<Float> = .one,
                sh0: SIMD3<Float> = .zero, sh1: SIMD3<Float> = .zero, sh2: SIMD3<Float> = .zero,
                sh3: SIMD3<Float> = .zero, sh4: SIMD3<Float> = .zero, sh5: SIMD3<Float> = .zero,
                sh6: SIMD3<Float> = .zero, sh7: SIMD3<Float> = .zero, sh8: SIMD3<Float> = .zero,
                glowMode: UInt32 = 0, exposure: Float = 1.0, envMode: UInt32 = 0, envBlend: Float = 1.0,
                envIntensity: Float = 2.0, envMaxMip: Float = 3.0, prevEnvMaxMip: Float = 3.0,
                floorY: Float = 0.0) {
        self.cameraPos = cameraPos; self.keyDir = keyDir; self.keyColor = keyColor
        self.fillDir = fillDir; self.fillColor = fillColor; self.rimDir = rimDir; self.rimColor = rimColor
        self.skyAmbient = skyAmbient; self.groundAmbient = groundAmbient; self.glowTint = glowTint
        self.sh0 = sh0; self.sh1 = sh1; self.sh2 = sh2; self.sh3 = sh3; self.sh4 = sh4
        self.sh5 = sh5; self.sh6 = sh6; self.sh7 = sh7; self.sh8 = sh8
        self.glowMode = glowMode; self.exposure = exposure; self.envMode = envMode; self.envBlend = envBlend
        self.envIntensity = envIntensity; self.envMaxMip = envMaxMip; self.prevEnvMaxMip = prevEnvMaxMip
        self.floorY = floorY
    }
}
