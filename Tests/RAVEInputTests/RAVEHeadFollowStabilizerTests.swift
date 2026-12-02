import Foundation
import RAVEInput
import simd
import Testing

@Suite("RAVEHeadFollowStabilizer")
struct RAVEHeadFollowStabilizerTests {
    @Test("Zero stabilization locks rigidly to live head")
    func zeroStabilizationLocksRigidly() {
        var stabilizer = RAVEHeadFollowStabilizer()
        let first = RAVEHeadFollowPose(
            position: SIMD3(0, 1.6, 0),
            rotation: simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
        )
        let moved = RAVEHeadFollowPose(
            position: SIMD3(0.05, 1.63, -0.02),
            rotation: simd_quatf(angle: 0.1, axis: SIMD3(0, 1, 0))
        )
        #expect(stabilizer.step(toward: first, dt: 1 / 90, stabilization: 0, maxRotation: 0.15, maxPosition: 0.12) == first)
        #expect(stabilizer.step(toward: moved, dt: 1 / 90, stabilization: 0, maxRotation: 0.15, maxPosition: 0.12) == moved)
    }

    @Test("Full stabilization damps small tremor and clamps fast turn within maxRotation")
    func fullStabilizationDampsAndClamps() {
        var stabilizer = RAVEHeadFollowStabilizer()
        let origin = RAVEHeadFollowPose.identity
        _ = stabilizer.step(toward: origin, dt: 1 / 90, stabilization: 1, maxRotation: 0.14, maxPosition: 0.12)

        // Small jitter (1 degree yaw) should move far less than 1 degree in a single 90 Hz frame.
        let jitterAngle: Float = 1 * .pi / 180
        let jitter = RAVEHeadFollowPose(
            position: SIMD3(0, 0.005, 0),
            rotation: simd_quatf(angle: jitterAngle, axis: SIMD3(0, 1, 0))
        )
        let damped = stabilizer.step(toward: jitter, dt: 1 / 90, stabilization: 1, maxRotation: 0.14, maxPosition: 0.12)
        let dampedAngle = 2 * atan2(simd_length(damped.rotation.imag), abs(damped.rotation.real))
        #expect(dampedAngle < jitterAngle * 0.25)
        #expect(damped.position.y < jitter.position.y * 0.25)

        // Larger turn (15 degrees, below the 20° jump threshold) is clamped to maxRotation (0.14 rad ≈ 8°).
        let fastTurn = RAVEHeadFollowPose(
            position: SIMD3(0.3, 0, 0),
            rotation: simd_quatf(angle: 15 * .pi / 180, axis: SIMD3(0, 1, 0))
        )
        let clamped = stabilizer.step(toward: fastTurn, dt: 1 / 90, stabilization: 1, maxRotation: 0.14, maxPosition: 0.12)
        let rel = fastTurn.rotation.inverse * clamped.rotation
        let lagAngle = 2 * atan2(simd_length(rel.imag), abs(rel.real))
        #expect(lagAngle <= 0.14 + 1e-4)
        #expect(simd_distance(clamped.position, fastTurn.position) <= 0.12 + 1e-4)
    }

    @Test("Pose jump snaps immediately instead of lagging across room")
    func poseJumpSnaps() {
        var stabilizer = RAVEHeadFollowStabilizer()
        _ = stabilizer.step(toward: .identity, dt: 1 / 90, stabilization: 1, maxRotation: 0.14, maxPosition: 0.12)
        let recentered = RAVEHeadFollowPose(
            position: SIMD3(0, 0, 0),
            rotation: simd_quatf(angle: .pi / 2, axis: SIMD3(0, 1, 0))
        )
        let out = stabilizer.step(toward: recentered, dt: 1 / 90, stabilization: 1, maxRotation: 0.14, maxPosition: 0.12)
        #expect(out == recentered)
    }
}
