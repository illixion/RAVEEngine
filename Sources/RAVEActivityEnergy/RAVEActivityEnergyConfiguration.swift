import Foundation

/// Every number the estimator uses: the MET model, its anchors, and the
/// robustness thresholds. A value type, so calibrating against Apple Watch
/// energy over the same sessions changes numbers here and nothing else.
///
/// ## The model
///
/// ```
/// MET  = clamp(postureBase
///              + headSpeedCoefficient     × head horizontal speed (m/s)
///              + verticalCoefficient      × head ascent rate (m/s of positive vertical travel)
///              + handSpeedCoefficient     × (left + right hand speed relative to the head, m/s),
///              minimumMET ... maximumMET)
/// kcal = (MET − restingMET) × body mass (kg) × hours
/// ```
///
/// `restingMET` is 1, so the result is *active* energy: resting metabolism is
/// excluded, which is what Health's `activeEnergyBurned` holds (Health adds basal
/// energy separately).
///
/// ## Anchors (checked 2026-11-21)
///
/// 2024 Adult Compendium of Physical Activities, video-games section
/// (Herrmann et al., J Sport Health Sci 2024; pacompendium.com/video-games):
/// - 22040, **1.3**: seated video game, handheld controller (inactive). → `seatedMET`.
/// - 22120, 1.5: video game, handheld controller, light effort.
/// - 22160, **2.3**: video game, light effort (Wii Fit yoga, bowling). Standing light play.
/// - 22200, 3.0: motion-sensing game, upper body, light to moderate.
/// - 22240, 4.0 / 22280, 5.0: motion-sensing, total body, moderate / moderate-to-vigorous.
/// - 22320, **7.5**: active video game, exergames, dancing, vigorous.
/// - 22360, **9.8**: virtual reality fitness, vigorous. → close to `maximumMET` (10).
/// The site marks some rows as estimates rather than measured; which ones did
/// not survive the text fetch, so treat 22360 especially as approximate.
///
/// Standing quietly is 1.2–1.3 MET in the Compendium (07040; sources disagree
/// on the decimal). `standingMET` is 1.5: quiet standing plus the balance and
/// small adjustments of standing in a headset. That 0.2 is a judgement, not a
/// measurement — the first thing to calibrate.
///
/// VR Health Institute (with San Francisco State kinesiology) rated Beat Saber
/// at an average **≈6.2 MET** ("tennis-equivalent"), from 8.6–9.9 kcal/min for a
/// 60 kg player in its final test (reported by Road to VR; VRHI's own rating page
/// was not found). Boxing and fitness titles rate higher in VRHI's scale. The
/// hand coefficient below is set so ~2 Hz alternating punches (each hand
/// ~1.6 m/s mean speed relative to the head) plus a little head weave lands at
/// 6–8 MET, and Beat Saber-like slashing (~1–1.5 m/s per hand) near 5–6.5.
///
/// The vertical coefficient is from mechanics, not a table: raising body mass m
/// at v m/s costs m·g·v W of mechanical work; at a muscular efficiency of ~0.34
/// (positive work 0.25, partly offset by the lowering phase costing less) that is
/// 9.81 / 0.34 ≈ 29 W/kg per m/s, and 1 MET ≈ 1.163 W/kg, so ≈ 25 MET per m/s
/// of ascent. Squats lifting the head 0.4 m every 3 s then add ≈ 3.3 MET over
/// standing (Compendium calisthenics, moderate: 3.5–5 in total). Head height is
/// a proxy for the centre of mass, and both the efficiency and the proxy are
/// uncertain by perhaps ±30 %.
///
/// The head-speed coefficient matches walking: walking at 2.0 mph (0.9 m/s) is
/// 2.8 MET in the Compendium (17152), i.e. ≈ 1.3 over standing per m/s.
public struct RAVEActivityEnergyConfiguration: Sendable, Codable, Equatable {

    // MARK: Body

    /// Used when Health has no body mass for the wearer. An adult average,
    /// deliberately round; any real weigh-in beats it.
    public static let defaultBodyMassKilograms: Double = 75

    // MARK: MET model

    /// Seated and still: Compendium 22040, seated video game, inactive.
    public var seatedMET: Double = 1.3
    /// Standing and still: quiet standing (1.2–1.3) plus headset balance. Judgement.
    public var standingMET: Double = 1.5
    /// MET added per m/s of horizontal head speed (room-scale walking, dodging).
    public var headSpeedCoefficient: Double = 1.3
    /// MET added per m/s of positive vertical head travel (squats, ducks, jumps,
    /// the bob of walking in place). From mechanics; see the type's doc.
    public var verticalCoefficient: Double = 25
    /// MET added per m/s of each hand's speed relative to the head, summed over
    /// both hands. Fitted to the Beat Saber and boxing anchors; see the type's doc.
    public var handSpeedCoefficient: Double = 1.4
    /// Clamp for the estimate. 10 sits just above the Compendium's vigorous VR
    /// fitness (9.8); nothing a head and two hands reveal justifies more.
    public var minimumMET: Double = 1.0
    public var maximumMET: Double = 10.0
    /// Subtracted before converting to energy, so the result is active energy.
    public var restingMET: Double = 1.0

    // MARK: Features

    /// Sliding window the features average over, in seconds of tracked time.
    public var windowDuration: TimeInterval = 4
    /// Below this much tracked time in the window there are no features yet, and
    /// the estimate is the posture's base.
    public var minimumFeatureTime: TimeInterval = 1
    /// A hand counts only if it was tracked for at least this fraction of the
    /// window; its speed is then averaged over the time it was tracked, so a hand
    /// leaving view mid-swing keeps its observed rate instead of counting as still.
    public var minimumHandCoverage: Double = 0.25

    // MARK: Robustness

    /// Longest step credited to one sample. Feed at 4 Hz or faster.
    public var maximumStep: TimeInterval = 0.25
    /// A gap longer than this pauses accrual: nothing is integrated across it,
    /// anchors restart, and the open Health interval closes.
    public var gapThreshold: TimeInterval = 1.0
    /// Jitter radii. Motion inside them is ignored: the tracked point drags an
    /// anchor only once it is further away than this. Head tracking jitters well
    /// under a millimetre, hands a few millimetres.
    public var headDeadband: Double = 0.003
    public var handDeadband: Double = 0.006
    /// A head moving faster than this between two samples was teleported or
    /// recentred, not moved: the step counts no motion and every anchor restarts.
    /// A jump or a fast duck peaks near 3 m/s.
    public var maximumHeadSpeed: Double = 6
    /// The same for a hand relative to the head. Punches peak near 8–10 m/s; a
    /// tracking swap or re-acquire jumps far faster.
    public var maximumHandSpeed: Double = 15

    // MARK: Posture

    /// World Y of the floor. On visionOS the ARKit / immersive-space origin sits
    /// on the floor beneath the wearer, so 0. Set nil when the origin is
    /// elsewhere; posture then comes from the observed head-height range.
    public var floorHeight: Double? = 0
    /// Head height above the floor when this wearer stands, if known (eye
    /// height is about 0.94 × body height). Best source of posture.
    public var standingHeadHeight: Double?
    /// Standing head height assumed when neither configured nor observed higher.
    public var assumedStandingHeadHeight: Double = 1.60
    /// With a floor: seated when the head is below this fraction of the standing
    /// head height. Seated eye height is ~0.75 of standing.
    public var seatedHeightRatio: Double = 0.85
    /// Without a floor: seated when the head is this far below the highest
    /// sustained height seen, once the session has seen at least this range.
    public var seatedDrop: Double = 0.30
    /// A posture change must hold this long (tracked time) to be adopted, so a
    /// squat or duck never reads as sitting down.
    public var postureDwell: TimeInterval = 2

    // MARK: Output

    /// Time constant of the smoothed MET shown live, in seconds.
    public var displaySmoothing: TimeInterval = 3
    /// Length of each interval sample written to Health.
    public var intervalDuration: TimeInterval = 60

    public init() {}

    public static let `default` = RAVEActivityEnergyConfiguration()

    // MARK: The model as functions, for calibration and tests

    /// MET at rest in a posture. Unknown counts as seated: an underestimate is
    /// the safer error for Health.
    public func baseMET(for posture: RAVEActivityPosture) -> Double {
        posture == .standing ? standingMET : seatedMET
    }

    /// MET for one window of features.
    public func met(for features: RAVEActivityFeatures, posture: RAVEActivityPosture) -> Double {
        let raw = baseMET(for: posture)
            + headSpeedCoefficient * features.headSpeed
            + verticalCoefficient * features.verticalAscentRate
            + handSpeedCoefficient * (features.leftHandSpeed + features.rightHandSpeed)
        return min(max(raw, minimumMET), maximumMET)
    }

    /// Active kilocalories for holding `met` for `duration` seconds.
    public func activeKilocalories(met: Double, bodyMassKilograms: Double, duration: TimeInterval) -> Double {
        max(0, met - restingMET) * bodyMassKilograms * duration / 3600
    }
}
