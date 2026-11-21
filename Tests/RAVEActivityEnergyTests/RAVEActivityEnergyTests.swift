import Foundation
import Testing
import simd
@testable import RAVEActivityEnergy

private let t0: TimeInterval = 800_000_000
private let standingEye: Float = 1.65
private let seatedEye: Float = 1.20

/// Small deterministic noise, so jitter tests are repeatable.
private struct Jitter {
    var state: UInt64 = 0x9E3779B97F4A7C15
    mutating func next(_ amplitude: Float) -> SIMD3<Float> {
        func unit() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(state >> 40) / Float(1 << 24) * 2 - 1
        }
        return SIMD3(unit(), unit(), unit()) * amplitude
    }
}

/// Runs `motion` at `rate` Hz for `duration` seconds; motion returns nil to drop a frame.
private func simulate(_ estimator: inout RAVEActivityEnergyEstimator,
                      from start: TimeInterval = 0, duration: TimeInterval, rate: Double = 90,
                      motion: (TimeInterval) -> RAVEActivityMotionSample?) {
    let frames = Int((duration * rate).rounded())
    for n in 0...frames {
        let t = start + Double(n) / rate
        if let sample = motion(t) { estimator.add(sample) }
    }
}

private func still(eye: Float, jitter: Bool = true) -> (TimeInterval) -> RAVEActivityMotionSample {
    var noise = Jitter()
    return { t in
        let head = SIMD3<Float>(0, eye, 0) + (jitter ? noise.next(0.0008) : .zero)
        let left = SIMD3<Float>(-0.2, eye - 0.5, -0.2) + (jitter ? noise.next(0.003) : .zero)
        let right = SIMD3<Float>(0.2, eye - 0.5, -0.2) + (jitter ? noise.next(0.003) : .zero)
        return RAVEActivityMotionSample(time: t0 + t, head: head, leftHand: left, rightHand: right)
    }
}

/// Alternating punches at 2 Hz (each hand 0.4 m out and back), a light weave and bob.
private func boxing(_ t: TimeInterval) -> RAVEActivityMotionSample {
    let w = 2 * Double.pi * 2 * t
    let head = SIMD3<Float>(Float(0.05 * sin(2 * .pi * t)), standingEye + Float(0.015 * sin(w)), 0)
    let left = head + SIMD3<Float>(-0.2, -0.3, Float(-0.25 - 0.2 * sin(w)))
    let right = head + SIMD3<Float>(0.2, -0.3, Float(-0.25 + 0.2 * sin(w)))
    return RAVEActivityMotionSample(time: t0 + t, head: head, leftHand: left, rightHand: right)
}

/// Squats: the head drops 0.4 m and rises again every 3 s, hands held in front.
private func squats(_ t: TimeInterval) -> RAVEActivityMotionSample {
    let drop = Float(0.2 * (1 - cos(2 * .pi * t / 3)))
    let head = SIMD3<Float>(0, standingEye - drop, 0)
    return RAVEActivityMotionSample(time: t0 + t, head: head,
                                    leftHand: head + SIMD3(-0.2, -0.3, -0.3),
                                    rightHand: head + SIMD3(0.2, -0.3, -0.3))
}

/// Walking in place: a 5 cm head bob per step at 2 steps/s, arms swinging gently.
private func walkingInPlace(_ t: TimeInterval) -> RAVEActivityMotionSample {
    let bob = Float(0.025 * sin(2 * .pi * 2 * t))
    let swing = Float(0.1 * sin(2 * .pi * t))
    let head = SIMD3<Float>(0, standingEye + bob, 0)
    return RAVEActivityMotionSample(time: t0 + t, head: head,
                                    leftHand: head + SIMD3(-0.2, -0.7, swing),
                                    rightHand: head + SIMD3(0.2, -0.7, -swing))
}

@Suite struct RAVEActivityEnergyTests {

    @Test func stillSeatedIsAboutRestingPlay() {
        var e = RAVEActivityEnergyEstimator()
        simulate(&e, duration: 600, motion: still(eye: seatedEye))
        let s = e.finish()
        #expect(e.posture == .seated)
        #expect(abs(e.currentMET - 1.3) < 0.05)
        #expect(abs(s.averageMET - 1.3) < 0.05)
        // 0.3 MET over resting × 75 kg × 1/6 h ≈ 3.75 kcal: near zero.
        #expect(s.activeKilocalories < 4.5)
        #expect(s.seatedDuration > 590)
    }

    @Test func stillStandingIsLow() {
        var e = RAVEActivityEnergyEstimator()
        simulate(&e, duration: 120, motion: still(eye: standingEye))
        #expect(e.posture == .standing)
        #expect(e.currentMET < 1.7)
        #expect(e.features!.headSpeed == 0)
        #expect(e.features!.leftHandSpeed == 0)
    }

    @Test func boxingIsVigorous() {
        var e = RAVEActivityEnergyEstimator()
        simulate(&e, duration: 120, motion: boxing)
        let f = e.features!
        #expect(f.leftHandSpeed > 1.3 && f.rightHandSpeed > 1.3)
        #expect(e.currentMET > 5.5 && e.currentMET <= 10)
        #expect(e.summary.peakMET <= 10)
    }

    @Test func squatsRegisterVerticalWork() {
        var e = RAVEActivityEnergyEstimator()
        simulate(&e, duration: 60, motion: squats)
        #expect(e.features!.verticalAscentRate > 0.1)
        #expect(e.posture == .standing)  // the dwell keeps a squat from reading as sitting
        #expect(e.currentMET > 3.5)
    }

    @Test func walkingInPlaceIsModerate() {
        var e = RAVEActivityEnergyEstimator()
        simulate(&e, duration: 60, motion: walkingInPlace)
        #expect(e.features!.verticalAscentRate > 0.03)
        #expect(e.currentMET > 2.5 && e.currentMET < 6)
    }

    @Test func roomScaleWalkingDoesNotCountAsArmWork() {
        var e = RAVEActivityEnergyEstimator()
        // Walk 1 m/s back and forth, hands carried with the body.
        simulate(&e, duration: 60) { t in
            let x = Float(2 * abs((t / 4).truncatingRemainder(dividingBy: 2) - 1))
            let head = SIMD3<Float>(x * 2, standingEye, 0)
            return RAVEActivityMotionSample(time: t0 + t, head: head,
                                            leftHand: head + SIMD3(-0.2, -0.7, 0),
                                            rightHand: head + SIMD3(0.2, -0.7, 0))
        }
        let f = e.features!
        #expect(f.leftHandSpeed < 0.05 && f.rightHandSpeed < 0.05)
        #expect(f.headSpeed > 0.8)
    }

    @Test func recentreJumpProducesNoEnergy() {
        var baseline = RAVEActivityEnergyEstimator()
        simulate(&baseline, duration: 60, motion: still(eye: standingEye, jitter: false))

        var e = RAVEActivityEnergyEstimator()
        let base = still(eye: standingEye, jitter: false)
        simulate(&e, duration: 60) { t in
            var s = base(t)
            if t >= 30 {  // recentred: everything shifts 5 m sideways and 3 m back
                let shift = SIMD3<Float>(5, 0, 3)
                s.head += shift
                s.leftHand = s.leftHand.map { $0 + shift }
                s.rightHand = s.rightHand.map { $0 + shift }
            }
            return s
        }
        #expect(abs(e.activeKilocalories - baseline.activeKilocalories) < 1e-9)
    }

    @Test func handTrackingDropoutsProduceNoEnergy() {
        var baseline = RAVEActivityEnergyEstimator()
        simulate(&baseline, duration: 60, motion: still(eye: standingEye, jitter: false))

        var e = RAVEActivityEnergyEstimator()
        let base = still(eye: standingEye, jitter: false)
        var flip = false
        simulate(&e, duration: 60) { t in
            var s = base(t)
            let phase = t.truncatingRemainder(dividingBy: 2)
            if phase > 1.5 {
                s.leftHand = nil; s.rightHand = nil
                flip = true
            } else if flip {
                flip = false
            }
            // Each re-acquire lands somewhere new, as a swapped or misplaced hand would.
            if let l = s.leftHand { s.leftHand = l + SIMD3(0, 0, Float(Int(t / 2) % 2) * 0.3) }
            return s
        }
        #expect(abs(e.activeKilocalories - baseline.activeKilocalories) < 1e-9)
    }

    @Test func headDropoutPausesAccrual() {
        var e = RAVEActivityEnergyEstimator()
        simulate(&e, duration: 10, motion: boxing)
        let before = e.activeKilocalories
        let activeBefore = e.summary.activeDuration
        // Tracking lost for 20 s; the head comes back 3 m away.
        var s = boxing(30)
        s.head += SIMD3(3, 0, 0)
        e.add(s)
        #expect(e.activeKilocalories == before)
        #expect(e.summary.activeDuration == activeBefore)
        #expect(e.completedIntervals.count == 1)  // the gap closed the open interval
    }

    @Test func kcalScalesLinearlyWithMassAndDuration() {
        var light = RAVEActivityEnergyEstimator(bodyMassKilograms: 60)
        var heavy = RAVEActivityEnergyEstimator(bodyMassKilograms: 90)
        simulate(&light, duration: 120, motion: boxing)
        simulate(&heavy, duration: 120, motion: boxing)
        #expect(abs(heavy.activeKilocalories / light.activeKilocalories - 1.5) < 1e-9)

        var short = RAVEActivityEnergyEstimator()
        var long = RAVEActivityEnergyEstimator()
        simulate(&short, duration: 120, motion: boxing)
        simulate(&long, duration: 240, motion: boxing)
        #expect(abs(long.activeKilocalories / short.activeKilocalories - 2) < 0.05)
    }

    @Test func formulaIsMETMinusOneTimesMassTimesHours() {
        let c = RAVEActivityEnergyConfiguration()
        #expect(abs(c.activeKilocalories(met: 7, bodyMassKilograms: 75, duration: 3600) - 450) < 1e-9)
        #expect(c.activeKilocalories(met: 0.8, bodyMassKilograms: 75, duration: 3600) == 0)
        #expect(c.met(for: RAVEActivityFeatures(leftHandSpeed: 50), posture: .standing) == c.maximumMET)
        #expect(RAVEActivityEnergyConfiguration.defaultBodyMassKilograms == 75)
    }

    @Test func intervalsSumToTotal() {
        var c = RAVEActivityEnergyConfiguration()
        c.intervalDuration = 30
        var e = RAVEActivityEnergyEstimator(configuration: c)
        simulate(&e, duration: 100, motion: boxing)
        let streamed = e.takeCompletedIntervals()
        #expect(streamed.count == 3)
        simulate(&e, from: 105, duration: 50, motion: walkingInPlace)  // after a gap
        let summary = e.finish()
        let all = e.completedIntervals
        #expect(e.takeCompletedIntervals().count == all.count - streamed.count)
        let sum = all.reduce(0) { $0 + $1.activeKilocalories }
        #expect(abs(sum - summary.activeKilocalories) < 1e-9)
        for (a, b) in zip(all, all.dropFirst()) { #expect(a.end <= b.start) }
        #expect(all.allSatisfy { $0.end.timeIntervalSince($0.start) <= 30 + 0.02 })
        #expect(summary.activeDuration < summary.duration)  // the gap is excluded
    }

    @Test func summaryTracksPostureTime() {
        var e = RAVEActivityEnergyEstimator()
        simulate(&e, duration: 60, motion: still(eye: standingEye))
        simulate(&e, from: 60.0 + 1 / 90, duration: 60, motion: still(eye: seatedEye))
        let s = e.finish()
        #expect(s.standingDuration > 55 && s.standingDuration < 66)
        #expect(s.seatedDuration > 54 && s.seatedDuration < 66)
        #expect(s.peakMET >= s.averageMET)
    }

    @Test func postureFromObservedRangeWithoutFloor() {
        var c = RAVEActivityEnergyConfiguration()
        c.floorHeight = nil
        var e = RAVEActivityEnergyEstimator(configuration: c)
        simulate(&e, duration: 20, motion: still(eye: standingEye))
        #expect(e.posture == .unknown)  // no range seen yet
        simulate(&e, from: 20.0 + 1 / 90, duration: 20, motion: still(eye: seatedEye))
        #expect(e.posture == .seated)
        simulate(&e, from: 40.0 + 1 / 90, duration: 20, motion: still(eye: standingEye))
        #expect(e.posture == .standing)
    }

    @Test func survivesEncodeAndDecode() throws {
        var straight = RAVEActivityEnergyEstimator()
        simulate(&straight, duration: 90, motion: boxing)

        var first = RAVEActivityEnergyEstimator()
        simulate(&first, duration: 45, motion: boxing)
        let data = try JSONEncoder().encode(first)
        var resumed = try JSONDecoder().decode(RAVEActivityEnergyEstimator.self, from: data)
        simulate(&resumed, from: 45.0 + 1 / 90, duration: 45 - 1 / 90, motion: boxing)
        #expect(abs(resumed.activeKilocalories - straight.activeKilocalories) < 1e-6)
    }

    @Test func irregularTimingAndOutOfOrderFramesAreTolerated() {
        var e = RAVEActivityEnergyEstimator()
        var t = 0.0
        var n = 0
        while t < 60 {
            e.add(boxing(t))
            if n % 7 == 0 { e.add(boxing(t - 0.05)) }  // late, out-of-order frame
            t += [0.005, 0.011, 0.03, 0.2][n % 4]
            n += 1
        }
        #expect(e.currentMET > 4.5 && e.currentMET <= 10)
        #expect(e.summary.activeDuration > 55)
    }
}
