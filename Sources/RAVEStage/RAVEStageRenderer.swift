//
//  RAVEStageRenderer.swift
//  RAVEStage
//
//  A Compositor Services stage: the frame loop over a `LayerRenderer`, the
//  ARKit providers it needs (world tracking for the head, scene reconstruction
//  for the room, hands, environment light), the room mesh drawn into depth or
//  as a wireframe, live room lighting, and the host's models drawn over all of
//  it. Metal 3, so it runs in the visionOS simulator too (Metal 4 doesn't
//  build there). One render pass per eye (the dedicated layout), foveated when
//  the device offers it, reverse-Z. The loop is modelled on Oneiros's
//  `CompositorFrameLoop` (one device anchor per frame, queried at
//  presentation time).
//
//  The host supplies what to draw through `RAVEStageContent`: its update runs
//  in the frame's update phase, its scene after the head pose for the
//  presentation time is known. A host can also put something under the stage
//  in the same frame (`RAVEStageUnderlay`: a game engine drawing a map into the
//  same colour and depth); the stage then loads instead of clearing and draws
//  over it.
//
//  Moved from spatial-ai-character's MetalSpace (2026-11-21), where it ran the
//  room character at ~100 fps on the Vision Pro (GPU p95 ~6 ms).
//

#if os(visionOS)

import ARKit
import CompositorServices
import DebugLog
import Foundation
import Metal
import os
import QuartzCore
import simd
import SwiftUI

/// How the room's reconstructed mesh shows.
public enum RAVEStageRoomAppearance: String, Sendable {
    /// Not drawn: nothing real hides what the stage draws.
    case hidden
    /// Drawn into depth only, so walls and furniture hide what stands behind them.
    case occlusion
    /// Drawn as lines: architecture cyan, everything else orange.
    case wireframe
}

/// The layer every stage frame draws into: foveated when offered, one texture
/// per eye, reverse-Z depth, and a tracking-area texture for system hover and
/// look-and-pinch.
public struct RAVEStageLayerConfiguration: CompositorLayerConfiguration {
    /// The far plane in meters (`defaultDepthRange.x`); nil keeps the system's. The
    /// compositor shows pixels beyond it black, so a host drawing a whole map under the
    /// stage needs it far (a Source map spans up to ~830 m; Northstar's own app uses 5000).
    public var farPlane: Float?

    public init(farPlane: Float? = nil) { self.farPlane = farPlane }

    public func makeConfiguration(capabilities: LayerRenderer.Capabilities,
                                  configuration: inout LayerRenderer.Configuration) {
        let foveation = capabilities.supportsFoveation
        configuration.isFoveationEnabled = foveation
        let layouts = capabilities.supportedLayouts(options: foveation ? [.foveationEnabled] : [])
        configuration.layout = layouts.contains(.dedicated) ? .dedicated : (layouts.first ?? .dedicated)
        configuration.depthFormat = .depth32Float
        if let farPlane { configuration.defaultDepthRange.x = farPlane }
        let colors = capabilities.supportedColorFormats(options: [])
        if colors.contains(.bgra8Unorm_srgb) { configuration.colorFormat = .bgra8Unorm_srgb }
        let tracking = capabilities.supportedTrackingAreasFormats
        if let format = [MTLPixelFormat.r8Uint, .r16Uint].first(where: tracking.contains) {
            configuration.trackingAreasFormat = format
            configuration.trackingAreasUsage = [.renderTarget, .shaderRead]
        }
    }
}

/// Hands a layer from `CompositorLayer`'s closure to the main actor.
public struct RAVEStageLayerBox: @unchecked Sendable {
    public let layer: LayerRenderer
    public init(layer: LayerRenderer) { self.layer = layer }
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

/// Everything the host draws in one frame.
public struct RAVEStageScene: @unchecked Sendable {
    public var models: [RAVEStageModel] = []
    public var glow: RAVEStageGlow = .original
    /// The floor under the lit models (contact shadowing in the shader).
    public var floorY: Float = 0
    /// Where the room light is evaluated (the probe cache is spatial); the first model's origin when nil.
    public var lightingPosition: SIMD3<Float>?
    /// False skips the room mesh this frame, whatever the appearance (a full-immersion map, where the
    /// real room must hide nothing).
    public var drawsRoom = true

    public init(models: [RAVEStageModel] = [], glow: RAVEStageGlow = .original, floorY: Float = 0,
                lightingPosition: SIMD3<Float>? = nil, drawsRoom: Bool = true) {
        self.models = models; self.glow = glow; self.floorY = floorY
        self.lightingPosition = lightingPosition; self.drawsRoom = drawsRoom
    }
}

/// What a host draws on the stage. The stage calls the first two on its render
/// thread, the third on the main actor.
public protocol RAVEStageContent: AnyObject, Sendable {
    /// The frame's update phase, before the compositor's pacing wait: advance
    /// clocks and animation. No head pose yet.
    func stageUpdate(_ stage: RAVEStageRenderer, deltaTime: Double)
    /// After the head pose at the frame's presentation time is known: place
    /// things and say what to draw. `slot` is the frame's in-flight slot
    /// (`0 ..< RAVEStageSkin.slots`) for per-frame buffers.
    func stageScene(_ stage: RAVEStageRenderer, head: simd_float4x4, deltaTime: Double, slot: Int) -> RAVEStageScene
    /// Spatial events from the layer (look-and-pinch, direct pinches).
    @MainActor func stageSpatialEvents(_ stage: RAVEStageRenderer, _ events: SpatialEventCollection)
    /// The layer was invalidated and the loop ended (any thread).
    func stageClosed(_ stage: RAVEStageRenderer)
}

/// One eye of the frame, for an underlay.
public struct RAVEStageView: @unchecked Sendable {
    public let drawableIndex: Int
    public let viewIndex: Int
    public let color: MTLTexture
    public let depth: MTLTexture
    /// The array slice in `color` and `depth` (0 for the dedicated layout).
    public let slice: Int
    public let rasterizationRateMap: MTLRasterizationRateMap?
    public let viewport: MTLViewport
    /// The headset's world to this eye.
    public let view: simd_float4x4
    /// This eye's reverse-Z projection.
    public let projection: simd_float4x4
}

/// Something drawn under the stage in the same frame, into the same colour and
/// depth (a game engine's map). Runs on the render thread.
public protocol RAVEStageUnderlay: AnyObject, Sendable {
    /// Encode into every view's colour and depth (reverse-Z, depth stored so
    /// the stage tests against it) and return the command buffer the stage
    /// should continue in, uncommitted: the stage encodes its passes into it,
    /// presents and commits. Return nil to draw nothing this frame; the stage
    /// then clears as it does without an underlay.
    func encodeUnderlay(_ views: [RAVEStageView], head: simd_float4x4, stage: RAVEStageRenderer) -> MTLCommandBuffer?
}

/// The stage's own numbers, for a debug report.
public struct RAVEStageStats: Sendable {
    public var frames = 0
    public var framesWithAnchor = 0
    public var framesWithUnderlay = 0
    public var cpuMs: [Double] = []
    public var gpuMs: [Double] = []
    public var frameIntervals: [Double] = []
    public var views = 0
    public var layout = ""
    public var foveation = false
    public var renderQuality: Float?
    public var maxRenderQuality: Float?
    public var eyeTextureWidth = 0
    public var eyeTextureHeight = 0
    public var trackingAreas = false
    public var colorFormat = ""
    public var roomAppearance: RAVEStageRoomAppearance = .hidden
    public var roomDrawn = false
    public var roomMeshes = 0
    public var roomTriangles = 0
    public var worldTracking = ""
    public var sceneReconstruction = ""
    public var handTracking = ""
    public var environmentLight = ""
    public var environmentLightMode = "fallback"
    public var envProbeUpdates = 0
    public var envTextureSize = 0
    public var envMipCount = 0
    public var envCameraScaleReference: Float = 0
    public var envMeanRadiance: SIMD3<Float> = .zero
    public var envPeakRadiance: Float = 0
    public var envDominantDir: SIMD3<Float> = .zero
    public var envDominantColor: SIMD3<Float> = .zero
    public var envWhiteBalanceGain: SIMD3<Float> = .one
    public var envCachedProbes = 0
    public var envNearestProbeDistance: Float = 0
    /// Cached probes with no wall between them and the lit point.
    public var envVisibleProbes = 0
    /// The cached probes (position, age in seconds, luminance, in sight of the lit point).
    public var envProbes: [(position: SIMD3<Float>, age: Double, luma: Float, seen: Bool)] = []
    /// Where the lighting was evaluated this frame.
    public var envLitPoint: SIMD3<Float> = .zero
    public var envIntensity: Float = 2.0
    public var envBlend: Float = 1.0
    public var lightsPreset = "auto"
    public var latestHead: simd_float4x4?
    public var lastError: String?
    public var state = "starting"

    public init() {}

    /// Mean, p95 and max of a sample list, rounded to 0.01.
    public static func summary(_ v: [Double]) -> [String: Double] {
        guard !v.isEmpty else { return [:] }
        let sorted = v.sorted()
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        return ["mean": (v.reduce(0, +) / Double(v.count) * 100).rounded() / 100,
                "p95": (p95 * 100).rounded() / 100, "max": (sorted.last! * 100).rounded() / 100]
    }
}

public final class RAVEStageRenderer: @unchecked Sendable {

    public let layer: LayerRenderer
    public let device: MTLDevice
    /// The queue the stage commits on when no underlay hands it a buffer.
    public let commandQueue: MTLCommandQueue
    public let pipelines: RAVEStageMeshPipelines
    public let usesTracking: Bool

    private weak var content: (any RAVEStageContent)?
    private let roomPipeline: MTLRenderPipelineState
    private let roomWirePipeline: MTLRenderPipelineState
    private let fallbackEnvCube: MTLTexture
    private let inFlight = DispatchSemaphore(value: RAVEStageSkin.slots)
    private var slot = 0

    private let session = ARKitSession()
    private let worldTracking = WorldTrackingProvider()
    private let sceneReconstruction = SceneReconstructionProvider(modes: [.classification])
    private let handTracking = HandTrackingProvider()
    private let environmentLightLock = OSAllocatedUnfairLock<EnvironmentLightEstimationProvider?>(initialState: nil)
    private let pendingProbe = OSAllocatedUnfairLock<RAVEStageLightSample?>(initialState: nil)
    private let envProviderState = OSAllocatedUnfairLock<String>(
        initialState: EnvironmentLightEstimationProvider.isSupported ? "starting" : "unsupported"
    )
    private let lock = OSAllocatedUnfairLock(initialState: RAVEStageStats())
    private let log = DebugLogger(subsystem: Bundle.main.bundleIdentifier ?? "RAVEStage", category: "Stage")

    private struct RoomMesh: @unchecked Sendable {
        let anchor: MeshAnchor
        let architecture: IndexBuffer?
        let obstructions: IndexBuffer?
        let collision: RAVEStageRoomChunk
    }

    private struct IndexBuffer: @unchecked Sendable {
        let buffer: MTLBuffer
        let count: Int
    }

    private struct Settings: @unchecked Sendable {
        var appearance = RAVEStageRoomAppearance.hidden
        var lights = RAVEStageLightRig.auto
        var envIntensity: Float = 2.0
        var underlay: (any RAVEStageUnderlay)?
    }

    private let roomLock = OSAllocatedUnfairLock(initialState: [UUID: RoomMesh]())
    private let settings = OSAllocatedUnfairLock(initialState: Settings())

    private var envLighting = RAVEStageEnvironmentLighting()
    private var envProbeUpdates = 0
    private var lastFrame: Double = 0

    public var stats: RAVEStageStats { lock.withLock { $0 } }

    /// `content` is held weakly: the host owns the stage and its content.
    public init(layer: LayerRenderer, content: any RAVEStageContent) throws {
        self.layer = layer
        self.content = content
        device = layer.device
        guard let queue = device.makeCommandQueue() else { throw RAVEStageError.noBuffer("a command queue") }
        commandQueue = queue
        let config = layer.configuration
        usesTracking = config.trackingAreasFormat != .invalid
        pipelines = try RAVEStageMeshPipelines(device: device, colorFormat: config.colorFormat,
                                               depthFormat: config.depthFormat,
                                               trackingFormat: usesTracking ? config.trackingAreasFormat : .invalid)
        let library = pipelines.library
        let usesTracking = usesTracking
        roomPipeline = try pipelines.makePipeline { room in
            room.label = "RAVEStage room depth"
            room.vertexFunction = library.makeFunction(name: "room_vertex")
            room.colorAttachments[0].pixelFormat = config.colorFormat
            room.colorAttachments[0].writeMask = []
            if usesTracking {
                room.colorAttachments[1].pixelFormat = config.trackingAreasFormat
                room.colorAttachments[1].writeMask = []
            }
            room.depthAttachmentPixelFormat = config.depthFormat
        }
        roomWirePipeline = try pipelines.makePipeline { room in
            room.label = "RAVEStage room wireframe"
            room.vertexFunction = library.makeFunction(name: "room_vertex")
            room.fragmentFunction = library.makeFunction(name: "room_wire_fragment")
            room.colorAttachments[0].pixelFormat = config.colorFormat
            if usesTracking {
                room.colorAttachments[1].pixelFormat = config.trackingAreasFormat
                room.colorAttachments[1].writeMask = []
            }
            room.depthAttachmentPixelFormat = config.depthFormat
        }
        guard let fallbackEnvCube = RAVEStageProbeProcessor.makeProceduralCubemap(
            device: device, commandQueue: queue, rig: .room
        ) else { throw RAVEStageError.noBuffer("the fallback environment cubemap") }
        self.fallbackEnvCube = fallbackEnvCube

        let layoutName: String = switch config.layout {
        case .dedicated: "dedicated"
        case .shared: "shared"
        case .layered: "layered"
        @unknown default: "unknown"
        }
        let foveation = config.isFoveationEnabled
        let maxQuality = foveation ? config.maxRenderQuality.rawValue : nil
        let colorFormat = "\(config.colorFormat.rawValue)"
        lock.withLock {
            $0.layout = layoutName
            $0.foveation = foveation
            $0.maxRenderQuality = maxQuality
            $0.trackingAreas = usesTracking
            $0.colorFormat = colorFormat
        }
    }

    // MARK: Settings, from any thread

    public func setRoomAppearance(_ appearance: RAVEStageRoomAppearance) {
        settings.withLock { $0.appearance = appearance }
    }

    public func setLights(_ lights: RAVEStageLightRig) {
        settings.withLock { $0.lights = lights }
        lock.withLock { $0.lightsPreset = lights.preset }
    }

    /// The live room light's linear multiplier (clamped to 0.05 ... 12).
    public func setEnvironmentIntensity(_ intensity: Float) {
        settings.withLock { $0.envIntensity = max(0.05, min(intensity, 12.0)) }
    }

    /// Something drawn under the stage from the next frame on; nil for none.
    public func setUnderlay(_ underlay: (any RAVEStageUnderlay)?) {
        settings.withLock { $0.underlay = underlay }
    }

    // MARK: Queries, from any thread

    /// The room's mesh as world-space chunks for raycasts.
    /// Whether this frame's `head` is the headset's real pose (always true in the simulator, which
    /// has no world tracking and gets a stand-in at the origin). The first frames on a device come
    /// before tracking: a host placing something in front of the wearer waits for this. Read it
    /// from the content callbacks (the render thread).
    public private(set) var headTracked = false

    public func roomChunks() -> [RAVEStageRoomChunk] {
        roomLock.withLock { $0.values.map(\.collision) }
    }

    /// The latest hand anchors, or nil while hand tracking isn't running.
    public func latestHands() -> (left: HandAnchor?, right: HandAnchor?)? {
        guard HandTrackingProvider.isSupported, handTracking.state == .running else { return nil }
        let anchors = handTracking.latestAnchors
        return (anchors.leftHand, anchors.rightHand)
    }

    // MARK: Running

    @MainActor
    public func start() {
        layer.onSpatialEvent = { [weak self] events in
            guard let self, let content = self.content else { return }
            content.stageSpatialEvents(self, events)
        }
        let thread = Thread { [self] in
            Task { await self.runProviders() }
            self.loop()
        }
        thread.name = "RAVEStage render"
        thread.qualityOfService = .userInteractive
        // A secondary thread gets 512 KB; an engine drawing under the stage (Northstar) runs
        // deep work here between frames (a preview, a chapter's proof), so give it a main
        // thread's worth.
        thread.stackSize = 8 << 20
        thread.start()
    }

    private func runProviders() async {
        var envProvider: EnvironmentLightEstimationProvider?
        if EnvironmentLightEstimationProvider.isSupported {
            let needed = EnvironmentLightEstimationProvider.requiredAuthorizations
            var statuses = await session.queryAuthorization(for: needed)
            let undecided = needed.filter { statuses[$0] == .notDetermined }
            if !undecided.isEmpty {
                statuses.merge(await session.requestAuthorization(for: undecided)) { $1 }
            }
            if needed.allSatisfy({ statuses[$0] == .allowed }) {
                let provider = EnvironmentLightEstimationProvider()
                envProvider = provider
                environmentLightLock.withLock { $0 = provider }
            } else {
                envProviderState.withLock { $0 = "unauthorized" }
            }
        }

        var providers: [any DataProvider] = []
        if WorldTrackingProvider.isSupported { providers.append(worldTracking) }
        if SceneReconstructionProvider.isSupported { providers.append(sceneReconstruction) }
        if HandTrackingProvider.isSupported { providers.append(handTracking) }
        if let envProvider { providers.append(envProvider) }
        do { try await session.run(providers) } catch {
            log.error("ARKit session failed: \(String(describing: error), privacy: .public)")
            lock.withLock { $0.lastError = "ARKit: \(error)" }
        }

        await withTaskGroup(of: Void.self) { group in
            if SceneReconstructionProvider.isSupported {
                group.addTask { [self] in
                    for await update in sceneReconstruction.anchorUpdates {
                        let anchor = update.anchor
                        let mesh = update.event == .removed ? nil : makeRoomMesh(anchor)
                        let (count, triangles) = roomLock.withLock { room -> (Int, Int) in
                            room[anchor.id] = mesh
                            return (room.count, room.values.reduce(0) { $0 + $1.anchor.geometry.faces.count })
                        }
                        lock.withLock { $0.roomMeshes = count; $0.roomTriangles = triangles }
                    }
                }
            }
            if let envProvider {
                group.addTask { [self] in
                    for await update in envProvider.anchorUpdates {
                        guard update.event != .removed,
                              let texture = update.anchor.environmentTexture else { continue }
                        if let sample = RAVEStageProbeProcessor.process(
                            texture: texture,
                            originFromAnchor: update.anchor.originFromAnchorTransform,
                            cameraScaleReference: update.anchor.cameraScaleReference,
                            device: device,
                            commandQueue: commandQueue
                        ) {
                            pendingProbe.withLock { $0 = sample }
                        }
                    }
                }
            }
        }
    }

    private func makeRoomMesh(_ anchor: MeshAnchor) -> RoomMesh {
        let geometry = anchor.geometry
        let indices = geometry.faces.raveStageIndices()
        let classes = RAVEStageRoomClasses.faceClasses(geometry)
        var architecture: [UInt32] = []
        var obstructions: [UInt32] = []
        for face in 0..<(indices.count / 3) {
            let triangle = indices[face * 3..<(face * 3 + 3)]
            if face < classes.count, RAVEStageRoomClasses.isArchitecture(classes[face]) {
                architecture.append(contentsOf: triangle)
            } else {
                obstructions.append(contentsOf: triangle)
            }
        }
        func upload(_ indices: [UInt32]) -> IndexBuffer? {
            guard !indices.isEmpty,
                  let buffer = device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt32>.stride)
            else { return nil }
            return IndexBuffer(buffer: buffer, count: indices.count)
        }
        return RoomMesh(anchor: anchor, architecture: upload(architecture), obstructions: upload(obstructions),
                        collision: RAVEStageRoomChunk(anchor: anchor))
    }

    /// Waits until no frame is on the GPU (before replacing buffers a frame might read).
    public func drainFramesInFlight() {
        // A semaphore released below its starting value traps (libdispatch).
        for _ in 0..<RAVEStageSkin.slots { inFlight.wait() }
        for _ in 0..<RAVEStageSkin.slots { inFlight.signal() }
    }

    private func loop() {
        while true {
            switch layer.state {
            case .invalidated:
                lock.withLock { $0.state = "invalidated" }
                session.stop()
                drainFramesInFlight()
                content?.stageClosed(self)
                return
            case .paused:
                lock.withLock { $0.state = "paused" }
                layer.waitUntilRunning()
                lastFrame = 0
            default:
                lock.withLock { $0.state = "running" }
                autoreleasepool { frame() }
            }
        }
    }

    private func frame() {
        guard let frame = layer.queryNextFrame() else { return }
        let started = CACurrentMediaTime()
        frame.startUpdate()
        let dt = lastFrame == 0 ? 1.0 / 90 : started - lastFrame
        if lastFrame != 0 { lock.withLock { s in Self.keep(&s.frameIntervals, (started - lastFrame) * 1000) } }
        lastFrame = started
        let current = settings.withLock { $0 }
        if let sample = pendingProbe.withLock({ s -> RAVEStageLightSample? in
            defer { s = nil }
            return s
        }) {
            envLighting.ingest(sample)
            envProbeUpdates += 1
        }
        content?.stageUpdate(self, deltaTime: dt)
        frame.endUpdate()
        let updateMs = (CACurrentMediaTime() - started) * 1000

        guard let timing = frame.predictTiming() else { return }
        LayerRenderer.Clock().wait(until: timing.optimalInputTime)
        // CPU time counts from here: the wait above is the compositor pacing us.
        let encodeStart = CACurrentMediaTime()
        let drawables = frame.queryDrawables()
        guard !drawables.isEmpty else { return }
        frame.startSubmission()
        inFlight.wait()

        let presentation = drawables[0].frameTiming.presentationTime
        let seconds = LayerRenderer.Clock.Instant.epoch.duration(to: presentation).timeInterval
        let anchor = worldTracking.state == .running ? worldTracking.queryDeviceAnchor(atTimestamp: seconds) : nil
        // The simulator gives no anchor: stand at eye height at the origin.
        let head = anchor?.originFromAnchorTransform
            ?? simd_float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 1.6, 0, 1)))
        headTracked = anchor != nil || !WorldTrackingProvider.isSupported
        let scene = content?.stageScene(self, head: head, deltaTime: dt, slot: slot) ?? RAVEStageScene()

        let lightingPosition = scene.lightingPosition
            ?? scene.models.first.map { SIMD3($0.transform.columns.3.x, $0.transform.columns.3.y, $0.transform.columns.3.z) }
            ?? SIMD3(head.columns.3.x, 0, head.columns.3.z)
        // ARKit's probes all sit where the headset was; one seen from behind a wall lit another room.
        envLighting.step(dt: Float(dt), characterPos: lightingPosition) { [roomLock] probe, point in
            let chunks = roomLock.withLock { $0.values.map(\.collision) }
            return !RAVEStageRaycast.architectureBlocks(from: probe, to: point, chunks: chunks)
        }
        let lights = current.lights
        var frameUniforms = lights.frameUniforms(
            cameraPos: SIMD3(head.columns.3.x, head.columns.3.y, head.columns.3.z),
            glow: scene.glow, floorY: scene.floorY)
        let usingLiveEnv = lights.useLiveEnvironment && envLighting.hasLiveProbe
        if usingLiveEnv { envLighting.apply(to: &frameUniforms, envIntensity: current.envIntensity) }
        let environment = usingLiveEnv
            ? envLighting.textures(fallback: fallbackEnvCube)
            : (current: fallbackEnvCube, previous: fallbackEnvCube)

        let appearance = current.appearance
        let drawRoom = scene.drawsRoom && appearance != .hidden
        let room = drawRoom ? roomLock.withLock { Array($0.values) } : []

        // The eyes, for an underlay and for the passes below.
        var views: [RAVEStageView] = []
        for (d, drawable) in drawables.enumerated() {
            for (index, view) in drawable.views.enumerated() {
                let target = min(index, drawable.colorTextures.count - 1)
                let rateMap = layer.configuration.isFoveationEnabled && index < drawable.rasterizationRateMaps.count
                    ? drawable.rasterizationRateMaps[index] : nil
                views.append(RAVEStageView(
                    drawableIndex: d, viewIndex: index,
                    color: drawable.colorTextures[target],
                    depth: drawable.depthTextures[min(index, drawable.depthTextures.count - 1)],
                    slice: view.textureMap.sliceIndex, rasterizationRateMap: rateMap,
                    viewport: view.textureMap.viewport,
                    view: (head * view.transform).inverse,
                    projection: drawable.computeProjection(convention: .rightUpBack, viewIndex: index)))
            }
        }
        let underlaid = current.underlay?.encodeUnderlay(views, head: head, stage: self)
        guard let commands = underlaid ?? commandQueue.makeCommandBuffer() else { inFlight.signal(); return }

        var eye = 0
        for drawable in drawables {
            drawable.deviceAnchor = anchor
            var areaValues: [UInt64: UInt16] = [:]
            if usesTracking {
                for area in Set(scene.models.map(\.trackingArea)) where area != 0 {
                    // No addHoverEffect: the host decides whether a hover shows.
                    areaValues[area] = drawable.addTrackingArea(identifier: .init(area)).renderValue.rawValue
                }
            }
            for (index, _) in drawable.views.enumerated() {
                let view = views[eye]
                eye += 1
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = view.color
                pass.colorAttachments[0].loadAction = underlaid == nil ? .clear : .load
                pass.colorAttachments[0].storeAction = .store
                pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                let target = min(index, drawable.colorTextures.count - 1)
                if usesTracking, target < drawable.trackingAreasTextures.count {
                    pass.colorAttachments[1].texture = drawable.trackingAreasTextures[target]
                    pass.colorAttachments[1].loadAction = .clear
                    pass.colorAttachments[1].storeAction = .store
                    pass.colorAttachments[1].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                }
                pass.depthAttachment.texture = view.depth
                pass.depthAttachment.loadAction = underlaid == nil ? .clear : .load
                pass.depthAttachment.clearDepth = 0
                pass.depthAttachment.storeAction = .store
                pass.rasterizationRateMap = view.rasterizationRateMap
                guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { continue }
                encoder.setViewport(view.viewport)
                encoder.setDepthStencilState(pipelines.depthWrite)
                encoder.setFrontFacing(.counterClockwise)
                encoder.setCullMode(.none)
                var viewProjection = view.projection * view.view

                // The room into depth only.
                if appearance == .occlusion, !room.isEmpty {
                    encoder.setRenderPipelineState(roomPipeline)
                    encoder.setVertexBytes(&viewProjection, length: MemoryLayout<simd_float4x4>.stride, index: 1)
                    for mesh in room {
                        let mesh = mesh.anchor
                        let vertices = mesh.geometry.vertices, faces = mesh.geometry.faces
                        var uniforms = RAVEStageRoomUniforms(model: mesh.originFromAnchorTransform,
                                                             stride: UInt32(vertices.stride))
                        encoder.setVertexBuffer(vertices.buffer, offset: vertices.offset, index: 0)
                        encoder.setVertexBytes(&uniforms, length: MemoryLayout<RAVEStageRoomUniforms>.stride, index: 2)
                        encoder.drawIndexedPrimitives(type: .triangle, indexCount: faces.count * 3,
                                                      indexType: faces.bytesPerIndex == 2 ? .uint16 : .uint32,
                                                      indexBuffer: faces.buffer, indexBufferOffset: 0)
                    }
                }

                pipelines.bindFrame(encoder, viewProjection: viewProjection, frame: frameUniforms,
                                    environment: environment)
                for model in scene.models {
                    pipelines.encodeModel(model.draws, vertexBuffers: model.vertexBuffers, palette: model.palette,
                                          model: model.transform, trackingValue: areaValues[model.trackingArea] ?? 0,
                                          parts: .opaque, into: encoder)
                }
                if appearance == .wireframe, !room.isEmpty {
                    encoder.setRenderPipelineState(roomWirePipeline)
                    encoder.setDepthStencilState(pipelines.depthWrite)
                    encoder.setTriangleFillMode(.lines)
                    for mesh in room {
                        let vertices = mesh.anchor.geometry.vertices
                        var uniforms = RAVEStageRoomUniforms(model: mesh.anchor.originFromAnchorTransform,
                                                             stride: UInt32(vertices.stride))
                        encoder.setVertexBuffer(vertices.buffer, offset: vertices.offset, index: 0)
                        encoder.setVertexBytes(&uniforms, length: MemoryLayout<RAVEStageRoomUniforms>.stride, index: 2)
                        Self.drawWire(mesh.architecture, color: SIMD4(0, 1, 1, 1), encoder: encoder)
                        Self.drawWire(mesh.obstructions, color: SIMD4(1, 0.35, 0, 1), encoder: encoder)
                    }
                    encoder.setTriangleFillMode(.fill)
                }
                for model in scene.models {
                    pipelines.encodeModel(model.draws, vertexBuffers: model.vertexBuffers, palette: model.palette,
                                          model: model.transform, trackingValue: areaValues[model.trackingArea] ?? 0,
                                          parts: .transparent, into: encoder)
                }
                encoder.endEncoding()
            }
            drawable.encodePresent(commandBuffer: commands)
        }
        let viewCount = drawables.reduce(0) { $0 + $1.views.count }
        commands.addCompletedHandler { [weak self] buffer in
            guard let self else { return }
            self.inFlight.signal()
            let gpu = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            if gpu > 0 { self.lock.withLock { s in Self.keep(&s.gpuMs, gpu) } }
        }
        commands.commit()
        frame.endSubmission()
        slot = (slot + 1) % RAVEStageSkin.slots
        let cpu = (CACurrentMediaTime() - encodeStart + updateMs / 1000) * 1000
        let withUnderlay = underlaid != nil
        let quality = layer.configuration.isFoveationEnabled ? layer.renderQuality.rawValue : nil
        let eyeSize = drawables.first?.colorTextures.first.map { ($0.width, $0.height) }
        lock.withLock { s in
            s.frames += 1
            if anchor != nil { s.framesWithAnchor += 1 }
            if withUnderlay { s.framesWithUnderlay += 1 }
            Self.keep(&s.cpuMs, cpu)
            s.views = viewCount
            s.roomAppearance = appearance
            s.roomDrawn = drawRoom
            if let quality { s.renderQuality = quality }
            if let eyeSize {
                s.eyeTextureWidth = eyeSize.0
                s.eyeTextureHeight = eyeSize.1
            }
            s.latestHead = head
            s.worldTracking = "\(worldTracking.state)"
            s.sceneReconstruction = SceneReconstructionProvider.isSupported ? "\(sceneReconstruction.state)" : "unsupported"
            s.handTracking = HandTrackingProvider.isSupported ? "\(handTracking.state)" : "unsupported"
            if let provider = environmentLightLock.withLock({ $0 }) {
                s.environmentLight = "\(provider.state)"
            } else {
                s.environmentLight = envProviderState.withLock { $0 }
            }
            s.environmentLightMode = usingLiveEnv ? "live" : (lights.useLiveEnvironment ? "fallback" : "preset")
            s.envProbeUpdates = envProbeUpdates
            s.envCachedProbes = envLighting.cachedProbeCount
            s.envNearestProbeDistance = envLighting.nearestProbeDistance
            s.envVisibleProbes = envLighting.visibleProbeCount
            s.envProbes = envLighting.probeSummaries()
            s.envLitPoint = lightingPosition
            s.envIntensity = current.envIntensity
            s.envBlend = envLighting.probeBlend
            if let sample = envLighting.activeProbe {
                s.envTextureSize = sample.textureSize
                s.envMipCount = sample.mipCount
                s.envCameraScaleReference = sample.cameraScaleReference
                s.envMeanRadiance = sample.meanRadiance
                s.envPeakRadiance = sample.peakRadiance
                s.envDominantDir = envLighting.smoothedKeyDir
                s.envDominantColor = envLighting.smoothedKeyColor
                s.envWhiteBalanceGain = envLighting.smoothedWbGain
            }
        }
    }

    private static func drawWire(_ indices: IndexBuffer?, color: SIMD4<Float>, encoder: MTLRenderCommandEncoder) {
        guard let indices else { return }
        var color = color
        encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: indices.count, indexType: .uint32,
                                      indexBuffer: indices.buffer, indexBufferOffset: 0)
    }

    static func keep(_ list: inout [Double], _ value: Double) {
        list.append(value)
        if list.count > 300 { list.removeFirst(list.count - 300) }
    }
}

private extension Duration {
    var timeInterval: Double {
        let c = components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}

#endif
