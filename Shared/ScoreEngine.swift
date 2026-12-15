import Foundation

/// All scoring lives here, as plain functions over `RawDay` values.
/// The formulas are documented in docs/ALGORITHMS.md — keep the two in sync.
enum ScoreEngine {
    static let baselineWindow = 30
    static let calibrationNights = 7

    // MARK: Pipeline

    /// `days` must be sorted oldest → newest. Each day is scored against the days before it.
    static func score(_ days: [RawDay], profile: UserProfile) -> [DayScores] {
        var result: [DayScores] = []
        for (i, raw) in days.enumerated() {
            let history = Array(days[max(0, i - baselineWindow)..<i])
            var s = DayScores(raw: raw)

            s.hrvBaseline = baseline(history.compactMap(\.hrv).map { log($0) }, prior: Baseline(mean: log(40), sd: 0.35, samples: 0))
            s.rhrBaseline = baseline(history.compactMap(\.restingHR), prior: Baseline(mean: 60, sd: 5, samples: 0))
            s.respBaseline = baseline(history.compactMap(\.respiratoryRate), prior: Baseline(mean: 15, sd: 1, samples: 0))
            s.tempBaseline = baseline(history.compactMap(\.wristTemperature), prior: nil)

            let strainResult = strain(heartRate: raw.heartRate, restingHR: raw.restingHR ?? s.rhrBaseline?.mean ?? 60, profile: profile, workouts: raw.workouts)
            s.strain = strainResult.strain
            s.zoneMinutes = strainResult.zoneMinutes
            s.workoutStrain = strainResult.perWorkout
            s.strengthMinutes = raw.workouts.filter(\.isStrength).map(\.duration).reduce(0, +) / 60

            let previous = result.last
            s.sleepNeed = sleepNeed(profile: profile, previousStrain: previous?.strain, recent: Array(result.suffix(3)))
            if let sleep = raw.sleep {
                let priorSleeps = history.suffix(4).compactMap(\.sleep)
                s.hoursVsNeeded = min(1, sleep.asleep / s.sleepNeed)
                s.sleepEfficiency = sleep.inBed > 0 ? sleep.asleep / sleep.inBed : nil
                s.sleepConsistency = consistency(sleep, previous: priorSleeps)
                s.sleepPerformance = 100 * (0.6 * (s.hoursVsNeeded ?? 0)
                                            + 0.2 * (s.sleepConsistency ?? 0.7)
                                            + 0.2 * (s.sleepEfficiency ?? 0.85))
            }

            let rec = recovery(raw: raw, hrvBase: s.hrvBaseline, rhrBase: s.rhrBaseline, respBase: s.respBaseline, sleepPerformance: s.sleepPerformance)
            s.recovery = rec?.value
            s.recoveryConfidence = rec?.confidence
            // Calibration tracks the baseline that actually drove today's score.
            let driver = rec?.confidence == .partial ? history.compactMap(\.restingHR).count : history.compactMap(\.hrv).count
            s.isCalibrating = driver < calibrationNights
            s.stress = stress(heartRate: raw.heartRate, restingHR: raw.restingHR ?? s.rhrBaseline?.mean ?? 60,
                              maxHR: profile.maxHeartRate, sleep: raw.sleep, workouts: raw.workouts)
            result.append(s)
        }
        return result
    }

    // MARK: Baselines

    static func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        guard !s.isEmpty else { return 0 }
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    /// Center / spread of recent values, shrunk toward a population prior while there are few samples.
    /// Uses the median and a MAD-based spread (from 5 samples on) so a sick night or a night of
    /// drinking barely moves the baseline.
    static func baseline(_ values: [Double], prior: Baseline?) -> Baseline? {
        let n = Double(values.count)
        guard n > 0 || prior != nil else { return nil }
        let k = 4.0  // prior weight, in "nights"
        let sampleMean = n > 0 ? median(values) : 0
        let sampleVar: Double
        if values.count >= 5 {
            let mad = 1.4826 * median(values.map { abs($0 - sampleMean) })   // ≈ SD for normal data
            sampleVar = mad * mad
        } else {
            sampleVar = n > 1 ? values.map { pow($0 - sampleMean, 2) }.reduce(0, +) / (n - 1) : 0
        }
        guard let prior else {
            guard n >= 3 else { return nil }
            return Baseline(mean: sampleMean, sd: max(sqrt(sampleVar), 0.1), samples: values.count)
        }
        let mean = (n * sampleMean + k * prior.mean) / (n + k)
        let variance = ((n - 1).clamped(0, .infinity) * sampleVar + k * prior.sd * prior.sd) / (max(n - 1, 0) + k)
        return Baseline(mean: mean, sd: max(sqrt(variance), prior.sd * 0.35), samples: values.count)
    }

    // MARK: HRV (RMSSD from beat-to-beat data)

    /// One heartbeat from an Apple Watch heartbeat series: seconds since the series started, and
    /// whether beats were missed just before it.
    struct Beat: Hashable {
        var time: Double
        var precededByGap: Bool
    }

    static let minRMSSDPairs = 20

    /// RMSSD in ms for one heartbeat series, per the 1996 ESC/NASPE Task Force definition:
    /// the root mean square of differences between successive RR intervals.
    /// Artifact handling: no interval across a recording gap, intervals limited to 300–2000 ms,
    /// and an interval more than 20% away from the one before it is treated as an artifact.
    /// Returns nil when fewer than `minRMSSDPairs` clean successive pairs remain.
    static func rmssd(_ beats: [Beat]) -> Double? {
        guard beats.count > 2 else { return nil }
        // RR intervals in ms; nil marks a break (gap or out-of-range interval).
        var rr: [Double?] = []
        for i in 1..<beats.count {
            let interval = (beats[i].time - beats[i - 1].time) * 1000
            rr.append(beats[i].precededByGap || !(300...2000).contains(interval) ? nil : interval)
        }
        var sumSquares = 0.0, pairs = 0
        for i in 1..<rr.count {
            guard let prev = rr[i - 1], let cur = rr[i] else { continue }
            let diff = cur - prev
            guard abs(diff) <= 0.2 * prev else { continue }
            sumSquares += diff * diff
            pairs += 1
        }
        return pairs >= minRMSSDPairs ? sqrt(sumSquares / Double(pairs)) : nil
    }

    /// Nightly HRV from several readings: the geometric mean (mean on the log scale), matching
    /// how the baseline treats HRV.
    static func nightlyRMSSD(_ readings: [Double]) -> Double? {
        let valid = readings.filter { $0 > 0 }
        guard !valid.isEmpty else { return nil }
        return exp(valid.map { log($0) }.reduce(0, +) / Double(valid.count))
    }

    // MARK: Recovery (0–100)

    /// Shrinks a partial (no-HRV) composite toward average. RHR and sleep alone are a weaker signal,
    /// so a Garmin-only night should not swing as far as a night with HRV.
    static let partialShrink = 0.8

    /// Full recovery needs HRV. Without it, a partial score is built from resting HR and sleep
    /// (both required; respiratory rate optional). Returns nil when neither path has enough data,
    /// which the UI shows as "waiting for last night's sleep".
    static func recovery(raw: RawDay, hrvBase: Baseline?, rhrBase: Baseline?, respBase: Baseline?,
                         sleepPerformance: Double?) -> (value: Double, confidence: RecoveryConfidence)? {
        let confidence: RecoveryConfidence
        var composite = 0.0, weight = 0.0
        if let hrv = raw.hrv, let hrvBase {
            confidence = .full
            composite += 0.55 * hrvBase.z(log(hrv)).clamped(-3, 3); weight += 0.55
        } else if raw.restingHR != nil, rhrBase != nil, raw.sleep != nil, sleepPerformance != nil {
            confidence = .partial
        } else {
            return nil
        }
        if let rhr = raw.restingHR, let rhrBase {
            composite += 0.25 * -rhrBase.z(rhr).clamped(-3, 3); weight += 0.25
        }
        if let resp = raw.respiratoryRate, let respBase {
            composite += 0.05 * -abs(respBase.z(resp)).clamped(0, 3); weight += 0.05
        }
        if let sleepPerformance {
            composite += 0.15 * ((sleepPerformance / 100 - 0.85) / 0.12).clamped(-3, 2); weight += 0.15
        }
        composite /= weight
        if confidence == .partial { composite *= partialShrink }
        return ((100 / (1 + exp(-(1.25 * composite + 0.35)))).clamped(1, 99), confidence)
    }

    // MARK: Strain (0–21)

    struct StrainResult {
        var strain: Double
        var zoneMinutes: [Double]
        var perWorkout: [UUID: Double]
    }

    /// Banister TRIMP accumulated per minute, mapped onto a 0–21 logarithmic scale.
    static func strain(heartRate: [HeartRatePoint], restingHR: Double, profile: UserProfile, workouts: [WorkoutSummary]) -> StrainResult {
        let minutes = fillGaps(heartRate)
        let maxHR = profile.maxHeartRate
        let (a, b) = profile.sex == .female ? (0.86, 1.67) : (0.64, 1.92)
        var trimp = 0.0
        var zones = Array(repeating: 0.0, count: 6)
        var perWorkoutTrimp: [UUID: Double] = [:]

        for p in minutes {
            let zone = zoneIndex(bpm: p.bpm, maxHR: maxHR)
            zones[zone] += 1
            let hrr = ((p.bpm - restingHR) / (maxHR - restingHR)).clamped(0, 1)
            guard hrr >= 0.25 else { continue }   // sitting and light movement count as rest
            let load = hrr * a * exp(b * hrr)
            trimp += load
            if let w = workouts.first(where: { $0.start <= p.date && p.date <= $0.end }) {
                perWorkoutTrimp[w.id, default: 0] += load
            }
        }
        return StrainResult(strain: strainScale(trimp), zoneMinutes: zones, perWorkout: perWorkoutTrimp.mapValues(strainScale))
    }

    static func strainScale(_ trimp: Double) -> Double { 21 * (1 - exp(-trimp / 125)) }

    /// 0 = below zone 1, 1…5 = zones by % of max heart rate (50/60/70/80/90).
    static func zoneIndex(bpm: Double, maxHR: Double) -> Int {
        let pct = bpm / maxHR
        switch pct {
        case ..<0.5: return 0
        case ..<0.6: return 1
        case ..<0.7: return 2
        case ..<0.8: return 3
        case ..<0.9: return 4
        default: return 5
        }
    }

    /// Apple Watch samples heart rate every few minutes outside workouts; interpolate gaps up to 10 minutes.
    static func fillGaps(_ points: [HeartRatePoint]) -> [HeartRatePoint] {
        guard points.count > 1 else { return points }
        var out: [HeartRatePoint] = []
        for (p, next) in zip(points, points.dropFirst()) {
            out.append(p)
            let gap = Int(next.date.timeIntervalSince(p.date) / 60)
            guard gap > 1, gap <= 10 else { continue }
            for m in 1..<gap {
                let t = Double(m) / Double(gap)
                out.append(HeartRatePoint(date: p.date.addingTimeInterval(Double(m) * 60), bpm: p.bpm + (next.bpm - p.bpm) * t))
            }
        }
        out.append(points[points.count - 1])
        return out
    }

    /// Strain range that best matches today's recovery.
    static func strainTarget(recovery: Double?) -> ClosedRange<Double> {
        guard let recovery else { return 10...14 }
        switch RecoveryZone(recovery) {
        case .green: return 14...18
        case .yellow: return 10...14
        case .red: return 4...10
        }
    }

    // MARK: Sleep

    static func sleepNeed(profile: UserProfile, previousStrain: Double?, recent: [DayScores]) -> TimeInterval {
        var hours = profile.sleepGoalHours
        if let previousStrain, previousStrain > 10 { hours += (previousStrain - 10) * 0.06 }
        // Debt is measured against the base goal so it cannot compound night over night.
        let debt = recent.compactMap { d -> Double? in
            guard let slept = d.raw.sleep?.asleep else { return nil }
            return max(0, profile.sleepGoalHours * 3600 - slept) / 3600
        }.reduce(0, +)
        hours += min(debt * 0.25, 1.5)
        return hours * 3600
    }

    /// 1 = went to bed and woke up at exactly the same times as the previous nights.
    static func consistency(_ sleep: SleepSession, previous: [SleepSession]) -> Double? {
        guard !previous.isEmpty else { return nil }
        func minuteOfDay(_ d: Date) -> Double {
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            var m = Double((c.hour ?? 0) * 60 + (c.minute ?? 0))
            if m < 12 * 60 { m += 24 * 60 }   // after-midnight bedtimes stay on the same axis
            return m
        }
        func wakeMinute(_ d: Date) -> Double {
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            return Double((c.hour ?? 0) * 60 + (c.minute ?? 0))
        }
        let bedDev = previous.map { abs(minuteOfDay($0.start) - minuteOfDay(sleep.start)) }.reduce(0, +) / Double(previous.count)
        let wakeDev = previous.map { abs(wakeMinute($0.end) - wakeMinute(sleep.end)) }.reduce(0, +) / Double(previous.count)
        return (1 - (bedDev + wakeDev) / 2 / 120).clamped(0, 1)
    }

    /// Suggested bedtime for tonight so that sleep need is met before the usual wake-up time.
    static func recommendedBedtime(days: [DayScores], need: TimeInterval) -> Date? {
        let wakes = days.suffix(7).compactMap { $0.raw.sleep?.end }
        guard !wakes.isEmpty else { return nil }
        let cal = Calendar.current
        let avgMinute = wakes.map { Double(cal.component(.hour, from: $0) * 60 + cal.component(.minute, from: $0)) }.reduce(0, +) / Double(wakes.count)
        let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: .now))!
        let wake = tomorrow.addingTimeInterval(avgMinute * 60)
        return wake.addingTimeInterval(-need / 0.92)   // allow for ~8 % time awake in bed
    }

    // MARK: Stress (0–3)

    static func stress(heartRate: [HeartRatePoint], restingHR: Double, maxHR: Double, sleep: SleepSession?, workouts: [WorkoutSummary]) -> [StressPoint] {
        guard !heartRate.isEmpty else { return [] }
        let span = 0.35 * (maxHR - restingHR)
        var buckets: [Date: [Double]] = [:]
        for p in heartRate {
            let level: Double
            if let sleep, sleep.start <= p.date, p.date <= sleep.end {
                level = (0.6 * (p.bpm - restingHR) / span).clamped(0, 1)
            } else if workouts.contains(where: { $0.start <= p.date && p.date <= $0.end }) {
                continue   // exertion is strain, not stress
            } else {
                level = 3 * ((p.bpm - restingHR - 5) / span).clamped(0, 1)
            }
            let bucket = Date(timeIntervalSinceReferenceDate: floor(p.date.timeIntervalSinceReferenceDate / 900) * 900)
            buckets[bucket, default: []].append(level)
        }
        return buckets.map { StressPoint(date: $0.key, level: $0.value.reduce(0, +) / Double($0.value.count)) }
            .sorted { $0.date < $1.date }
    }

    // MARK: Body age

    static func bodyAge(days: [DayScores], profile: UserProfile) -> BodyAgeResult? {
        let recent = days.suffix(30)
        guard recent.count >= 7 else { return nil }
        let age = Double(profile.age)
        var factors: [BodyAgeFactor] = []

        if let vo2 = recent.compactMap(\.raw.vo2Max).last {
            let norm = (profile.sex == .female ? 43.0 : 50.0) - 0.32 * max(age - 20, 0)
            factors.append(.init(name: "VO₂ Max", value: String(format: "%.1f", vo2), years: (-(vo2 - norm) * 0.45).clamped(-6, 6)))
        }
        let rhrs = recent.compactMap(\.raw.restingHR)
        if !rhrs.isEmpty {
            let rhr = rhrs.reduce(0, +) / Double(rhrs.count)
            factors.append(.init(name: "Resting Heart Rate", value: "\(Int(rhr.rounded())) bpm", years: ((rhr - 62) * 0.15).clamped(-3, 4)))
        }
        let hrvs = recent.compactMap(\.raw.hrv)
        if !hrvs.isEmpty {
            let hrv = hrvs.reduce(0, +) / Double(hrvs.count)
            let norm = max(55 - 0.6 * (age - 20), 20)
            factors.append(.init(name: "Heart Rate Variability", value: "\(Int(hrv.rounded())) ms", years: (-(hrv - norm) * 0.06).clamped(-3, 3)))
        }
        let sleeps = recent.compactMap { $0.raw.sleep?.asleep }.map { $0 / 3600 }
        if !sleeps.isEmpty {
            let avg = sleeps.reduce(0, +) / Double(sleeps.count)
            factors.append(.init(name: "Sleep Duration", value: String(format: "%.1f h", avg), years: avg < 7 ? (7 - avg) * 1.2 : -0.5))
        }
        let consistency = recent.compactMap(\.sleepConsistency)
        if !consistency.isEmpty {
            let c = consistency.reduce(0, +) / Double(consistency.count)
            factors.append(.init(name: "Sleep Consistency", value: "\(Int(c * 100)) %", years: (0.8 - c) * 4))
        }
        let steps = recent.map(\.raw.steps)
        let avgSteps = steps.reduce(0, +) / Double(steps.count)
        factors.append(.init(name: "Daily Steps", value: avgSteps.formatted(.number.precision(.fractionLength(0))), years: (-(avgSteps - 7000) / 1000 * 0.25).clamped(-1.5, 2)))
        let zone2 = recent.map { $0.zoneMinutes[2...3].reduce(0, +) }.reduce(0, +) / Double(recent.count) * 7
        factors.append(.init(name: "Zone 2–3 per week", value: "\(Int(zone2)) min", years: (-(zone2 - 150) / 60 * 0.4).clamped(-2, 2)))

        let delta = factors.map(\.years).reduce(0, +).clamped(-12, 12)
        return BodyAgeResult(chronological: age, bodyAge: age + delta, factors: factors.sorted { $0.years < $1.years })
    }
}

extension Comparable {
    func clamped(_ lo: Self, _ hi: Self) -> Self { min(max(self, lo), hi) }
}
