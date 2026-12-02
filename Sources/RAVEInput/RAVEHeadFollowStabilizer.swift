/*
 RAVE Engine — damped head-follow stabilization for head-locked HUDs.

 A rigidly head-locked HUD shakes 1:1 with every micro-tremor, heartbeat and
 step. Easing a virtual head pose toward the live head pose softens jitter,
 while clamping its maximum angular and positional lag keeps the HUD inside the
 field of view during fast head turns.

 Extracted from Hypnos's Cinema HUD (`CinemaHUDFollow` + `HUDFraming`) so both
 RealityKit (`RAVEPanel`) and CompositorServices (`Longwave` PCVR HUD) share
 one framework-free implementation. Value types with no isolation and no
 frameworks beyond Foundation and `simd`, so `swift test` runs them on the Mac.
 */

import Foundation
import simd

/// A rigid 6-DoF head pose in world/stage space.
public struct RAVEHeadFollowPose: Sendable, Equatable {
    public var position: SIMD3<Float>
    public var rotation: simd_quatf

    public init(position: SIMD3<Float>, rotation: simd_quatf) {
        self.position = position
        self.rotation = rotation
    }

    public init(transform: simd_float4x4) {
        self.position = SIMD3(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
        self.rotation = simd_quatf(transform)
    }

    public static let identity = RAVEHeadFollowPose(
        position: .zero,
        rotation: simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
    )
}

/// Exponentially damped head-pose follower with bounded angular and positional lag.
public struct RAVEHeadFollowStabilizer: Sendable, Equatable {
    /// Asymmetric exponential time constants (seconds). Horizontal translation
    /// stays tighter than vertical bob and rotation.
    public var rotationTimeConstant: Float
    public var verticalTimeConstant: Float
    public var horizontalTimeConstant: Float

    /// Thresholds above which a head pose step is treated as a recenter or
    /// tracking jump rather than continuous motion.
    public var poseJumpDistance: Float
    public var poseJumpAngle: Float

    public private(set) var smoothedPose: RAVEHeadFollowPose?

    public init(
        rotationTimeConstant: Float = 0.15,
        verticalTimeConstant: Float = 0.20,
        horizontalTimeConstant: Float = 0.08,
        poseJumpDistance: Float = 0.75,
        poseJumpAngle: Float = .pi / 9
    ) {
        self.rotationTimeConstant = rotationTimeConstant
        self.verticalTimeConstant = verticalTimeConstant
        self.horizontalTimeConstant = horizontalTimeConstant
        self.poseJumpDistance = poseJumpDistance
        self.poseJumpAngle = poseJumpAngle
    }

    /// True when the delta between two consecutive samples exceeds normal head
    /// motion (recenter, tracking relocalization, or a long pause).
    public static func isPoseJump(
        from previous: RAVEHeadFollowPose,
        to current: RAVEHeadFollowPose,
        maxDistance: Float = 0.75,
        maxAngle: Float = .pi / 9
    ) -> Bool {
        simd_distance(previous.position, current.position) > maxDistance
            || abs(simd_dot(previous.rotation.vector, current.rotation.vector)) < cos(maxAngle / 2)
    }

    /// `smoothed` pulled back toward `target` until it is no more than `maxAngle` (radians) from it.
    public static func limit(_ smoothed: simd_quatf, toward target: simd_quatf, by maxAngle: Float) -> simd_quatf {
        guard maxAngle > 0 else { return target }
        let relative = target.inverse * smoothed
        let angle = 2 * atan2(simd_length(relative.imag), abs(relative.real))
        guard angle.isFinite, angle > maxAngle, angle > 1e-6 else { return smoothed }
        return simd_slerp(target, smoothed, maxAngle / angle)
    }

    /// `smoothed` pulled back toward `target` until it is no more than `maxDistance` (metres) from it.
    public static func limit(_ smoothed: SIMD3<Float>, near target: SIMD3<Float>, by maxDistance: Float) -> SIMD3<Float> {
        guard maxDistance > 0 else { return target }
        let delta = smoothed - target
        let length = simd_length(delta)
        guard length.isFinite, length > maxDistance, length > 1e-6 else { return smoothed }
        return target + delta * (maxDistance / length)
    }

    /// One exponential ease step from `pose` toward `target`, clamped to `(maxRotation, maxPosition)`.
    public func ease(
        _ pose: RAVEHeadFollowPose,
        toward target: RAVEHeadFollowPose,
        dt: Float,
        maxRotation: Float,
        maxPosition: Float
    ) -> RAVEHeadFollowPose {
        func blend(_ seconds: Float) -> Float {
            guard seconds > 0 else { return 1 }
            return 1 - expf(-max(dt, 0) / seconds)
        }
        let horizontal = blend(horizontalTimeConstant)
        let position = pose.position + (target.position - pose.position)
            * SIMD3(horizontal, blend(verticalTimeConstant), horizontal)
        let rotation = simd_slerp(pose.rotation, target.rotation, blend(rotationTimeConstant))
        return RAVEHeadFollowPose(
            position: Self.limit(position, near: target.position, by: maxPosition),
            rotation: Self.limit(rotation, toward: target.rotation, by: maxRotation)
        )
    }

    /// Advances the smoothed pose toward `target`.
    /// - Parameters:
    ///   - target: Current live head pose.
    ///   - dt: Frame interval in seconds (clamped internally to avoid overshoot).
    ///   - stabilization: `0` locks rigidly to `target`; `1` uses the full `(maxRotation, maxPosition)` lag budget.
    ///   - maxRotation: Maximum angular lag in radians at `stabilization == 1`.
    ///   - maxPosition: Maximum positional lag in metres at `stabilization == 1`.
    @discardableResult
    public mutating func step(
        toward target: RAVEHeadFollowPose,
        dt: Float,
        stabilization: Float,
        maxRotation: Float,
        maxPosition: Float
    ) -> RAVEHeadFollowPose {
        let scale = stabilization.isFinite ? min(1, max(0, stabilization)) : 0
        guard scale > 0 else {
            smoothedPose = target
            return target
        }
        guard let current = smoothedPose else {
            smoothedPose = target
            return target
        }
        if Self.isPoseJump(from: current, to: target, maxDistance: poseJumpDistance, maxAngle: poseJumpAngle) {
            smoothedPose = target
            return target
        }
        let clampedDt = dt.isFinite ? min(max(dt, 0), 0.1) : 0
        let next = ease(
            current,
            toward: target,
            dt: clampedDt,
            maxRotation: maxRotation * scale,
            maxPosition: maxPosition * scale
        )
        smoothedPose = next
        return next
    }

    /// Clears the smoothed state so the next `step` snaps to the live head pose.
    public mutating func reset() {
        smoothedPose = nil
    }
}
