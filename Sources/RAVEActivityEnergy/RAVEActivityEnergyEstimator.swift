import Foundation
import simd

/// Estimates active energy from head and hand motion during VR play, for
/// saving a `fitnessGaming` workout to Health (visionOS has no
/// `HKWorkoutSession`, so no heart rate drives it).
///
/// Feed every tracking frame through `add(_:)`, at any rate from 4 Hz up and
/// with irregular timing; read `currentMET` and `activeKilocalories` live, take
/// finished `RAVEActivityEnergyInterval`s for Health as they close, and
/// `finish()` for the session summary. The model and every threshold are in
/// `RAVEActivityEnergyConfiguration`.
///
/// An isolation-free value type (see "The isolation rule" in this package's
/// CLAUDE.md): Longwave drives it from its 90 Hz datagram loop. `Codable`, so
/// a session can be stored when the app is suspended and resumed later; the
/// time away is a gap and accrues nothing.
///
/// Robustness: a step over `gapThreshold` pauses accrual; steps are clamped to
/// `maximumStep`; jitter inside the deadband radii is ignored; a head or hand
/// moving impossibly fast between two samples (a recentre, a teleport, tracking
/// re-acquiring somewhere else) counts no motion and restarts the anchors.
public struct RAVEActivityEnergyEstimator: Sendable, Codable {

    public var configuration: RAVEActivityEnergyConfiguration
    /// The wearer's mass. Changing it mid-session applies from the next sample.
    public var bodyMassKilograms: Double

    /// Active energy so far, kcal.
    public private(set) var activeKilocalories: Double = 0
    /// The estimate smoothed for display (`displaySmoothing`).
    public private(set) var currentMET: Double
    /// The unsmoothed estimate from the current window; this is what accrues.
    public private(set) var instantaneousMET: Double
    public private(set) var posture: RAVEActivityPosture = .unknown
    /// The latest window's features; nil until the window holds
    /// `minimumFeatureTime` of tracking.
    public private(set) var features: RAVEActivityFeatures?
    /// Every closed interval, oldest first.
    public private(set) var completedIntervals: [RAVEActivityEnergyInterval] = []

    // MARK: Private state

    private struct Step: Sendable, Codable {
        var dt: Double
        var headHorizontal: Double
        var headAscent: Double
        var headY: Double
        var handDistance: SIMD2<Double>
        var handTime: SIMD2<Double>
    }

    private struct OpenInterval: Sendable, Codable {
        var start: TimeInterval
        var end: TimeInterval
        var kcal: Double = 0
        var activeDuration: Double = 0
        var metTime: Double = 0
    }

    private var lastTime: TimeInterval?
    private var lastRawHead: SIMD3<Double>?
    private var headAnchor: SIMD3<Double>?
    private var lastRawHand: [SIMD3<Double>?] = [nil, nil]
    private var handAnchor: [SIMD3<Double>?] = [nil, nil]
    private var window: [Step] = []

    private var observedTop: Double?
    private var observedBottom: Double?
    private var candidatePosture: RAVEActivityPosture = .unknown
    private var candidateTime: Double = 0

    private var firstTime: TimeInterval?
    private var lastCreditedTime: TimeInterval?
    private var activeDuration: Double = 0
    private var metTime: Double = 0
    private var peakMET: Double = 0
    private var postureTime: [RAVEActivityPosture: Double] = [:]
    private var openInterval: OpenInterval?
    private var takenIntervalCount = 0

    public init(configuration: RAVEActivityEnergyConfiguration = .default,
                bodyMassKilograms: Double? = nil) {
        self.configuration = configuration
        self.bodyMassKilograms = bodyMassKilograms ?? RAVEActivityEnergyConfiguration.defaultBodyMassKilograms
        self.currentMET = configuration.seatedMET
        self.instantaneousMET = configuration.seatedMET
    }

    // MARK: Input

    public mutating func add(_ sample: RAVEActivityMotionSample) {
        let head = SIMD3<Double>(sample.head)
        guard sample.time.isFinite, Self.isFinite(head) else { return }
        let hands: [SIMD3<Double>?] = [sample.leftHand, sample.rightHand].map { hand -> SIMD3<Double>? in
            guard let hand else { return nil }
            let h = SIMD3<Double>(hand)
            return Self.isFinite(h) ? h : nil
        }

        guard let previous = lastTime else {
            restart(at: sample.time, head: head, hands: hands)
            return
        }
        let dt = sample.time - previous
        // Out of order or duplicate: ignore, keep the earlier frame as reference.
        guard dt > 0 else { return }
        if dt > configuration.gapThreshold {
            closeOpenInterval()
            window.removeAll()
            restart(at: sample.time, head: head, hands: hands)
            return
        }
        let credited = min(dt, configuration.maximumStep)
        // A clamped step keeps the observed speed over the credited time.
        let distanceScale = credited / dt

        var step = Step(dt: credited, headHorizontal: 0, headAscent: 0, headY: head.y,
                        handDistance: .zero, handTime: .zero)

        // Head.
        let headJumped = lastRawHead.map { simd_length(head - $0) / dt > configuration.maximumHeadSpeed } ?? true
        if headJumped || headAnchor == nil {
            headAnchor = head
            // A recentre moves the hands with the head; restart them too.
            handAnchor = [nil, nil]
            lastRawHand = [nil, nil]
        } else if let anchor = headAnchor {
            let moved = Self.deadband(anchor, toward: head, radius: configuration.headDeadband)
            let delta = moved - anchor
            step.headHorizontal = simd_length(SIMD2(delta.x, delta.z)) * distanceScale
            step.headAscent = max(0, delta.y) * distanceScale
            headAnchor = moved
        }
        lastRawHead = head

        // Hands, relative to the head so walking is not counted as arm work.
        for i in 0..<2 {
            guard let hand = hands[i] else {
                handAnchor[i] = nil
                lastRawHand[i] = nil
                continue
            }
            let rel = hand - head
            if let lastRel = lastRawHand[i], let anchor = handAnchor[i],
               simd_length(rel - lastRel) / dt <= configuration.maximumHandSpeed {
                let moved = Self.deadband(anchor, toward: rel, radius: configuration.handDeadband)
                step.handDistance[i] = simd_length(moved - anchor) * distanceScale
                step.handTime[i] = credited
                handAnchor[i] = moved
            } else {
                // Re-acquired or glitched: start over here, count no motion.
                handAnchor[i] = rel
            }
            lastRawHand[i] = rel
        }

        window.append(step)
        pruneWindow()

        let windowFeatures = computeFeatures()
        features = windowFeatures
        if let windowFeatures {
            updatePosture(meanHeadY: windowFeatures.meanHeadHeight,
                          windowTime: windowFeatures.windowDuration, dt: credited)
            instantaneousMET = configuration.met(for: windowFeatures, posture: posture)
        } else {
            instantaneousMET = configuration.baseMET(for: posture)
        }

        let alpha = 1 - exp(-credited / max(configuration.displaySmoothing, 1e-6))
        currentMET += (instantaneousMET - currentMET) * alpha

        accrue(from: previous, to: sample.time, credited: credited)
        lastTime = sample.time
    }

    /// Treat the next sample as the start of fresh tracking (the app went to
    /// the background, the immersive space closed). Closes the open interval.
    public mutating func pause() {
        closeOpenInterval()
        window.removeAll()
        lastTime = nil
        lastRawHead = nil
        headAnchor = nil
        lastRawHand = [nil, nil]
        handAnchor = [nil, nil]
        features = nil
    }

    // MARK: Output

    /// Intervals closed since the last call, for adding to a workout builder.
    public mutating func takeCompletedIntervals() -> [RAVEActivityEnergyInterval] {
        let new = Array(completedIntervals[takenIntervalCount...])
        takenIntervalCount = completedIntervals.count
        return new
    }

    /// Closes the open interval and returns the session summary. Samples added
    /// afterwards continue the same session.
    @discardableResult
    public mutating func finish() -> RAVEActivityEnergySummary {
        pause()
        return summary
    }

    public var summary: RAVEActivityEnergySummary {
        let start = firstTime.map { Date(timeIntervalSinceReferenceDate: $0) }
        let end = lastCreditedTime.map { Date(timeIntervalSinceReferenceDate: $0) }
        return RAVEActivityEnergySummary(
            start: start,
            end: end,
            duration: (firstTime != nil && lastCreditedTime != nil) ? lastCreditedTime! - firstTime! : 0,
            activeDuration: activeDuration,
            activeKilocalories: activeKilocalories,
            averageMET: activeDuration > 0 ? metTime / activeDuration : 0,
            peakMET: peakMET,
            standingDuration: postureTime[.standing] ?? 0,
            seatedDuration: postureTime[.seated] ?? 0,
            unknownPostureDuration: postureTime[.unknown] ?? 0)
    }

    // MARK: Internals

    private static func isFinite(_ v: SIMD3<Double>) -> Bool {
        v.x.isFinite && v.y.isFinite && v.z.isFinite
    }

    /// The anchor follows the point only once it is further than `radius`
    /// away, and then only by the excess: jitter inside the radius moves
    /// nothing, real motion passes through less a constant lag.
    static func deadband(_ anchor: SIMD3<Double>, toward point: SIMD3<Double>, radius: Double) -> SIMD3<Double> {
        let d = point - anchor
        let length = simd_length(d)
        guard length > radius else { return anchor }
        return anchor + d * ((length - radius) / length)
    }

    private mutating func restart(at time: TimeInterval, head: SIMD3<Double>, hands: [SIMD3<Double>?]) {
        lastTime = time
        lastRawHead = head
        headAnchor = head
        for i in 0..<2 {
            let rel = hands[i].map { $0 - head }
            lastRawHand[i] = rel
            handAnchor[i] = rel
        }
    }

    private mutating func pruneWindow() {
        var total = window.reduce(0) { $0 + $1.dt }
        var drop = 0
        while drop < window.count - 1, total - window[drop].dt >= configuration.windowDuration {
            total -= window[drop].dt
            drop += 1
        }
        if drop > 0 { window.removeFirst(drop) }
    }

    private func computeFeatures() -> RAVEActivityFeatures? {
        var t = 0.0, horizontal = 0.0, ascent = 0.0, yTime = 0.0
        var handDistance = SIMD2<Double>.zero, handTime = SIMD2<Double>.zero
        for step in window {
            t += step.dt
            horizontal += step.headHorizontal
            ascent += step.headAscent
            yTime += step.headY * step.dt
            handDistance += step.handDistance
            handTime += step.handTime
        }
        guard t >= configuration.minimumFeatureTime else { return nil }
        func handSpeed(_ i: Int) -> Double {
            guard handTime[i] >= configuration.minimumHandCoverage * t, handTime[i] > 0 else { return 0 }
            return handDistance[i] / handTime[i]
        }
        return RAVEActivityFeatures(windowDuration: t,
                                    headSpeed: horizontal / t,
                                    verticalAscentRate: ascent / t,
                                    leftHandSpeed: handSpeed(0),
                                    rightHandSpeed: handSpeed(1),
                                    meanHeadHeight: yTime / t)
    }

    private mutating func updatePosture(meanHeadY: Double, windowTime: Double, dt: Double) {
        // Only a nearly full window updates the observed range, so a jump or a
        // duck (under a second) barely moves it.
        if windowTime >= configuration.windowDuration * 0.75 {
            observedTop = max(observedTop ?? meanHeadY, meanHeadY)
            observedBottom = min(observedBottom ?? meanHeadY, meanHeadY)
        }
        let candidate = classifyPosture(meanHeadY: meanHeadY)
        if candidate == posture {
            candidateTime = 0
            return
        }
        if posture == .unknown && candidate != .unknown {
            posture = candidate
            candidateTime = 0
            return
        }
        if candidate != candidatePosture {
            candidatePosture = candidate
            candidateTime = 0
        }
        candidateTime += dt
        if candidateTime >= configuration.postureDwell {
            posture = candidate
            candidateTime = 0
        }
    }

    private func classifyPosture(meanHeadY: Double) -> RAVEActivityPosture {
        if let floor = configuration.floorHeight {
            let height = meanHeadY - floor
            let observedStanding = (observedTop ?? floor) - floor
            let standing = configuration.standingHeadHeight
                ?? max(observedStanding, configuration.assumedStandingHeadHeight)
            return height < standing * configuration.seatedHeightRatio ? .seated : .standing
        }
        guard let top = observedTop, let bottom = observedBottom,
              top - bottom >= configuration.seatedDrop else { return .unknown }
        return top - meanHeadY >= configuration.seatedDrop ? .seated : .standing
    }

    private mutating func accrue(from start: TimeInterval, to end: TimeInterval, credited: Double) {
        let kcal = configuration.activeKilocalories(met: instantaneousMET,
                                                    bodyMassKilograms: bodyMassKilograms,
                                                    duration: credited)
        activeKilocalories += kcal
        activeDuration += credited
        metTime += instantaneousMET * credited
        peakMET = max(peakMET, currentMET)
        postureTime[posture, default: 0] += credited
        if firstTime == nil { firstTime = start }
        lastCreditedTime = end

        var interval = openInterval ?? OpenInterval(start: start, end: end)
        interval.end = end
        interval.kcal += kcal
        interval.activeDuration += credited
        interval.metTime += instantaneousMET * credited
        openInterval = interval
        if interval.end - interval.start >= configuration.intervalDuration {
            closeOpenInterval()
        }
    }

    private mutating func closeOpenInterval() {
        guard let interval = openInterval else { return }
        openInterval = nil
        guard interval.activeDuration > 0 else { return }
        completedIntervals.append(RAVEActivityEnergyInterval(
            start: Date(timeIntervalSinceReferenceDate: interval.start),
            end: Date(timeIntervalSinceReferenceDate: interval.end),
            activeKilocalories: interval.kcal,
            activeDuration: interval.activeDuration,
            averageMET: interval.metTime / interval.activeDuration))
    }
}
