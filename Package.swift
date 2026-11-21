// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RAVEEngine",
    // Strings a target puts on screen itself (RAVESleeve's presets) live in
    // that target's String Catalog; apps localise the labels they pass in.
    defaultLocalization: "en",
    // visionOS is the product focus. macOS is declared for two reasons: the
    // pure sensing/binding logic is deliberately framework-free so `swift test`
    // can run it on the host, and the Engine's stated future is a Mac port.
    // ARKit-backed files guard with `#if os(visionOS)` rather than forcing the
    // whole package to one platform.
    //
    // iOS is declared because an omitted platform is not an excluded one: it
    // gets SwiftPM's own default floor instead, and RAVEDiagnostics then fails
    // to build for an iOS client on `OSSignposter` (iOS 15) and SwiftUI
    // (iOS 13) — floors nothing here has ever targeted.
    platforms: [.visionOS(.v26), .macOS(.v14), .iOS(.v26)],
    products: [
        .library(name: "RAVEInput", targets: ["RAVEInput"]),
        .library(name: "RAVEDiagnostics", targets: ["RAVEDiagnostics"]),
        .library(name: "RAVERig", targets: ["RAVERig"]),
        .library(name: "RAVEHolo", targets: ["RAVEHolo"]),
        .library(name: "RAVEPanel", targets: ["RAVEPanel"]),
        .library(name: "RAVESleeve", targets: ["RAVESleeve"]),
        .library(name: "RAVESharedSpace", targets: ["RAVESharedSpace"]),
        .library(name: "RAVEModuleBus", targets: ["RAVEModuleBus"]),
        .library(name: "RAVEFoveatedGaze", targets: ["RAVEFoveatedGaze"]),
        .library(name: "RAVEGuardian", targets: ["RAVEGuardian"]),
        .library(name: "RAVEStage", targets: ["RAVEStage"]),
        .library(name: "RAVEActivityEnergy", targets: ["RAVEActivityEnergy"]),
    ],
    // The one external dependency: RAVEInput hands its diagnostics over as
    // log messages, so each value keeps its own privacy (a Quest's address and
    // name stay private, calibration numbers public). It links only DebugTrace's
    // small `DebugLog` product (the message type and logger, no dependencies),
    // not the trace builder, registry or server: an app that links DebugTrace
    // gets these lines in its console and traces anyway. DebugTrace links
    // neither RAVE package. See ~/Projects/CLAUDE.md.
    dependencies: [
        .package(path: "../DebugTrace"),
    ],
    targets: [
        .target(name: "RAVEInput", dependencies: [.product(name: "DebugLog", package: "DebugTrace")]),
        .testTarget(name: "RAVEInputTests", dependencies: ["RAVEInput"]),
        .target(name: "RAVEDiagnostics"),
        .testTarget(name: "RAVEDiagnosticsTests", dependencies: ["RAVEDiagnostics"]),
        // Skeleton geometry and IK. Framework-free like the sensing core, and
        // for a sharper reason: its two consumers share nothing but the maths.
        // One drives a RealityKit SkeletalPose, the other a GoldSrc bone
        // palette bound for a Metal vertex shader, so anything that cannot be
        // written without naming a framework belongs in that app's adapter.
        .target(name: "RAVERig"),
        .testTarget(name: "RAVERigTests", dependencies: ["RAVERig"]),
        // In-world holographic UI: panels, gauges and SDF text drawn in Metal
        // (a Metal 4 or a classic Metal 3 encoder) into a pass the host app owns (Compositor Services has no RealityKit,
        // so this is how an immersive Metal app gets hand- and object-anchored
        // readouts). Layout and the glyph atlas are CPU-side and host-tested;
        // the renderer compiles its shader source at runtime.
        // Depends on RAVEInput for the palm anchor (`RAVEPalmAnchor`,
        // re-exported under its old name) and on RAVESleeve for the sleeve it
        // draws for Metal hosts (`RAVEHoloSleeve`, the counterpart of
        // RAVEPanel's `RAVESleevePanels`); the renderer and layout name no
        // input type. Logs (a character no font draws) through DebugLog.
        .target(name: "RAVEHolo", dependencies: ["RAVEInput", "RAVESleeve",
                                                 .product(name: "DebugLog", package: "DebugTrace")]),
        .testTarget(name: "RAVEHoloTests", dependencies: ["RAVEHolo", "RAVEInput"]),
        // Any SwiftUI view as a panel in a RealityKit scene: its chrome, the
        // attachment hosting fix, placing it in the world, over a palm or
        // ahead of the viewer, and whether anyone can see it. The RealityKit
        // counterpart of RAVEHolo, sharing its palm anchor (so the
        // placement maths exists once for Metal and RealityKit hosts). It
        // lives in RAVEInput, not RAVEHolo: RAVEPanel has no use for a Metal
        // renderer (RAVEHolo's Metal 4 half does not build for the visionOS
        // simulator; its Metal 3 half does). The
        // rules are framework-free and host-tested; the entity half is
        // visionOS-only. Content-agnostic: never imports RAVESDK.
        // It also draws a sleeve (RAVESleeve) as flat SwiftUI tiles, hence that
        // dependency.
        .target(name: "RAVEPanel", dependencies: ["RAVEInput", "RAVESleeve"]),
        .testTarget(name: "RAVEPanelTests", dependencies: ["RAVEPanel"]),
        // A HUD worn on the forearm: the arm as a coordinate system (from the
        // hand skeleton's two forearm joints), a follower that stays on the arm
        // in motion, a declarative layout of pages and tiles (Codable, so a
        // deck of keys is a JSON file), faces that show as the arm turns, gaze
        // and direct-touch presses, a radial menu any input drives, and
        // docked panels. Foundation + simd, host-tested; it draws nothing.
        // RAVEPanel (RealityKit) and RAVEHolo (Metal) are its two renderers,
        // so the rules exist once for both kinds of host.
        .target(name: "RAVESleeve", dependencies: ["RAVEInput"], resources: [.process("Resources")]),
        .testTarget(name: "RAVESleeveTests", dependencies: ["RAVESleeve", "RAVEModuleBus"]),
        // Several apps sharing one immersive space as modules of one process
        // (Nexus), since visionOS shows only the space-owning app's windows.
        // The broker opens the space while anyone wants it, the policy settles
        // its single immersion style, arm visibility and surroundings, one
        // ARKit session serves everyone, and each module's content sits under
        // its own root with taps routed back to it. Policy and broker are
        // framework-free and host-tested; the space itself is visionOS-only.
        // Logs through DebugLog like RAVEInput.
        .target(name: "RAVESharedSpace", dependencies: [.product(name: "DebugLog", package: "DebugTrace")]),
        .testTarget(name: "RAVESharedSpaceTests", dependencies: ["RAVESharedSpace"]),
        // The channel between modules in one process (Nexus): typed context feeds a
        // module publishes (what is playing, what was said, where the screen is) and
        // actions it offers (pause, skip), plus the shared media vocabulary, so a
        // companion can watch along without importing the player. Foundation and
        // simd only, host-tested; no dependency on RAVESharedSpace, so any module
        // can link it whether or not it lives in a shared space.
        .target(name: "RAVEModuleBus"),
        .testTarget(name: "RAVEModuleBusTests", dependencies: ["RAVEModuleBus"]),
        // Gaze from Apple's FoveatedStreaming (visionOS 27): the host half
        // (a message-channel receiver, the official provider feed, plug-in
        // discovery) and the extension half (a gaze-only streaming provider
        // an app's extension target subclasses in one line). Its own target so
        // RAVEInput's other consumers never link FoveatedStreaming. Everything
        // sits under `canImport(FoveatedStreaming)`, so it builds empty on
        // macOS and in the simulator. The wire format is RAVEInput's.
        // FoveatedStreaming exists from visionOS 26.4: an app with a lower
        // floor weak-links it itself (`OTHER_LDFLAGS[sdk=xros*] = -weak_framework
        // FoveatedStreaming`, as Longwave does). SwiftPM can't say "device only",
        // and the simulator has no such framework.
        .target(name: "RAVEFoveatedGaze", dependencies: ["RAVEInput", .product(name: "DebugLog", package: "DebugTrace")]),
        // A Guardian-style room boundary from visionOS's world mesh: the walls
        // (and optionally furniture) light up as a tinted grid where the head,
        // a hand or a controller is close to one or heading for one fast. The
        // map, the alert rules, the chunk layout and the settings are
        // Foundation + simd and host-tested; the RealityKit renderer, the
        // MeshAnchor extraction and the optional ARKit sensor are visionOS-only.
        // Takes probes as plain points, so it names no RAVEInput type.
        // Consumers: Longwave (PCVR space), spatial-ai-character.
        .target(name: "RAVEGuardian", dependencies: [.product(name: "DebugLog", package: "DebugTrace")]),
        .testTarget(name: "RAVEGuardianTests", dependencies: ["RAVEGuardian"]),
        // A Compositor Services stage (moved out of spatial-ai-character's
        // MetalSpace, 2026-11-21): the frame loop over a LayerRenderer, the
        // ARKit providers it needs, skinned PBR meshes, live room light from
        // environment probes, the room mesh into depth or as a wireframe, and an
        // underlay hook so a game engine can draw a map into the same frame
        // first. The host supplies poses and shape weights per frame, so it
        // names no animation system or file format. Lighting maths, meshes,
        // pipelines and room raycasts are plain Metal + simd and host-tested;
        // the loop and ARKit half are visionOS-only.
        // Consumers: spatial-ai-character (the room character's Metal space);
        // Oneiros is the candidate second.
        .target(name: "RAVEStage", dependencies: [.product(name: "DebugLog", package: "DebugTrace")]),
        .testTarget(name: "RAVEStageTests", dependencies: ["RAVEStage"]),
        // Active energy from head and hand motion during VR play, for saving
        // fitnessGaming workouts to Health (visionOS has no HKWorkoutSession, so
        // no heart rate): windowed head speed, vertical work and head-relative
        // hand speed, mapped to METs anchored on the Compendium and VR Health
        // Institute figures, then kcal from body mass. Foundation + simd only, an
        // isolation-free Codable value type, host-tested. The HealthKit writing
        // is RAVESDK's. Consumers: Longwave (PCVR) first; spatial-ai-character,
        // Oneiros and LambdaVision planned.
        .target(name: "RAVEActivityEnergy"),
        .testTarget(name: "RAVEActivityEnergyTests", dependencies: ["RAVEActivityEnergy"]),
    ]
)
