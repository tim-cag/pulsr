import Foundation
import HealthKit

protocol HealthDataSource {
    func requestAuthorization() async throws
    /// Returns `count` days ending today, oldest first. The last `detailedDays` include minute heart rate;
    /// strain and zone minutes are zero for any day without it, so callers should pass `detailedDays == count`.
    func loadDays(count: Int, detailedDays: Int) async throws -> [RawDay]
    func profileHints() -> (age: Int?, sex: Sex?)
}

/// Reads everything your Apple Watch writes to Apple Health. Nothing is ever written back.
final class HealthKitSource: HealthDataSource {
    private let store = HKHealthStore()
    private let cal = Calendar.current

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    private var readTypes: Set<HKObjectType> {
        let quantities: [HKQuantityTypeIdentifier] = [
            // SDNN is requested but not scored: iOS requires it alongside heartbeat series.
            .heartRate, .heartRateVariabilitySDNN, .restingHeartRate, .respiratoryRate,
            .oxygenSaturation, .appleSleepingWristTemperature, .vo2Max, .stepCount, .activeEnergyBurned,
        ]
        var set = Set<HKObjectType>(quantities.map { HKQuantityType($0) })
        set.insert(HKSeriesType.heartbeat())
        set.insert(HKCategoryType(.sleepAnalysis))
        set.insert(HKObjectType.workoutType())
        set.insert(HKCharacteristicType(.dateOfBirth))
        set.insert(HKCharacteristicType(.biologicalSex))
        return set
    }

    func requestAuthorization() async throws {
        try await store.requestAuthorization(toShare: [], read: readTypes)
    }

    func profileHints() -> (age: Int?, sex: Sex?) {
        var age: Int?
        if let dob = try? store.dateOfBirthComponents(), let birth = cal.date(from: dob) {
            age = cal.dateComponents([.year], from: birth, to: .now).year
        }
        var sex: Sex?
        switch (try? store.biologicalSex())?.biologicalSex {
        case .female: sex = .female
        case .male: sex = .male
        case .other: sex = .other
        default: sex = nil
        }
        return (age, sex)
    }

    func loadDays(count: Int, detailedDays: Int) async throws -> [RawDay] {
        let today = cal.startOfDay(for: .now)
        let first = cal.date(byAdding: .day, value: -(count - 1), to: today)!
        let end = cal.date(byAdding: .day, value: 1, to: today)!
        let rangeStart = first.addingTimeInterval(-9 * 3600)   // previous evening, for the first night

        async let sleepSamples = categorySamples(.sleepAnalysis, from: rangeStart, to: end)
        // HRV is optional: a missing heartbeat permission must not fail the whole load.
        async let beatSeries = (try? heartbeatSeries(from: rangeStart, to: end)) ?? []
        async let rhr = quantitySamples(.restingHeartRate, from: first, to: end, unit: .bpm)
        async let resp = quantitySamples(.respiratoryRate, from: rangeStart, to: end, unit: .bpm)
        async let temp = quantitySamples(.appleSleepingWristTemperature, from: rangeStart, to: end, unit: .degreeCelsius())
        async let spo2 = quantitySamples(.oxygenSaturation, from: rangeStart, to: end, unit: .percent())
        async let vo2 = quantitySamples(.vo2Max, from: cal.date(byAdding: .day, value: -180, to: today)!, to: end, unit: HKUnit(from: "ml/kg*min"))
        async let steps = dailySums(.stepCount, from: first, to: end, unit: .count())
        async let energy = dailySums(.activeEnergyBurned, from: first, to: end, unit: .kilocalorie())
        async let workouts = workoutSamples(from: first, to: end)
        let detailStart = cal.date(byAdding: .day, value: -(detailedDays - 1), to: today)!
        async let heartRate = minuteHeartRate(from: detailStart, to: end)

        let nights = groupSleep(try await sleepSamples)
        let seriesAll = await beatSeries, respAll = try await resp, tempAll = try await temp, spo2All = try await spo2
        let rhrAll = try await rhr, vo2All = try await vo2
        let stepsByDay = try await steps, energyByDay = try await energy
        let workoutList = try await workouts, hrAll = try await heartRate

        let rhrOffset = Self.rhrOffset(rhrAll, days: count, from: first, cal: cal)

        var days: [RawDay] = []
        for offset in 0..<count {
            let day = cal.date(byAdding: .day, value: offset, to: first)!
            let next = cal.date(byAdding: .day, value: 1, to: day)!
            var raw = RawDay(date: day)
            raw.sleep = nights[day]

            // Nightly metrics: samples recorded during the sleep window (or 00:00–08:00 without sleep data).
            let window: ClosedRange<Date> = raw.sleep.map { $0.start...$0.end } ?? day...day.addingTimeInterval(8 * 3600)
            // HRV: RMSSD from each Apple Watch heartbeat series recorded during the night.
            var readings: [Double] = []
            for series in seriesAll where window.contains(series.startDate) {
                if let beats = try? await beats(of: series), let value = ScoreEngine.rmssd(beats) { readings.append(value) }
            }
            raw.hrv = ScoreEngine.nightlyRMSSD(readings)
            raw.respiratoryRate = mean(respAll.filter { window.contains($0.date) }.map(\.value))
            raw.spo2 = mean(spo2All.filter { window.contains($0.date) }.map(\.value))
            raw.wristTemperature = tempAll.last { $0.date >= day.addingTimeInterval(-9 * 3600) && $0.date < next }?.value
            // One resting-HR scale keeps the baseline consistent: Garmin's value when it wrote one,
            // otherwise another source shifted onto Garmin's scale by the learned offset.
            let rhrDay = rhrAll.filter { $0.date >= day && $0.date < next }
            if let garmin = rhrDay.last(where: { Self.isGarmin($0.source) }) {
                raw.restingHR = garmin.value
            } else if let other = rhrDay.last {
                raw.restingHR = other.value + rhrOffset
            }
            raw.vo2Max = vo2All.last { $0.date < next }?.value
            raw.steps = stepsByDay[day] ?? 0
            raw.activeEnergy = energyByDay[day] ?? 0
            raw.workouts = workoutList.filter { $0.start >= day && $0.start < next }
            raw.heartRate = hrAll.filter { $0.date >= day && $0.date < next }
            days.append(raw)
        }
        return days
    }

    // MARK: Queries

    private struct Value { var date: Date; var value: Double; var source: String }

    /// Garmin Connect writes the CIRQA band's sleep and resting HR to Health.
    static func isGarmin(_ bundleID: String) -> Bool { bundleID.lowercased().contains("garmin") }

    /// Typical gap between Garmin and other-source resting HR (Garmin minus other), learned from
    /// days where both wrote a value. Median, so one odd day does not skew it. 0 until 3 such days exist.
    private static func rhrOffset(_ samples: [Value], days: Int, from first: Date, cal: Calendar) -> Double {
        var diffs: [Double] = []
        for offset in 0..<days {
            let day = cal.date(byAdding: .day, value: offset, to: first)!
            let next = cal.date(byAdding: .day, value: 1, to: day)!
            let inDay = samples.filter { $0.date >= day && $0.date < next }
            if let g = inDay.last(where: { isGarmin($0.source) }), let o = inDay.last(where: { !isGarmin($0.source) }) {
                diffs.append(g.value - o.value)
            }
        }
        guard diffs.count >= 3 else { return 0 }
        return ScoreEngine.median(diffs)
    }

    private func predicate(_ start: Date, _ end: Date) -> NSPredicate {
        HKQuery.predicateForSamples(withStart: start, end: end, options: [])
    }

    private func quantitySamples(_ id: HKQuantityTypeIdentifier, from start: Date, to end: Date, unit: HKUnit) async throws -> [Value] {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: HKQuantityType(id), predicate: predicate(start, end))],
            sortDescriptors: [SortDescriptor(\.startDate)])
        return try await descriptor.result(for: store).map {
            Value(date: $0.startDate, value: $0.quantity.doubleValue(for: unit), source: $0.sourceRevision.source.bundleIdentifier)
        }
    }

    private func heartbeatSeries(from start: Date, to end: Date) async throws -> [HKHeartbeatSeriesSample] {
        try await withCheckedThrowingContinuation { cont in
            let query = HKSampleQuery(sampleType: HKSeriesType.heartbeat(), predicate: predicate(start, end),
                                      limit: HKObjectQueryNoLimit,
                                      sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]) { _, samples, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: samples as? [HKHeartbeatSeriesSample] ?? []) }
            }
            store.execute(query)
        }
    }

    /// The individual beats of one series. HealthKit calls the handler once per beat, then once with `done`.
    private func beats(of series: HKHeartbeatSeriesSample) async throws -> [ScoreEngine.Beat] {
        try await withCheckedThrowingContinuation { cont in
            var out: [ScoreEngine.Beat] = []
            out.reserveCapacity(series.count)
            let query = HKHeartbeatSeriesQuery(heartbeatSeries: series) { _, time, gap, done, error in
                if let error { cont.resume(throwing: error); return }
                if !done || time > 0 { out.append(ScoreEngine.Beat(time: time, precededByGap: gap)) }
                if done { cont.resume(returning: out) }
            }
            store.execute(query)
        }
    }

    private func categorySamples(_ id: HKCategoryTypeIdentifier, from start: Date, to end: Date) async throws -> [HKCategorySample] {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: HKCategoryType(id), predicate: predicate(start, end))],
            sortDescriptors: [SortDescriptor(\.startDate)])
        return try await descriptor.result(for: store)
    }

    private func dailySums(_ id: HKQuantityTypeIdentifier, from start: Date, to end: Date, unit: HKUnit) async throws -> [Date: Double] {
        let descriptor = HKStatisticsCollectionQueryDescriptor(
            predicate: .quantitySample(type: HKQuantityType(id), predicate: predicate(start, end)),
            options: .cumulativeSum, anchorDate: start, intervalComponents: DateComponents(day: 1))
        let collection = try await descriptor.result(for: store)
        var out: [Date: Double] = [:]
        for s in collection.statistics() {
            out[cal.startOfDay(for: s.startDate)] = s.sumQuantity()?.doubleValue(for: unit) ?? 0
        }
        return out
    }

    private func minuteHeartRate(from start: Date, to end: Date) async throws -> [HeartRatePoint] {
        let descriptor = HKStatisticsCollectionQueryDescriptor(
            predicate: .quantitySample(type: HKQuantityType(.heartRate), predicate: predicate(start, end)),
            options: .discreteAverage, anchorDate: start, intervalComponents: DateComponents(minute: 1))
        let collection = try await descriptor.result(for: store)
        return collection.statistics().compactMap { s in
            s.averageQuantity().map { HeartRatePoint(date: s.startDate, bpm: $0.doubleValue(for: .bpm)) }
        }
    }

    private func workoutSamples(from start: Date, to end: Date) async throws -> [WorkoutSummary] {
        let descriptor = HKSampleQueryDescriptor(predicates: [.workout(predicate(start, end))], sortDescriptors: [SortDescriptor(\.startDate)])
        return try await descriptor.result(for: store).map { w in
            let info = Self.describe(w.workoutActivityType)
            let kcal = w.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity()?.doubleValue(for: .kilocalorie())
            return WorkoutSummary(name: info.name, symbol: info.symbol, start: w.startDate, end: w.endDate, isStrength: info.strength, energyKcal: kcal)
        }
    }

    // MARK: Sleep grouping

    /// Groups sleep samples into nights keyed by the day you woke up. When several apps or devices
    /// recorded the same night, Garmin wins (consistent night to night), then staged data, then most sleep.
    private func groupSleep(_ samples: [HKCategorySample]) -> [Date: SleepSession] {
        var byNight: [Date: [String: [SleepSegment]]] = [:]
        for s in samples {
            guard let value = HKCategoryValueSleepAnalysis(rawValue: s.value) else { continue }
            let stage: SleepStage
            switch value {
            case .inBed: continue
            case .awake: stage = .awake
            case .asleepREM: stage = .rem
            case .asleepCore: stage = .core
            case .asleepDeep: stage = .deep
            default: stage = .asleep
            }
            let night = cal.startOfDay(for: s.startDate.addingTimeInterval(9 * 3600))
            let source = s.sourceRevision.source.bundleIdentifier
            byNight[night, default: [:]][source, default: []].append(SleepSegment(stage: stage, start: s.startDate, end: s.endDate))
        }
        return byNight.compactMapValues { sources in
            let best = sources.max { a, b in
                let sa = SleepSession(segments: a.value), sb = SleepSession(segments: b.value)
                let ga = Self.isGarmin(a.key) && sa.asleep > 2 * 3600 ? 1 : 0
                let gb = Self.isGarmin(b.key) && sb.asleep > 2 * 3600 ? 1 : 0
                return (ga, sa.hasStages ? 1 : 0, sa.asleep) < (gb, sb.hasStages ? 1 : 0, sb.asleep)
            }?.value
            guard let best, !best.isEmpty else { return nil }
            let session = SleepSession(segments: best.sorted { $0.start < $1.start })
            return session.asleep > 2 * 3600 ? session : nil   // ignore naps
        }
    }

    private func mean(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    static func describe(_ type: HKWorkoutActivityType) -> (name: String, symbol: String, strength: Bool) {
        switch type {
        case .running: ("Running", "figure.run", false)
        case .walking: ("Walking", "figure.walk", false)
        case .cycling: ("Cycling", "figure.outdoor.cycle", false)
        case .swimming: ("Swimming", "figure.pool.swim", false)
        case .hiking: ("Hiking", "figure.hiking", false)
        case .yoga: ("Yoga", "figure.yoga", false)
        case .rowing: ("Rowing", "figure.rower", false)
        case .elliptical: ("Elliptical", "figure.elliptical", false)
        case .highIntensityIntervalTraining: ("HIIT", "figure.highintensity.intervaltraining", false)
        case .traditionalStrengthTraining: ("Strength", "figure.strengthtraining.traditional", true)
        case .functionalStrengthTraining: ("Functional", "figure.strengthtraining.functional", true)
        case .coreTraining: ("Core", "figure.core.training", true)
        case .crossTraining: ("Cross Training", "figure.cross.training", true)
        case .soccer: ("Football", "figure.soccer", false)
        case .basketball: ("Basketball", "figure.basketball", false)
        case .tennis: ("Tennis", "figure.tennis", false)
        case .boxing: ("Boxing", "figure.boxing", false)
        case .martialArts: ("Martial Arts", "figure.martial.arts", false)
        case .dance, .socialDance, .cardioDance: ("Dance", "figure.dance", false)
        case .pilates: ("Pilates", "figure.pilates", false)
        case .stairClimbing, .stairs: ("Stairs", "figure.stairs", false)
        case .mindAndBody, .flexibility: ("Mobility", "figure.flexibility", false)
        default: ("Workout", "figure.mixed.cardio", false)
        }
    }
}

extension HKUnit {
    static let bpm = HKUnit.count().unitDivided(by: .minute())
}
