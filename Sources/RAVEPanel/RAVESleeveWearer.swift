#if os(visionOS)
import ARKit
import QuartzCore
import RAVEInput
import RealityKit
import SwiftUI
import simd

// The host half of wearing a sleeve on a Vision Pro, which every RealityKit
// app repeated: read the worn arm and the other hand from ARKit's anchors,
// drop the readings that could not be true, steady the sleeve by degrees, hang
// the tiles off the system's anchor for the wrist joint, and run the frame.
// It came out of spatial-ai-character's `StreamSleeve` (worn 2026-11-12) when
// Hypnos and Longwave needed the same block; what an app keeps is its layout,
// its tile states, what a press does and when the sleeve may show.
//
// The rules stay RAVESleeve's (`RAVESleeveArmGate`, `RAVESleeveSteadier`,
// `RAVESleeve`); this only applies them in the order the headset settled.

/// A sleeve worn on a tracked forearm: `RAVESleeveHost` plus the arm's gate,
/// the steadier and the wrist anchor. Call `update` once a frame.
@MainActor
public final class RAVESleeveWearer {
    public struct Tuning: Sendable {
        /// The follower's filters with no steadying, as worn, and their speed
        /// gains at full calm (`RAVESleeveWornFilters`, shared with
        /// RAVEHolo's `RAVEHoloSleeveHost`).
        public var position = RAVESleeveWornFilters().position
        public var direction = RAVESleeveWornFilters().direction
        public var positionCalmGain = RAVESleeveWornFilters().positionCalmGain
        public var directionCalmGain = RAVESleeveWornFilters().directionCalmGain
        /// Hang the tiles off RealityKit's anchor for the wrist joint
        /// (`RAVESleevePanels.anchor(to:)`); off, they are posed in the world.
        public var anchorsToWrist = true
        /// RealityKit's frame for the `forearmWrist` joint against ARKit's:
        /// half a turn about x on a left arm (found by trying, 2026-11-12).
        /// A right arm is unchecked and uses the same.
        public var anchorTurn = simd_float4x4(simd_quatf(angle: .pi, axis: [1, 0, 0]))

        public init() {}
    }

    /// Where the arm came from on the last frame.
    public enum Source: String, Sendable { case none, tracked, simulated }

    public let host: RAVESleeveHost
    public var tuning = Tuning()
    /// Drops readings of the arm that could not be true.
    public var gate = RAVESleeveArmGate()
    /// Steadies the sleeve by degrees as the other hand nears and at rest.
    public var steadier = RAVESleeveSteadier()

    /// A face of the sleeve is showing.
    public private(set) var isVisible = false
    public private(set) var source = Source.none
    /// The arm as ARKit gave it and as the sleeve used it (after the gate),
    /// and the pressing fingertip: for a wireframe or a probe.
    public private(set) var rawArm: RAVESleeveArm?
    public private(set) var arm: RAVESleeveArm?
    public private(set) var fingertip: SIMD3<Float>?

    public var root: Entity { host.root }
    public var sleeve: RAVESleeve {
        get { host.sleeve }
        set { host.sleeve = newValue }
    }
    public var snapshot: RAVESleeveSnapshot? { host.snapshot }

    public init(host: RAVESleeveHost) { self.host = host }

    public convenience init(layout: RAVESleeveLayout, metrics: RAVESleeveMetrics = RAVESleeveMetrics(),
                            tile: ((RAVESleeveTileModel) -> AnyView)? = nil,
                            radial: ((RAVESleeveRadialModel) -> AnyView)? = nil) {
        self.init(host: RAVESleeveHost(layout: layout, metrics: metrics, tile: tile, radial: radial))
    }

    /// One frame from ARKit's hands. `worn` is the arm the sleeve is on and
    /// `other` the hand that presses it (either may be nil or untracked);
    /// `head` is the eye point. Returns what the wearer did.
    @discardableResult
    public func update(worn: HandAnchor?, other: HandAnchor?, head: SIMD3<Float>,
                       now: TimeInterval = CACurrentMediaTime(), showAllowed: Bool = true) -> [RAVESleeveEvent] {
        let raw = worn.flatMap { RAVESleeveArm($0) }
        let used = raw.map { gate.filter($0, now: now) }
        var joint: simd_float4x4?
        if used != nil, tuning.anchorsToWrist {
            joint = worn.flatMap { RAVESleeveArm.wristJointTransform($0) }
        }
        var otherHand: [SIMD3<Float>] = []
        if let other, other.isTracked, let sample = RAVEHandSample(other) {
            otherHand = [sample.wrist, sample.thumbTip, sample.index.tip, sample.middle.tip, sample.little.tip]
        }
        source = used == nil ? .none : .tracked
        return run(raw: raw, used: used, joint: joint, fingertip: other.flatMap { RAVESleeveArm.fingertip($0) },
                   otherHand: otherHand, head: head, now: now, showAllowed: showAllowed)
    }

    /// One frame from an arm the app made itself (the simulator has no
    /// hands; see `simulatedArm`). Posed in the world, never on the anchor.
    @discardableResult
    public func update(simulated arm: RAVESleeveArm, head: SIMD3<Float>, fingertip: SIMD3<Float>? = nil,
                       now: TimeInterval = CACurrentMediaTime(), showAllowed: Bool = true) -> [RAVESleeveEvent] {
        source = .simulated
        return run(raw: arm, used: arm, joint: nil, fingertip: fingertip, otherHand: [], head: head, now: now,
                   showAllowed: showAllowed)
    }

    private func run(raw: RAVESleeveArm?, used: RAVESleeveArm?, joint: simd_float4x4?, fingertip: SIMD3<Float>?,
                     otherHand: [SIMD3<Float>], head: SIMD3<Float>, now: TimeInterval,
                     showAllowed: Bool) -> [RAVESleeveEvent] {
        rawArm = raw
        arm = used
        self.fingertip = fingertip
        // ARKit's arm shakes at the source, most with the other hand over
        // the forearm. Steadied by degrees, never snapped (the owner's call).
        steadier.update(frame: host.snapshot?.isVisible == true ? host.snapshot?.frame : nil,
                        otherHand: otherHand, wrist: raw?.wrist, now: now)
        host.sleeve.follower.position = steadier.tuned(tuning.position, calmGain: tuning.positionCalmGain)
        host.sleeve.follower.direction = steadier.tuned(tuning.direction, calmGain: tuning.directionCalmGain)
        // Well steadied, the tiles are posed in the room: the anchor carries
        // the system's own reading of the shaking joint.
        let anchorFrame = steadier.isOffAnchor ? nil : joint.map { $0 * tuning.anchorTurn }
        let events = host.update(arm: used, head: head, fingertip: fingertip, now: now, showAllowed: showAllowed,
                                 anchorFrame: anchorFrame, motionArm: raw)
        isVisible = host.snapshot?.isVisible ?? false
        return events
    }

    private var remoteReleases: [String: Task<Void, Never>] = [:]

    /// The space closed or the sleeve was switched off: nothing carries
    /// over to the next time it is worn.
    public func release() {
        for task in remoteReleases.values { task.cancel() }
        remoteReleases.removeAll()
        host.resetTracking()
        steadier.reset()
        gate.reset()
        isVisible = false
        source = .none
        rawArm = nil
        arm = nil
        fingertip = nil
    }

    /// Presses a tile as a pinch would, held for `seconds`: for a debug
    /// server or a script.
    public func press(_ tile: String, seconds: Double = 0.05) {
        guard remoteReleases[tile] == nil else { return }
        host.sleeve.pressBegan(tile, now: CACurrentMediaTime(), source: .remote)
        guard host.sleeve.isPressed(tile, by: .remote) else { return }
        remoteReleases[tile] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            host.sleeve.pressEnded(tile, now: CACurrentMediaTime(), source: .remote)
            remoteReleases[tile] = nil
        }
    }

    /// A made-up forearm for the simulator: held across the body below the
    /// eyes, its outer face turned `angle` (radians) from them, so 0 shows
    /// the outer face and π the inner.
    public static func simulatedArm(head: SIMD3<Float>, forward: SIMD3<Float>, side: RAVESleeveSide,
                                    angle: Float) -> RAVESleeveArm {
        var flat = SIMD3<Float>(forward.x, 0, forward.z)
        flat = simd_length(flat) > 1e-4 ? simd_normalize(flat) : SIMD3(0, 0, -1)
        let right = simd_normalize(simd_cross(flat, SIMD3(0, 1, 0)))
        // A left arm across the body has its hand to the right and its elbow to the left.
        let along = side == .left ? -right : right
        let wrist = head + flat * 0.35 + SIMD3(0, -0.3, 0) - along * 0.1
        let middle = wrist + along * 0.1
        var toHead = head - middle
        toHead = simd_normalize(toHead - along * simd_dot(toHead, along))
        let back = simd_quatf(angle: angle, axis: along).act(toHead)
        return RAVESleeveArm(side: side, wrist: wrist, elbow: wrist + along * 0.26,
                             palm: RAVEPalmPose(position: wrist - along * 0.05, palmNormalOut: -back,
                                                fingersDirection: -along))
    }

    /// What the sleeve is doing, for a debug endpoint: where the arm comes
    /// from, how steadied it is, and each tile's state. No pixels.
    public func status() -> [String: Any] {
        var out: [String: Any] = ["visible": isVisible, "source": source.rawValue,
                                  "calm": (Double(steadier.calm) * 100).rounded() / 100,
                                  "offAnchor": steadier.isOffAnchor, "droppedReadings": gate.dropped,
                                  "anchoredToWrist": host.panels.anchoredSide?.rawValue ?? "no",
                                  "laidOutTiles": host.panels.laidOutTileCount,
                                  "openDocks": host.sleeve.openDocks]
        guard let snapshot = host.snapshot else { return out }
        out["tracked"] = snapshot.isTracked
        out["outerOpacity"] = (Double(snapshot.outerOpacity) * 100).rounded() / 100
        out["innerOpacity"] = (Double(snapshot.innerOpacity) * 100).rounded() / 100
        if let frame = snapshot.frame {
            out["side"] = frame.side.rawValue
            out["elbowEstimated"] = frame.isEstimated
            out["forearmLengthCM"] = (Double(frame.length) * 1000).rounded() / 10
        }
        out["tiles"] = snapshot.tiles.map { tile -> [String: Any] in
            let p = tile.transform.columns.3
            return ["id": tile.tile.id, "face": tile.face.rawValue, "pressed": tile.isPressed,
                    "disabled": tile.state.disabled, "on": tile.state.isOn,
                    "fraction": (Double(tile.state.fraction) * 1000).rounded() / 1000,
                    "text": tile.state.text ?? tile.tile.label ?? "",
                    "position": [p.x, p.y, p.z].map { (Double($0) * 1000).rounded() / 1000 }]
        }
        return out
    }
}

/// Both hands from a running `HandTrackingProvider`, for a sleeve: the
/// anchors predicted for a moment ahead (what is drawn on a hand trails the
/// delivered ones), falling back to the last delivered anchor for a hand the
/// prediction lacks.
///
/// For an app whose own ARKit session has the provider and nothing else
/// reading it. One that already receives `anchorUpdates` (Longwave's bridge)
/// keeps its own cache and predicts from the provider itself.
@MainActor
public final class RAVESleeveHandFeed {
    public let provider: HandTrackingProvider
    /// A delivered anchor older than this is not a hand any more.
    public var staleAfter: TimeInterval = 0.1

    private var task: Task<Void, Never>?
    private var left: (anchor: HandAnchor, at: TimeInterval)?
    private var right: (anchor: HandAnchor, at: TimeInterval)?

    public init(provider: HandTrackingProvider = HandTrackingProvider()) { self.provider = provider }

    /// Start keeping the delivered anchors. Call once the session runs the
    /// provider; again after `stop` needs a new feed (a provider runs once).
    public func start() {
        guard task == nil else { return }
        let provider = self.provider
        task = Task { @MainActor [weak self] in
            for await update in provider.anchorUpdates {
                guard let self, !Task.isCancelled else { return }
                let entry = (update.anchor, CACurrentMediaTime())
                if update.anchor.chirality == .left { self.left = entry } else { self.right = entry }
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
        left = nil
        right = nil
    }

    /// Nil while hand tracking is not running.
    public func anchors(lookahead: TimeInterval = 0.02) -> (left: HandAnchor?, right: HandAnchor?)? {
        guard provider.state == .running else { return nil }
        let now = CACurrentMediaTime()
        let predicted = provider.handAnchors(at: now + lookahead)
        func fresh(_ entry: (anchor: HandAnchor, at: TimeInterval)?) -> HandAnchor? {
            entry.flatMap { now - $0.at <= staleAfter ? $0.anchor : nil }
        }
        return (predicted.leftHand ?? fresh(left), predicted.rightHand ?? fresh(right))
    }
}
#endif
