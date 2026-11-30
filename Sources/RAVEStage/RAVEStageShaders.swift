//
//  RAVEStageShaders.swift
//  RAVEStage
//
//  The stage's Metal source, compiled at runtime (SwiftPM's CLI builds no
//  `.metal`, as with RAVEHolo): skinned meshes with GGX PBR shading (normal,
//  roughness, metallic and emissive maps), live room light (L2 SH diffuse,
//  parallax-corrected cubemap specular, a dominant room light) or an analytic
//  three-light rig, Khronos PBR Neutral tone mapping, an optional tracking-area
//  output for Compositor Services, and the room mesh drawn into depth or as a
//  wireframe. Metal 3 throughout, so it runs in the visionOS simulator too.
//
//  The struct layouts here match `RAVEStageDrawUniforms`,
//  `RAVEStageFrameUniforms`, `RAVEStageVertex` and `RAVEStageRoomUniforms`.
//

public enum RAVEStageShaders {
    public static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexIn { float3 position; float3 normal; float2 uv; ushort4 joints; float4 weights; };
    struct DrawUniforms {
        float4x4 model;
        float4 tint;
        float3 emissiveColor;
        float alphaCutoff;
        float roughness;
        float metallic;
        float emissiveIntensity;
        uint hasTexture;
        uint skinned;
        uint flags;
        ushort trackingValue;
        ushort pad;
    };
    struct FrameUniforms {
        float3 cameraPos;
        float3 keyDir;
        float3 keyColor;
        float3 fillDir;
        float3 fillColor;
        float3 rimDir;
        float3 rimColor;
        float3 skyAmbient;
        float3 groundAmbient;
        float3 glowTint;
        float3 sh0;
        float3 sh1;
        float3 sh2;
        float3 sh3;
        float3 sh4;
        float3 sh5;
        float3 sh6;
        float3 sh7;
        float3 sh8;
        float3 probeInvRot0;
        float3 probeInvRot1;
        float3 probeInvRot2;
        float3 prevProbeInvRot0;
        float3 prevProbeInvRot1;
        float3 prevProbeInvRot2;
        float3 wbGain;
        float3 prevWbGain;
        float3 probePos;
        float3 prevProbePos;
        uint glowMode;
        float exposure;
        uint envMode;
        float envBlend;
        float envIntensity;
        float envMaxMip;
        float prevEnvMaxMip;
        float floorY;
    };
    struct RoomUniforms { float4x4 model; uint stride; };
    struct VOut { float4 position [[position]]; float3 worldPos; float3 normal; float2 uv; float4 vcolor; uint vmode [[flat]]; };
    struct DepthOut { float4 position [[position]]; };

    vertex VOut character_vertex(uint vid [[vertex_id]],
                                 device const VertexIn *vertices [[buffer(0)]],
                                 constant float4x4 &viewProjection [[buffer(1)]],
                                 constant DrawUniforms &draw [[buffer(2)]],
                                 device const float4x4 *palette [[buffer(3)]]) {
        VertexIn v = vertices[vid];
        float4 p = float4(v.position, 1);
        float3 n = v.normal;
        if (draw.skinned) {
            float4x4 skin = palette[v.joints.x] * v.weights.x + palette[v.joints.y] * v.weights.y
                          + palette[v.joints.z] * v.weights.z + palette[v.joints.w] * v.weights.w;
            p = skin * p;
            n = (skin * float4(n, 0)).xyz;
        }
        float4 world = draw.model * p;
        VOut o;
        o.position = viewProjection * world;
        o.worldPos = world.xyz;
        o.normal = normalize((draw.model * float4(n, 0)).xyz);
        o.uv = v.uv;
        // Per-vertex colour (flag 64, unskinned parts only, which never read `weights`): rgba in
        // `weights`, and in `joints.x` how it applies: 0 multiplies the texture, 1 keeps only the
        // texture's alpha (a silhouette), 2 is flat colour with no texture.
        o.vcolor = (draw.flags & 64u) != 0 ? v.weights : float4(1.0);
        o.vmode = (draw.flags & 64u) != 0 ? uint(v.joints.x) : 0u;
        return o;
    }

    static float3 perturbNormal(float3 N, float3 p, float2 uv, float3 mapN) {
        float3 dp1 = dfdx(p);
        float3 dp2 = dfdy(p);
        float2 duv1 = dfdx(uv);
        float2 duv2 = dfdy(uv);
        float3 dp2perp = cross(dp2, N);
        float3 dp1perp = cross(N, dp1);
        float3 T = dp2perp * duv1.x + dp1perp * duv2.x;
        float3 B = dp2perp * duv1.y + dp1perp * duv2.y;
        float maxLen = max(dot(T, T), dot(B, B));
        if (maxLen < 1e-10) return N;
        float invmax = rsqrt(maxLen);
        float3x3 TBN = float3x3(T * invmax, B * invmax, N);
        float3 tN = mapN * 2.0 - 1.0;
        return normalize(TBN * tN);
    }

    static float3 p3ToLinearSRGB(float3 p3) {
        return max(float3(
             1.2249401 * p3.r - 0.2249401 * p3.g,
            -0.0420569 * p3.r + 1.0420569 * p3.g,
            -0.0196376 * p3.r - 0.0786361 * p3.g + 1.0982737 * p3.b
        ), float3(0.0));
    }

    static float3 evalSHIrradiance(float3 N, constant FrameUniforms &frame) {
        float3 r = frame.sh0
                 + frame.sh1 * N.y
                 + frame.sh2 * N.z
                 + frame.sh3 * N.x
                 + frame.sh4 * (N.x * N.y)
                 + frame.sh5 * (N.y * N.z)
                 + frame.sh6 * (3.0 * N.z * N.z - 1.0)
                 + frame.sh7 * (N.x * N.z)
                 + frame.sh8 * (N.x * N.x - N.y * N.y);
        return max(r, float3(0.0));
    }

    // Analytical split-sum specular BRDF approximation (Karis / Lazarov).
    static float3 envBRDFApprox(float3 F0, float roughness, float NoV) {
        const float4 c0 = float4(-1.0, -0.0275, -0.572, 0.022);
        const float4 c1 = float4(1.0, 0.0425, 1.04, -0.04);
        float4 r = roughness * c0 + c1;
        float a004 = min(r.x * r.x, exp2(-9.28 * NoV)) * r.x + r.y;
        float2 AB = float2(-1.04, 1.04) * a004 + r.zw;
        return max(F0 * AB.x + AB.y, float3(0.0));
    }

    // Sphere-proxy parallax correction so reflections shift with the character's
    // world position relative to where the probe was captured.
    static float3 parallaxCorrect(float3 worldPos, float3 R, float3 probePos) {
        float3 offset = worldPos - probePos;
        const float proxyR = 3.5;
        float offLen = length(offset);
        if (offLen > proxyR * 0.85) offset *= (proxyR * 0.85) / offLen;
        float b = dot(offset, R);
        float c = dot(offset, offset) - proxyR * proxyR;
        float disc = max(b * b - c, 0.0);
        float tHit = -b + sqrt(disc);
        return normalize(offset + R * tHit);
    }

    static float3 sampleEnvSpecular(float3 worldPos, float3 R, float rough, constant FrameUniforms &frame,
                                    texturecube<float> currEnvCube, texturecube<float> prevEnvCube,
                                    sampler envS) {
        float3 dirCurr = frame.envMode != 0u ? parallaxCorrect(worldPos, R, frame.probePos) : R;
        float3 rCurr = float3(dot(frame.probeInvRot0, dirCurr),
                              dot(frame.probeInvRot1, dirCurr),
                              dot(frame.probeInvRot2, dirCurr));
        float3 curr = currEnvCube.sample(envS, rCurr, level(rough * frame.envMaxMip)).rgb;
        if (frame.envMode != 0u) {
            curr = p3ToLinearSRGB(max(curr, float3(0.0))) * frame.wbGain * frame.envIntensity;
            if (frame.envBlend < 0.999) {
                float3 dirPrev = parallaxCorrect(worldPos, R, frame.prevProbePos);
                float3 rPrev = float3(dot(frame.prevProbeInvRot0, dirPrev),
                                      dot(frame.prevProbeInvRot1, dirPrev),
                                      dot(frame.prevProbeInvRot2, dirPrev));
                float3 prev = prevEnvCube.sample(envS, rPrev, level(rough * frame.prevEnvMaxMip)).rgb;
                prev = p3ToLinearSRGB(max(prev, float3(0.0))) * frame.prevWbGain * frame.envIntensity;
                return mix(prev, curr, frame.envBlend);
            }
        }
        return max(curr, float3(0.0));
    }

    // Khronos PBR Neutral tone mapper: preserves true diffuse/passthrough colors
    // below 0.8 linear and smoothly compresses HDR highlights without hue shift.
    static float3 toneMapPBRNeutral(float3 color) {
        color = max(color, float3(0.0));
        const float startCompression = 0.8 - 0.04;
        const float desaturation = 0.15;
        float x = min(color.r, min(color.g, color.b));
        float offset = x < 0.08 ? x - 6.25 * x * x : 0.04;
        color -= offset;
        float peak = max(color.r, max(color.g, color.b));
        if (peak < startCompression) return color;
        const float d = 1.0 - startCompression;
        float newPeak = 1.0 - d * d / (peak + d - startCompression);
        color *= newPeak / peak;
        float g = 1.0 - 1.0 / (desaturation * (peak - newPeak) + 1.0);
        return mix(color, float3(newPeak), g);
    }

    static float3 evalGGX(float3 N, float3 V, float3 L, float3 lightColor,
                          float3 diffuseColor, float3 F0, float alpha, float specWeight) {
        float NoL = max(dot(N, L), 0.0);
        if (NoL <= 0.0) return float3(0.0);
        float3 H = normalize(V + L);
        float NoV = max(dot(N, V), 1e-4);
        float NoH = max(dot(N, H), 0.0);
        float VoH = max(dot(V, H), 0.0);
        float a2 = alpha * alpha;
        float d = (NoH * a2 - NoH) * NoH + 1.0;
        float D = a2 / (3.14159265 * d * d + 1e-5);
        float k = (alpha + 1.0) * (alpha + 1.0) * 0.125;
        float gV = NoV / (NoV * (1.0 - k) + k);
        float gL = NoL / (NoL * (1.0 - k) + k);
        float G = gV * gL;
        float3 F = F0 + (1.0 - F0) * pow(clamp(1.0 - VoH, 0.0, 1.0), 5.0);
        float3 specular = (D * G * F) / (4.0 * NoV * NoL + 1e-4);
        float3 kD = (1.0 - F) * diffuseColor;
        return (kD / 3.14159265 + specular * specWeight) * lightColor * NoL;
    }

    static float4 shade(VOut in, bool frontFacing, constant DrawUniforms &draw,
                        constant FrameUniforms &frame,
                        texture2d<float> tex, texture2d<float> normalTex,
                        texture2d<float> roughTex, texture2d<float> metalTex,
                        texture2d<float> emissiveTex,
                        texturecube<float> currEnvCube, texturecube<float> prevEnvCube,
                        sampler s, sampler envS) {
        float4 base = draw.tint * in.vcolor;
        if (in.vmode == 2u) {
            // flat colour
        } else if (in.vmode == 1u) {
            base.a *= draw.hasTexture ? tex.sample(s, in.uv).a : 1.0;
        } else if (draw.hasTexture) {
            base *= tex.sample(s, in.uv);
        }
        if (draw.alphaCutoff > 0 && base.a < draw.alphaCutoff) discard_fragment();

        float3 emissive = draw.emissiveColor;
        if ((draw.flags & 8u) != 0) {
            float3 texE = emissiveTex.sample(s, in.uv).rgb;
            float maxTint = max(emissive.r, max(emissive.g, emissive.b));
            emissive = maxTint > 0.01 ? texE * emissive : texE;
        }
        emissive *= draw.emissiveIntensity;
        if ((draw.flags & 16u) != 0) {
            if (frame.glowMode == 1u) {
                emissive = float3(0.0);
            } else if (frame.glowMode == 2u) {
                float bright = max(emissive.r, max(emissive.g, emissive.b));
                emissive = frame.glowTint * bright;
            }
        }

        if ((draw.flags & 32u) != 0) {
            return float4(toneMapPBRNeutral((base.rgb + emissive) * frame.exposure), base.a);
        }

        float3 N = normalize(frontFacing ? in.normal : -in.normal);
        if ((draw.flags & 1u) != 0) {
            N = perturbNormal(N, in.worldPos, in.uv, normalTex.sample(s, in.uv).rgb);
        }
        float rough = draw.roughness * ((draw.flags & 2u) != 0 ? roughTex.sample(s, in.uv).r : 1.0);
        float metal = draw.metallic * ((draw.flags & 4u) != 0 ? metalTex.sample(s, in.uv).r : 1.0);
        rough = clamp(rough, 0.045, 1.0);
        metal = clamp(metal, 0.0, 1.0);
        float alpha = rough * rough;
        float3 V = normalize(frame.cameraPos - in.worldPos);
        float NoV = max(dot(N, V), 1e-4);
        float3 R = reflect(-V, N);
        float3 F0 = mix(float3(0.04), base.rgb, metal);
        float3 diffuseColor = base.rgb * (1.0 - metal);

        // Subtle ground contact occlusion near the character's feet.
        float footHeight = max(0.0, in.worldPos.y - frame.floorY);
        float contactAO = mix(0.68, 1.0, smoothstep(0.0, 0.28, footHeight));

        float3 kS = envBRDFApprox(F0, rough, NoV);
        float3 kD = (1.0 - kS) * (1.0 - metal);
        float3 diffuseIBL = kD * base.rgb * evalSHIrradiance(N, frame);
        float3 specIBL = kS * sampleEnvSpecular(in.worldPos, R, rough, frame, currEnvCube, prevEnvCube, envS);

        float3 color = float3(0.0);
        if (frame.envMode != 0u) {
            // Live ARKit room lighting: L2 SH diffuse + cubemap specular + extracted dominant room light.
            color += evalGGX(N, V, normalize(frame.keyDir), frame.keyColor, diffuseColor, F0, alpha, 0.65);
            color += (diffuseIBL + specIBL) * contactAO;
        } else {
            // Analytical 3-point rig + procedural IBL (simulator / manual presets).
            color += evalGGX(N, V, normalize(frame.keyDir), frame.keyColor, diffuseColor, F0, alpha, 1.0);
            color += evalGGX(N, V, normalize(frame.fillDir), frame.fillColor, diffuseColor, F0, alpha, 1.0);
            color += evalGGX(N, V, normalize(frame.rimDir), frame.rimColor, diffuseColor, F0, alpha, 1.0);
            color += (diffuseIBL + specIBL * 0.55) * contactAO;
        }
        color += emissive;
        return float4(toneMapPBRNeutral(color * frame.exposure), base.a);
    }

    fragment float4 character_fragment(VOut in [[stage_in]], bool frontFacing [[front_facing]],
                                       constant DrawUniforms &draw [[buffer(2)]],
                                       constant FrameUniforms &frame [[buffer(4)]],
                                       texture2d<float> tex [[texture(0)]],
                                       texture2d<float> normalTex [[texture(1)]],
                                       texture2d<float> roughTex [[texture(2)]],
                                       texture2d<float> metalTex [[texture(3)]],
                                       texture2d<float> emissiveTex [[texture(4)]],
                                       texturecube<float> currEnvCube [[texture(5)]],
                                       texturecube<float> prevEnvCube [[texture(6)]],
                                       sampler s [[sampler(0)]],
                                       sampler envS [[sampler(1)]]) {
        return shade(in, frontFacing, draw, frame, tex, normalTex, roughTex, metalTex, emissiveTex,
                     currEnvCube, prevEnvCube, s, envS);
    }

    struct TrackedOut { float4 color [[color(0)]]; ushort area [[color(1)]]; };
    fragment TrackedOut character_fragment_tracked(VOut in [[stage_in]], bool frontFacing [[front_facing]],
                                                   constant DrawUniforms &draw [[buffer(2)]],
                                                   constant FrameUniforms &frame [[buffer(4)]],
                                                   texture2d<float> tex [[texture(0)]],
                                                   texture2d<float> normalTex [[texture(1)]],
                                                   texture2d<float> roughTex [[texture(2)]],
                                                   texture2d<float> metalTex [[texture(3)]],
                                                   texture2d<float> emissiveTex [[texture(4)]],
                                                   texturecube<float> currEnvCube [[texture(5)]],
                                                   texturecube<float> prevEnvCube [[texture(6)]],
                                                   sampler s [[sampler(0)]],
                                                   sampler envS [[sampler(1)]]) {
        TrackedOut o;
        o.color = shade(in, frontFacing, draw, frame, tex, normalTex, roughTex, metalTex, emissiveTex,
                        currEnvCube, prevEnvCube, s, envS);
        o.area = draw.trackingValue;
        return o;
    }

    vertex DepthOut room_vertex(uint vid [[vertex_id]], device const uchar *bytes [[buffer(0)]],
                                constant float4x4 &viewProjection [[buffer(1)]], constant RoomUniforms &room [[buffer(2)]]) {
        device const packed_float3 *p = (device const packed_float3 *)(bytes + vid * room.stride);
        DepthOut o;
        o.position = viewProjection * (room.model * float4(float3(*p), 1));
        return o;
    }
    fragment float4 room_wire_fragment(constant float4 &color [[buffer(0)]]) {
        return color;
    }
    """
}
