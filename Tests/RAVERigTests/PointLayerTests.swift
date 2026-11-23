import Foundation
import Testing
import simd
@testable import RAVERig

/// An arm pointing, judged on the pose it leaves: the arm on the target's
/// side runs from the shoulder toward the target, the elbow nearly straight,
/// and letting go gives the clip's arm back.
@Suite struct PointLayerTests {
    // A body facing +z with arms hanging at its sides; +x is its left.
    static let joints: [(String, SIMD3<Float>)] = [
        ("Root", [0, 0, 0]),
        ("Root/Hips", [0, 0.95, 0]),
        ("Root/Hips/Chest", [0, 0.45, 0]),
        ("Root/Hips/Chest/Neck", [0, 0.1, 0]),
        ("Root/Hips/Chest/Neck/Head", [0, 0.1, 0]),
        ("Root/Hips/Chest/UpperArm_L", [0.18, 0.05, 0]),
        ("Root/Hips/Chest/UpperArm_L/Forearm_L", [0, -0.28, 0.02]),
        ("Root/Hips/Chest/UpperArm_L/Forearm_L/Hand_L", [0, -0.25, 0.06]),
        ("Root/Hips/Chest/UpperArm_R", [-0.18, 0.05, 0]),
        ("Root/Hips/Chest/UpperArm_R/Forearm_R", [0, -0.28, 0.02]),
        ("Root/Hips/Chest/UpperArm_R/Forearm_R/Hand_R", [0, -0.25, 0.06]),
    ]
    static let names = joints.map(\.0)
    static let parents = PoseSolver.parents(fromPaths: names)
    static let rest = joints.map { JointPose(translation: $0.1) }
    static let solver = PoseSolver(parents: parents)
    static let left = [5, 6, 7], right = [8, 9, 10]
    static let rig = BodyLayers.Rig(head: "Head", neck: ["Neck"], hips: "Hips", spine: ["Hips", "Chest"],
                                    arms: [["UpperArm_L", "Forearm_L", "Hand_L"], ["UpperArm_R", "Forearm_R", "Hand_R"]])

    private func layers() -> BodyLayers {
        var body = BodyLayers(jointNames: Self.names, parents: Self.parents, rest: Self.rest, rig: Self.rig)
        body.look = nil
        return body
    }

    private func run(_ body: inout BodyLayers, seconds: Float, pointAt: SIMD3<Float>?) -> [JointPose] {
        var pose = Self.rest
        let frame = BodyLayers.Frame(modelToWorld: matrix_identity_float4x4, deltaTime: 1 / 90, pointAt: pointAt)
        for _ in 0..<Int(seconds * 90) {
            pose = Self.rest
            body.apply(to: &pose, frame: frame)
        }
        return pose
    }

    private func positions(_ pose: [JointPose], _ arm: [Int]) -> [SIMD3<Float>] {
        let model = Self.solver.modelMatrices(of: pose)
        return arm.map { PoseSolver.translation(of: model[$0]) }
    }

    private func degrees(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        acos(simd_clamp(simd_dot(simd_normalize(a), simd_normalize(b)), -1, 1)) * 180 / .pi
    }

    @Test func theArmOnTheTargetsSideRunsTowardIt() {
        var body = layers()
        let target = SIMD3<Float>(3, 1.4, 4)
        let pose = run(&body, seconds: 1, pointAt: target)
        #expect(body.point?.side == 0)
        let p = positions(pose, Self.left)
        #expect(degrees(p[2] - p[0], target - p[0]) < 2)
        // The elbow is all but straight.
        #expect(degrees(p[1] - p[0], p[2] - p[1]) < 15)
        // The other arm is left as the clip had it.
        #expect(positions(pose, Self.right) == positions(Self.rest, Self.right))
    }

    @Test func anArmThatStartsAtTheClavicleStillPointsFromTheShoulder() {
        let names = ["Root", "Root/Hips", "Root/Hips/Chest", "Root/Hips/Chest/Clavicle_L",
                     "Root/Hips/Chest/Clavicle_L/UpperArm_L", "Root/Hips/Chest/Clavicle_L/UpperArm_L/Forearm_L",
                     "Root/Hips/Chest/Clavicle_L/UpperArm_L/Forearm_L/Hand_L"]
        let rest: [JointPose] = [[0, 0, 0], [0, 0.95, 0], [0, 0.45, 0], [0.05, 0.05, 0], [0.13, 0, 0],
                                 [0, -0.28, 0.02], [0, -0.25, 0.06]].map { JointPose(translation: $0) }
        let parents = PoseSolver.parents(fromPaths: names)
        var body = BodyLayers(jointNames: names, parents: parents, rest: rest,
                              rig: BodyLayers.Rig(arms: [["Clavicle_L", "UpperArm_L", "Forearm_L", "Hand_L"]]))
        #expect(body.point?.arms == [[4, 5, 6]])
        var pose = rest
        let target = SIMD3<Float>(2, 1.5, 3)
        for _ in 0..<90 {
            pose = rest
            body.apply(to: &pose, frame: .init(modelToWorld: matrix_identity_float4x4, deltaTime: 1 / 90, pointAt: target))
        }
        let model = PoseSolver(parents: parents).modelMatrices(of: pose)
        let shoulder = PoseSolver.translation(of: model[4]), hand = PoseSolver.translation(of: model[6])
        #expect(degrees(hand - shoulder, target - shoulder) < 2)
        // The clavicle is the clip's.
        #expect(pose[3] == rest[3])
    }

    @Test func aTargetOnTheRightRaisesTheRightArm() {
        var body = layers()
        _ = run(&body, seconds: 1, pointAt: [-2, 1, 1])
        #expect(body.point?.side == 1)
    }

    @Test func aTargetOverheadIsHeldToWhatAShoulderDoes() {
        var body = layers()
        let pose = run(&body, seconds: 1, pointAt: [0.3, 20, 0.5])
        let p = positions(pose, Self.left)
        let elevation = asin(simd_normalize(p[2] - p[0]).y) * 180 / .pi
        #expect(elevation < 66 && elevation > 60)
    }

    @Test func itEasesInAndLettingGoGivesTheArmBack() {
        var body = layers()
        let target = SIMD3<Float>(3, 1.4, 4)
        _ = run(&body, seconds: 0.1, pointAt: target)
        #expect(body.point!.weight > 0.2 && body.point!.weight < 0.4)
        _ = run(&body, seconds: 1, pointAt: target)
        let down = run(&body, seconds: 1, pointAt: nil)
        #expect(!body.point!.pointing && body.point?.side == nil)
        #expect(down == Self.rest)
    }
}
