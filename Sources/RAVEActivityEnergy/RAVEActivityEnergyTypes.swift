import Foundation
import simd

/// One tracking frame. Positions are world space in metres with +Y up (ARKit's
/// convention). Hands are optional on every frame: tracking drops them.
///
/// `time` is seconds since the reference date (`Date.timeIntervalSinceReferenceDate`),
/// so interval samples come out as `Date`s Health can take and a session that
/// survives suspension sees the suspension as a gap. Convert a device clock
/// (ARKit's uptime-based timestamps) once with an offset.
public struct RAVEActivityMotionSample: Sendable, Codable, Equatable {
    public var time: TimeInterval
    public var head: SIMD3<Float>
    public var leftHand: SIMD3<Float>?
    public var rightHand: SIMD3<Float>?

    public init(time: TimeInterval, head: SIMD3<Float>, leftHand: SIMD3<Float>? = nil, rightHand: SIMD3<Float>? = nil) {
        self.time = time
        self.head = head
        self.leftHand = leftHand
        self.rightHand = rightHand
    }
}

public enum RAVEActivityPosture: String, Sendable, Codable, Equatable, CaseIterable {
    case seated, standing, unknown
}

/// What the window saw, the model's inputs. Speeds are averages over the
/// window's tracked time, after the deadband.
public struct RAVEActivityFeatures: Sendable, Codable, Equatable {
    /// Tracked time the window covers, seconds.
    public var windowDuration: TimeInterval
    /// Horizontal head speed, m/s (vertical travel is `verticalAscentRate`).
    public var headSpeed: Double
    /// Positive vertical head travel per second, m/s: squats, ducks, jumps, bob.
    public var verticalAscentRate: Double
    /// Hand speeds relative to the head, m/s; 0 when the hand was tracked for
    /// less than the configured coverage.
    public var leftHandSpeed: Double
    public var rightHandSpeed: Double
    /// Mean head height (world Y) over the window.
    public var meanHeadHeight: Double

    public init(windowDuration: TimeInterval = 0, headSpeed: Double = 0, verticalAscentRate: Double = 0,
                leftHandSpeed: Double = 0, rightHandSpeed: Double = 0, meanHeadHeight: Double = 0) {
        self.windowDuration = windowDuration
        self.headSpeed = headSpeed
        self.verticalAscentRate = verticalAscentRate
        self.leftHandSpeed = leftHandSpeed
        self.rightHandSpeed = rightHandSpeed
        self.meanHeadHeight = meanHeadHeight
    }
}

/// One stretch of play for Health: an `activeEnergyBurned` quantity sample from
/// `start` to `end`. Intervals never span a gap, and together they sum to the
/// session's total.
public struct RAVEActivityEnergyInterval: Sendable, Codable, Equatable {
    public var start: Date
    public var end: Date
    public var activeKilocalories: Double
    /// Tracked time inside the interval (shorter than end − start only when
    /// steps were clamped).
    public var activeDuration: TimeInterval
    public var averageMET: Double
}

public struct RAVEActivityEnergySummary: Sendable, Codable, Equatable {
    /// First and last tracked sample; nil before any motion was credited.
    public var start: Date?
    public var end: Date?
    /// Wall time from start to end, including gaps.
    public var duration: TimeInterval
    /// Tracked time that accrued energy (gaps excluded).
    public var activeDuration: TimeInterval
    public var activeKilocalories: Double
    /// Time-weighted mean of the estimate over the active duration.
    public var averageMET: Double
    /// Highest smoothed (display) MET, so a single frame cannot set it.
    public var peakMET: Double
    public var standingDuration: TimeInterval
    public var seatedDuration: TimeInterval
    public var unknownPostureDuration: TimeInterval
}
