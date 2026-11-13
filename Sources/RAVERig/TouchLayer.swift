import Foundation
import simd

/// Where a body can be touched, and what the wearer's hands are doing to it:
/// resting on a shoulder, pushing the chest, patting the head.
///
/// The body is a handful of capsules laid along its own bones (the spine,
/// the arms, the legs) and a sphere for the head, each as thick as a
/// fraction of the character's own torso, so a small character and a tall
/// one are touched where their bodies are. Each frame every hand is tested
/// against them; what a hand does while it is in contact becomes an `Event`
/// for the host to answer (a look, a line, a step), and a push also moves
/// the hips away for a moment, the way a body gives before it steps.
///
/// A hand holding the tail is the tail's (`TailLayer`); it touches nothing
/// else until it lets go.
public struct TouchLayer: Sendable {

    public enum Part: String, Sendable, Codable, CaseIterable {
        case head, torso, arm, leg
    }

    public enum Event: Sendable, Equatable {
        /// A hand came to rest on the body, slowly.
        case touched(hand: Int, part: Part)
        /// A hand moved into the body: `velocity` is how fast and which way,
        /// world m/s, relative to the body.
        case pushed(hand: Int, part: Part, velocity: SIMD3<Float>)
        /// A hand stroked the top of the head, back and forth.
        case patted(hand: Int)
        /// A hand that was touching the body left it.
        case released(hand: Int, part: Part)
    }

    /// One capsule along a bone, or a sphere when `a == b`.
    public struct Bone: Sendable, Equatable {
        public var a: Int
        public var b: Int
        public var part: Part
        /// Radius as a fraction of the torso's length (hips to neck).
        public var thickness: Float
        /// For the head: how far above joint `a` the sphere sits, in radii.
        public var lift: Float = 0
    }

    public let bones: [Bone]
    public var enabled = true
    /// m/s into the body, at natural size, that counts as a push rather
    /// than a touch.
    public var pushSpeed: Float = 0.35
    /// How far the hips move per m/s of a push, seconds (metres per m/s).
    public var pushGive: Float = 0.07
    /// The most a push moves the hips, metres at natural size.
    public var pushLimit: Float = 0.08
    /// Seconds a push takes to wear off.
    public var recoverTime: Float = 0.35
    /// Up and down travel, metres at natural size, a hand on top of the
    /// head has to stroke (with at least two turns) to count as a pat.
    public var patTravel: Float = 0.06
    /// Seconds between two push events from one hand.
    public var pushRepeat: Float = 0.4
    /// Seconds a hand may lift off and still be the same touch: a pat comes
    /// and goes, and a hand resting on a moving body loses it for a frame.
    public var liftGrace: Float = 0.35
    /// Touch-downs on top of the head within `patWindow` seconds that make a
    /// pat, for a hand that taps rather than strokes.
    public var patTaps = 2
    public var patWindow: Float = 1.5

    public private(set) var events: [Event] = []
    /// What each hand is touching, by hand id.
    public private(set) var contacts: [Int: Contact] = [:]
    /// Where the pushes leave the hips, world metres: added to whatever the
    /// tail does to them.
    public private(set) var shift: SIMD3<Float> = .zero
    /// The body's capsules last frame, world space: for a host to draw or test.
    public private(set) var capsules: [(part: Part, a: SIMD3<Float>, b: SIMD3<Float>, radius: Float)] = []

    public struct Contact: Sendable, Equatable {
        public var part: Part
        public var since: Float
        /// The point on the body nearest the hand, world.
        public var point: SIMD3<Float>
        /// Out of the body at that point.
        public var normal: SIMD3<Float>
        /// Time since the last push event from this hand.
        var sincePush: Float = 10
        /// Up and down travel on the head, and turns of direction.
        var patTravel: Float = 0
        var patTurns = 0
        var lastVertical: Float = 0
        var sincePat: Float = 10
        /// Seconds since the hand was last in contact; zero while it is.
        var lifted: Float = 0
        /// Touch-downs on top of the head, seconds ago.
        var taps: [Float] = []
    }

    private var lastHands: [Int: SIMD3<Float>] = [:]
    private var lastHips: SIMD3<Float>?
    private var handVelocity: [Int: SIMD3<Float>] = [:]

    /// - Parameters:
    ///   - spine: hips first, up to the chest.
    ///   - neck: the joint the head hangs from, if any.
    ///   - arms, legs: each from the shoulder or thigh down.
    public init(head: Int?, neck: Int?, spine: [Int], arms: [[Int]], legs: [[Int]]) {
        var bones: [Bone] = []
        let torso = spine + [neck].compactMap { $0 }
        for (a, b) in zip(torso, torso.dropFirst()) { bones.append(Bone(a: a, b: b, part: .torso, thickness: 0.26)) }
        if torso.count == 1 { bones.append(Bone(a: torso[0], b: torso[0], part: .torso, thickness: 0.3)) }
        if let head { bones.append(Bone(a: head, b: head, part: .head, thickness: 0.2, lift: 0.7)) }
        for arm in arms {
            for (a, b) in zip(arm, arm.dropFirst()) { bones.append(Bone(a: a, b: b, part: .arm, thickness: 0.09)) }
        }
        for leg in legs {
            for (a, b) in zip(leg, leg.dropFirst()) { bones.append(Bone(a: a, b: b, part: .leg, thickness: 0.13)) }
        }
        self.bones = bones
        torsoEnds = (spine.first, neck ?? spine.last)
    }

    private let torsoEnds: (Int?, Int?)

    public mutating func reset() {
        events = []
        contacts = [:]
        shift = .zero
        lastHands = [:]
        lastHips = nil
        handVelocity = [:]
    }

    /// One frame. `skip` names hands that are busy (holding the tail).
    mutating func update(model: [float4x4], modelToWorld: float4x4, hips: Int?, frame: BodyLayers.Frame,
                         skip: Set<Int>) {
        events = []
        let dt = min(max(frame.deltaTime, 0), 0.1)
        func world(_ i: Int) -> SIMD3<Float> { PoseSolver.translation(of: modelToWorld * model[i]) }
        let torsoLength: Float = {
            guard let a = torsoEnds.0, let b = torsoEnds.1, a < model.count, b < model.count else { return 0.5 }
            return max(simd_distance(world(a), world(b)), 0.05)
        }()
        let up = SIMD3<Float>(0, 1, 0)
        capsules = bones.compactMap { bone in
            guard bone.a < model.count, bone.b < model.count else { return nil }
            let radius = bone.thickness * torsoLength
            var a = world(bone.a), b = world(bone.b)
            if bone.lift != 0 { a += up * radius * bone.lift; b = a }
            return (bone.part, a, b, radius)
        }
        // The body's own travel, so walking up to a still hand is not a push.
        let hipsNow = hips.map(world)
        var bodyVelocity = SIMD3<Float>.zero
        if let hipsNow, let lastHips, dt > 1e-4 { bodyVelocity = (hipsNow - lastHips) / dt }
        if simd_length(bodyVelocity) > 5 { bodyVelocity = .zero }
        lastHips = hipsNow

        let size = max(frame.sizeScale, 1e-3)
        var seen = Set<Int>()
        for hand in frame.hands where enabled && !skip.contains(hand.id) {
            seen.insert(hand.id)
            // Hand velocity from its grip point, eased over a few frames.
            if let last = lastHands[hand.id], dt > 1e-4 {
                let raw = (hand.grip - last) / dt
                let eased = handVelocity[hand.id].map { $0 + (raw - $0) * min(1, dt / 0.04) } ?? raw
                handVelocity[hand.id] = simd_length(eased) < 6 ? eased : .zero
            }
            lastHands[hand.id] = hand.grip
            let handMoving = handVelocity[hand.id] ?? .zero
            let velocity = handMoving - bodyVelocity

            // The deepest contact any of this hand's spheres makes.
            var best: (depth: Float, part: Part, point: SIMD3<Float>, normal: SIMD3<Float>)?
            for sphere in hand.spheres {
                for capsule in capsules {
                    let point = Self.closest(on: capsule.a, capsule.b, to: sphere.center)
                    let offset = sphere.center - point
                    let distance = simd_length(offset)
                    let depth = capsule.radius + sphere.radius - distance
                    guard depth > 0, depth > (best?.depth ?? 0) else { continue }
                    let normal = distance > 1e-5 ? offset / distance : up
                    best = (depth, capsule.part, point + normal * capsule.radius, normal)
                }
            }
            guard let best else {
                if var contact = contacts[hand.id] {
                    // Lifted: the same touch for a moment, in case it comes
                    // straight back down.
                    contact.lifted += dt
                    contact.sincePat += dt
                    contact.taps = contact.taps.map { $0 + dt }
                    if contact.lifted > liftGrace {
                        contacts[hand.id] = nil
                        events.append(.released(hand: hand.id, part: contact.part))
                    } else {
                        contacts[hand.id] = contact
                    }
                }
                continue
            }
            // A push is the hand's doing: it has to be moving into the body
            // both in the room and relative to the body. A body walking into
            // a hand held still is touched, not pushed, and nor is one a hand
            // rests on while both walk.
            let into = min(-simd_dot(velocity, best.normal), -simd_dot(handMoving, best.normal))
            var contact = contacts[hand.id] ?? Contact(part: best.part, since: 0, point: best.point, normal: best.normal)
            let isNew = contacts[hand.id] == nil
            let cameBack = !isNew && contact.lifted > 0
            if !isNew && contact.part != best.part {
                // Slid from one part to another: the same touch, a new place.
                contact.part = best.part
            }
            contact.lifted = 0
            contact.since += dt
            contact.sincePush += dt
            contact.sincePat += dt
            contact.taps = contact.taps.map { $0 + dt }.filter { $0 <= patWindow }
            contact.point = best.point
            contact.normal = best.normal

            if into > pushSpeed * size && contact.sincePush >= pushRepeat {
                // Only the part of the push along the surface's normal moves
                // the body, and only across the floor: nobody is pushed into
                // the ground.
                var away = -best.normal * into
                away.y = 0
                events.append(.pushed(hand: hand.id, part: best.part, velocity: -best.normal * into))
                shift += away * pushGive
                contact.sincePush = 0
            } else if isNew {
                events.append(.touched(hand: hand.id, part: best.part))
            }

            // A pat: a hand on top of the head that taps it, or that stays
            // on it and goes up and down.
            if best.part == .head, best.normal.y > 0.4, isNew || cameBack {
                contact.taps.append(0)
                if contact.taps.count >= patTaps, contact.sincePat > 1 {
                    events.append(.patted(hand: hand.id))
                    contact.taps = []
                    contact.sincePat = 0
                }
            }
            if best.part == .head, best.normal.y > 0.4 {
                let vertical = velocity.y
                contact.patTravel += abs(vertical) * dt
                if vertical * contact.lastVertical < 0, abs(vertical) > 0.05 * size { contact.patTurns += 1 }
                if abs(vertical) > 0.05 * size { contact.lastVertical = vertical }
                if contact.patTravel >= patTravel * size, contact.patTurns >= 2, contact.sincePat > 1 {
                    events.append(.patted(hand: hand.id))
                    contact.patTravel = 0
                    contact.patTurns = 0
                    contact.sincePat = 0
                }
            } else {
                contact.patTravel = 0
                contact.patTurns = 0
            }
            contacts[hand.id] = contact
        }
        for id in contacts.keys where !seen.contains(id) {
            if let gone = contacts.removeValue(forKey: id) { events.append(.released(hand: id, part: gone.part)) }
            lastHands[id] = nil
            handVelocity[id] = nil
        }
        for id in lastHands.keys where !seen.contains(id) { lastHands[id] = nil; handVelocity[id] = nil }

        let limit = pushLimit * size
        let length = simd_length(shift)
        if length > limit { shift *= limit / length }
        shift *= max(0, 1 - dt / max(recoverTime, 1e-3))
    }

    static func closest(on a: SIMD3<Float>, _ b: SIMD3<Float>, to p: SIMD3<Float>) -> SIMD3<Float> {
        let ab = b - a
        let length = simd_length_squared(ab)
        guard length > 1e-10 else { return a }
        let t = min(max(simd_dot(p - a, ab) / length, 0), 1)
        return a + ab * t
    }
}
