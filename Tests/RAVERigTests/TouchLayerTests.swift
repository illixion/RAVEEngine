import Testing
import simd
@testable import RAVERig

/// A standing body made of a spine, a neck, a head and one arm, touched by a
/// one-sphere hand.
@Suite struct TouchLayerTests {

    static let joints: [(String, SIMD3<Float>)] = [
        ("Hips", [0, 1, 0]),
        ("Hips/Spine", [0, 0.25, 0]),
        ("Hips/Spine/Chest", [0, 0.25, 0]),
        ("Hips/Spine/Chest/Neck", [0, 0.15, 0]),
        ("Hips/Spine/Chest/Neck/Head", [0, 0.1, 0]),
        ("Hips/Spine/Chest/UpperArm", [0.2, 0.1, 0]),
        ("Hips/Spine/Chest/UpperArm/Forearm", [0, -0.3, 0]),
    ]
    static let names = joints.map(\.0)
    static let rest = joints.map { JointPose(translation: $0.1) }

    func layers() -> BodyLayers {
        BodyLayers(jointNames: Self.names, parents: PoseSolver.parents(fromPaths: Self.names), rest: Self.rest,
                   rig: BodyLayers.Rig(head: "Head", neck: ["Neck"], hips: "Hips", spine: ["Hips", "Spine", "Chest"],
                                       arms: [["UpperArm", "Forearm"]]))
    }

    func hand(at point: SIMD3<Float>) -> BodyLayers.Hand {
        BodyLayers.Hand(id: 1, spheres: [ChainDynamics.Sphere(center: point, radius: 0.04)], grip: point)
    }

    /// Runs frames with the hand at each point in turn; returns every event.
    func run(_ body: inout BodyLayers, _ points: [SIMD3<Float>?], dt: Float = 1 / 90) -> [TouchLayer.Event] {
        var events: [TouchLayer.Event] = []
        for point in points {
            var pose = Self.rest
            body.apply(to: &pose, frame: BodyLayers.Frame(modelToWorld: matrix_identity_float4x4, deltaTime: dt,
                                                           hands: point.map { [hand(at: $0)] } ?? []))
            events += body.touch?.events ?? []
        }
        return events
    }

    @Test func findsTheTorsoHeadAndArm() throws {
        let touch = try #require(layers().touch)
        #expect(Set(touch.bones.map(\.part)) == [.torso, .head, .arm])
    }

    @Test func aSlowHandRestsOnTheChest() {
        var body = layers()
        // From in front, 2 cm a second: well under a push.
        let path = (0..<90).map { i in SIMD3<Float>(0, 1.4, 0.3 - Float(i) * 0.02 / 90 * 8) }
        let events = run(&body, path)
        #expect(events.contains(.touched(hand: 1, part: .torso)))
        #expect(!events.contains { if case .pushed = $0 { true } else { false } })
    }

    @Test func aQuickHandPushesTheBodyBack() {
        var body = layers()
        // From in front at 1.5 m/s, into the chest.
        let path = (0..<30).map { i in SIMD3<Float>(0, 1.4, 0.35 - Float(i) * 1.5 / 90) }
        let events = run(&body, path)
        let push = events.compactMap { event -> SIMD3<Float>? in
            if case .pushed(_, .torso, let velocity) = event { velocity } else { nil }
        }.first
        #expect(push != nil)
        if let push { #expect(push.z < -0.5, "pushed backwards, away from the hand") }
        // The hips gave way backwards.
        #expect(body.bodyShift.z < -0.005)
        #expect(abs(body.bodyShift.y) < 1e-4, "never into the floor")
    }

    @Test func thePushWearsOff() {
        var body = layers()
        let path: [SIMD3<Float>?] = (0..<20).map { i in SIMD3<Float>(0, 1.4, 0.35 - Float(i) * 1.5 / 90) }
        _ = run(&body, path)
        let pushed = simd_length(body.bodyShift)
        _ = run(&body, Array(repeating: nil, count: 180))
        #expect(simd_length(body.bodyShift) < pushed * 0.05)
    }

    @Test func strokingTheTopOfTheHeadIsAPat() {
        var body = layers()
        // The head sphere sits ~0.07 m above the head joint (1.75 m): a hand
        // resting on top, going up and down 3 cm twice a second.
        let path = (0..<180).map { i -> SIMD3<Float>? in
            let t = Float(i) / 90
            return SIMD3(0, 1.75 + 0.07 + 0.1 + 0.015 * sin(t * 2 * .pi * 2), 0)
        }
        let events = run(&body, path)
        #expect(events.contains(.patted(hand: 1)))
    }

    @Test func tappingTheTopOfTheHeadIsAPatAndOnlyOneTouch() {
        var body = layers()
        // Down onto the head and off it again, twice a second: the hand
        // leaves the head between taps, as a real one does.
        let path = (0..<180).map { i -> SIMD3<Float>? in
            let t = Float(i) / 90
            return SIMD3(0, 1.75 + 0.09 + 0.13 + 0.04 + 0.02 * sin(t * 2 * .pi * 2), 0)
        }
        let events = run(&body, path)
        #expect(events.contains(.patted(hand: 1)))
        #expect(events.filter { $0 == .touched(hand: 1, part: .head) }.count == 1)
    }

    @Test func leavingTheBodyIsAReleaseAndAnArmIsAnArm() {
        var body = layers()
        var path: [SIMD3<Float>?] = Array(repeating: SIMD3(0.2, 1.4, 0.06), count: 10)
        path += Array(repeating: nil, count: 2)
        let events = run(&body, path)
        #expect(events.contains(.touched(hand: 1, part: .arm)))
        #expect(events.contains(.released(hand: 1, part: .arm)))
    }

    @Test func aBodyWalkingIntoAStillHandIsNotPushed() {
        var body = layers()
        var events: [TouchLayer.Event] = []
        // The body comes forward at 1 m/s onto a hand held still in front.
        for i in 0..<40 {
            var pose = Self.rest
            let z = Float(i) / 90
            let world = float4x4(SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, z, 1))
            body.apply(to: &pose, frame: BodyLayers.Frame(modelToWorld: world, deltaTime: 1 / 90,
                                                           hands: [hand(at: [0, 1.4, 0.3])]))
            events += body.touch?.events ?? []
        }
        #expect(!events.contains { if case .pushed = $0 { true } else { false } })
    }
}
