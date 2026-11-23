import Foundation
import simd

/// An arm raised to point at something, on a pose.
///
/// The arm on the target's side is used: the forearm is straightened along
/// the upper arm (all but a little, so the elbow keeps a natural bend), then
/// the upper arm turns so the arm runs from the shoulder toward the target.
/// It eases in and out, and a target far above or below is held to what a
/// shoulder does rather than chased.
///
/// Pure arithmetic over a pose, like `LookLayer`: a host says where to point
/// (`BodyLayers.Frame.pointAt`) and for how long; whether a character points
/// at all, and at what, is the host's.
public struct PointLayer: Sendable {
    /// Off eases the arm back to the pose it is given.
    public var enabled = true
    /// Seconds to raise the arm, or let it down.
    public var fadeTime: Float = 0.35
    /// How much of the elbow's bend is taken out, 0...1.
    public var straighten: Float = 0.85
    /// The highest and lowest the arm points, radians from level.
    public var maxElevation: Float = 65 * .pi / 180
    public var minElevation: Float = -50 * .pi / 180
    /// How much the layer owns the arm right now, 0...1.
    public private(set) var weight: Float = 0
    /// Which arm points: an index into `arms`, kept until the arm is down.
    public private(set) var side: Int?
    /// Whether an arm was raised on the last frame.
    public var pointing: Bool { weight > 0.001 }

    /// Each arm as upper arm, forearm, hand: the last three joints of the
    /// rig's arm, which may start at a clavicle.
    public let arms: [[Int]]
    let up: SIMD3<Float>

    init?(arms: [[Int]], up: SIMD3<Float>) {
        let usable = arms.filter { $0.count >= 3 }.map { Array($0.suffix(3)) }
        guard !usable.isEmpty else { return nil }
        self.arms = usable
        self.up = simd_normalize(up)
    }

    public mutating func reset() {
        weight = 0
        side = nil
    }

    mutating func apply(to pose: inout [JointPose], solver: PoseSolver, modelToWorld: float4x4,
                        target: SIMD3<Float>?, deltaTime: Float) {
        let dt = min(max(deltaTime, 0), 0.1)
        let rate = dt / max(fadeTime, 1e-3)
        let wanted = enabled ? target : nil
        weight += min(max((wanted == nil ? 0 : 1) - weight, -rate), rate)
        // The last target is held while the arm comes down, so it lowers
        // from where it pointed rather than snapping to rest.
        if let wanted { lastTarget = wanted }
        guard weight > 0.001, let goal = lastTarget else {
            side = nil
            return
        }
        var model = solver.modelMatrices(of: pose)
        let targetModel = Self.point(modelToWorld.inverse, goal)
        if side == nil { side = nearestArm(to: targetModel, model: model) }
        guard let side else { return }
        let arm = arms[side]
        let (shoulder, elbow, wrist) = (arm[0], arm[1], arm[2])
        let eased = weight * weight * (3 - 2 * weight)
        let identity = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))

        // Straighten the elbow: turn the forearm toward the upper arm's line.
        let s = PoseSolver.translation(of: model[shoulder])
        let e = PoseSolver.translation(of: model[elbow])
        let w = PoseSolver.translation(of: model[wrist])
        if simd_length(e - s) > 1e-5, simd_length(w - e) > 1e-5 {
            let full = PoseSolver.rotation(from: simd_normalize(w - e), to: simd_normalize(e - s))
            let part = simd_slerp(identity, full, eased * min(max(straighten, 0), 1))
            Self.rotate(&pose, joint: elbow, by: part, model: model, solver: solver)
            model = solver.modelMatrices(of: pose)
        }

        // Aim the arm, shoulder to wrist, at the target, within what a shoulder does.
        let s2 = PoseSolver.translation(of: model[shoulder])
        let w2 = PoseSolver.translation(of: model[wrist])
        guard simd_length(w2 - s2) > 1e-5, let direction = clamped(targetModel - s2) else { return }
        let full = PoseSolver.rotation(from: simd_normalize(w2 - s2), to: direction)
        Self.rotate(&pose, joint: shoulder, by: simd_slerp(identity, full, eased), model: model, solver: solver)
    }

    private var lastTarget: SIMD3<Float>?

    /// The arm whose shoulder is on the target's side.
    private func nearestArm(to target: SIMD3<Float>, model: [float4x4]) -> Int? {
        guard arms.count > 1 else { return 0 }
        let shoulders = arms.map { PoseSolver.translation(of: model[$0[0]]) }
        let middle = shoulders.reduce(.zero, +) / Float(shoulders.count)
        return shoulders.indices.max { a, b in
            simd_dot(target - middle, shoulders[a] - middle) < simd_dot(target - middle, shoulders[b] - middle)
        }
    }

    /// `offset` as a unit direction, its elevation held within the limits.
    private func clamped(_ offset: SIMD3<Float>) -> SIMD3<Float>? {
        guard simd_length(offset) > 1e-5 else { return nil }
        let d = simd_normalize(offset)
        let rise = simd_dot(d, up)
        let flat = d - rise * up
        let elevation = asin(min(max(rise, -1), 1))
        let held = min(max(elevation, minElevation), maxElevation)
        guard held != elevation, simd_length(flat) > 1e-4 else { return d }
        return simd_normalize(simd_normalize(flat) * cos(held) + up * sin(held))
    }

    /// Turns `joint` by `delta`, given in model space, carrying what hangs from it.
    static func rotate(_ pose: inout [JointPose], joint: Int, by delta: simd_quatf, model: [float4x4],
                       solver: PoseSolver) {
        let identity = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
        let parent = solver.parents[joint].flatMap { $0 >= 0 && $0 < model.count ? PoseSolver.rotation(of: model[$0]) : nil }
            ?? identity
        let own = PoseSolver.rotation(of: model[joint])
        pose[joint].rotation = simd_normalize(parent.inverse * delta * own)
    }

    static func point(_ m: float4x4, _ p: SIMD3<Float>) -> SIMD3<Float> {
        let v = m * SIMD4<Float>(p, 1)
        return SIMD3(v.x, v.y, v.z) / (abs(v.w) > 1e-6 ? v.w : 1)
    }
}
