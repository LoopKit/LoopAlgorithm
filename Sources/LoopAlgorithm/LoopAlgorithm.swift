//
//  LoopAlgorithm.swift
//
//  Created by Pete Schwamb on 6/30/23.
//  Copyright © 2023 LoopKit Authors. All rights reserved.
//

import Foundation

public enum AlgorithmError: Error {
    case missingGlucose
    case glucoseTooOld
    case basalTimelineIncomplete
    case missingSuspendThreshold
    case sensitivityTimelineStartsTooLate
    case sensitivityTimelineEndsTooEarly
    case futureBasalNotAllowed
    /// The carb ratio or sensitivity timeline starts after the oldest carb entry.
    case carbRatioOrSensitivityStartsAfterCarbEntry
}

public struct LoopAlgorithmEffects<CarbStatusType: CarbEntry> {
    public var insulin: [GlucoseEffect]
    public var carbs: [GlucoseEffect]
    public var carbStatus: [CarbStatus<CarbStatusType>]
    public var retrospectiveCorrection: [GlucoseEffect]
    public var momentum: [GlucoseEffect]
    public var insulinCounteraction: [GlucoseEffectVelocity]
    public var retrospectiveGlucoseDiscrepancies: [GlucoseChange]
    /// In mg/dL
    public var totalRetrospectiveCorrectionEffect: Double?

    public init(
        insulin: [GlucoseEffect],
        carbs: [GlucoseEffect],
        carbStatus: [CarbStatus<CarbStatusType>],
        retrospectiveCorrection: [GlucoseEffect],
        momentum: [GlucoseEffect],
        insulinCounteraction: [GlucoseEffectVelocity],
        retrospectiveGlucoseDiscrepancies: [GlucoseChange],
        totalRetrospectiveCorrectionEffect: Double? = nil
    ) {
        self.insulin = insulin
        self.carbs = carbs
        self.carbStatus = carbStatus
        self.retrospectiveCorrection = retrospectiveCorrection
        self.momentum = momentum
        self.insulinCounteraction = insulinCounteraction
        self.retrospectiveGlucoseDiscrepancies = retrospectiveGlucoseDiscrepancies
        self.totalRetrospectiveCorrectionEffect = totalRetrospectiveCorrectionEffect
    }
}

extension LoopAlgorithmEffects<FixtureCarbEntry>: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.insulin = try container.decode([GlucoseEffect].self, forKey: .insulin)
        self.carbs = try container.decode([GlucoseEffect].self, forKey: .carbs)
        self.carbStatus = try container.decode([CarbStatus<FixtureCarbEntry>].self, forKey: .carbStatus)
        self.retrospectiveCorrection = try container.decode([GlucoseEffect].self, forKey: .retrospectiveCorrection)
        self.momentum = try container.decode([GlucoseEffect].self, forKey: .momentum)
        self.insulinCounteraction = try container.decode([GlucoseEffectVelocity].self, forKey: .insulinCounteraction)
        self.retrospectiveGlucoseDiscrepancies = try container.decode([GlucoseChange].self, forKey: .retrospectiveGlucoseDiscrepancies)

        self.totalRetrospectiveCorrectionEffect = try container.decodeIfPresent(Double.self, forKey: .totalRetrospectiveCorrectionEffect)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(insulin, forKey: .insulin)
        try container.encode(carbs, forKey: .carbs)
        try container.encode(carbStatus, forKey: .carbStatus)
        try container.encode(retrospectiveCorrection, forKey: .retrospectiveCorrection)
        try container.encode(momentum, forKey: .momentum)
        try container.encode(insulinCounteraction, forKey: .insulinCounteraction)
        try container.encode(retrospectiveGlucoseDiscrepancies, forKey: .retrospectiveGlucoseDiscrepancies)
        try container.encodeIfPresent(totalRetrospectiveCorrectionEffect, forKey: .totalRetrospectiveCorrectionEffect)
    }

    private enum CodingKeys: String, CodingKey {
        case insulin
        case carbs
        case carbStatus
        case retrospectiveCorrection
        case momentum
        case insulinCounteraction
        case retrospectiveGlucoseDiscrepancies
        case totalRetrospectiveCorrectionEffect
    }
}


public struct AlgorithmEffectsOptions: OptionSet, Sendable {
    public let rawValue: UInt8

    public static let carbs            = AlgorithmEffectsOptions(rawValue: 1 << 0)
    public static let insulin          = AlgorithmEffectsOptions(rawValue: 1 << 1)
    public static let momentum         = AlgorithmEffectsOptions(rawValue: 1 << 2)
    public static let retrospection    = AlgorithmEffectsOptions(rawValue: 1 << 3)

    public static let all: AlgorithmEffectsOptions = [.carbs, .insulin, .momentum, .retrospection]

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }
}

public struct LoopPrediction<CarbStatusType: CarbEntry> {
    public var glucose: [PredictedGlucoseValue]
    public var effects: LoopAlgorithmEffects<CarbStatusType>
    public var dosesRelativeToBasal: [BasalRelativeDose]
    public var activeInsulin: Double?
    public var activeCarbs: Double?
}

public struct Algorithm {
    /// Percentage of recommended dose to apply as bolus when using automatic bolus dosing strategy
    static public let defaultBolusPartialApplicationFactor = 0.4

    /// The duration of recommended temp basals
    static public let tempBasalDuration = TimeInterval(minutes: 30)

    /// The amount of time since a given date that input data should be considered valid
    public static let inputDataRecencyInterval = TimeInterval(minutes: 15)

    /// Calculates the needed interval for insulin sensitivity to run the algorithm
    /// - Parameters:
    ///   - doses: The active doses affecting the forecast
    ///   - glucoseHistoryStart: The start date of glucose history
    ///   - recommendationEffectInterval:The interval covering effects of a recommended dose
    public static func timelineIntervalForSensitivity<DoseType: InsulinDose>(
        doses: [DoseType],
        glucoseHistoryStart: Date,
        recommendationEffectInterval: DateInterval
    ) -> DateInterval {
        return (doses.effectsInterval() ?? DateInterval(start: glucoseHistoryStart, end: glucoseHistoryStart))
            .extendedToInclude(glucoseHistoryStart)
            .extendedToInclude(recommendationEffectInterval)
            .extendedForSimulation()
    }

    /// Generates a forecast predicting glucose.
    /// Outputs may be incomplete, if there are issues with the provided data, but as many intermediate derived fields as can be computed, will be computed.
    ///
    /// - Parameters:
    ///   - start: The starting time of the glucose prediction.
    ///   - glucoseHistory: History of glucose values: t-10h to t. Must include at least one value.
    ///   - doses: History of insulin doses: t-16h to t
    ///   - carbEntries: History of carb entries: t-10h to t
    ///   - basal: Scheduled basal rate timeline: t-16h to t
    ///   - sensitivityMgdlPerUnit: Insulin sensitivity timeline in mg/dL per unit: t-16h to t
    ///   - carbRatio: Carb ratio timeline in grams per unit: t-10h to t+6h
    ///   - targetMgdl: Correction range timeline in mg/dL. Used only for the integral-correction clamp when `emulation.integralRCClamp` is enabled; may be empty otherwise.
    ///   - algorithmEffectsOptions: Which effects to include when combining effects to generate glucose prediction
    ///   - useIntegralRetrospectiveCorrection: If true, the prediction will use Integral Retrospection. If false, will use traditional Retrospective Correction
    ///   - includingPositiveVelocityAndRC: If false, only net negative momentum and RC effects will used.
    ///   - useMidAbsorptionISF: If true, each dose's effect follows the sensitivity timeline over its absorption instead of using the sensitivity at delivery.
    ///   - carbAbsorptionModel: A model conforming to CarbAbsorptionComputable that is used for computing carb absorption over time.
    ///   - gradualTransitionsThreshold: Largest jump in mg/dL between consecutive glucose readings for retrospective correction to apply.
    ///   - momentumVelocityMaximumMgdlPerMinute: Limit on the momentum effect, in mg/dL per minute
    ///   - emulation: Options for reproducing earlier deployed algorithm behavior; the default emulates nothing.
    ///   - experiments: Algorithm experiments to apply; the empty set is standard LoopAlgorithm.
    /// - Returns: A LoopPrediction struct containing the predicted glucose and the computed intermediate effects used to make the prediction
    ///
    public static func generatePrediction<CarbType, GlucoseType, InsulinDoseType>(
        start: Date,
        glucoseHistory: [GlucoseType],
        doses: [InsulinDoseType],
        carbEntries: [CarbType],
        basal: [AbsoluteScheduleValue<Double>],
        sensitivityMgdlPerUnit: [AbsoluteScheduleValue<Double>],
        carbRatio: [AbsoluteScheduleValue<Double>],
        targetMgdl: GlucoseRangeTimeline = [],
        algorithmEffectsOptions: AlgorithmEffectsOptions = .all,
        useIntegralRetrospectiveCorrection: Bool = false,
        includingPositiveVelocityAndRC: Bool = true,
        useMidAbsorptionISF: Bool = false,
        carbAbsorptionModel: CarbAbsorptionComputable = PiecewiseLinearAbsorption(),
        gradualTransitionsThreshold: Double? = 40.0,
        momentumVelocityMaximumMgdlPerMinute: Double? = nil,
        emulation: AlgorithmEmulationOptions = AlgorithmEmulationOptions(),
        experiments: Set<ExperimentOption> = []
    ) -> LoopPrediction<CarbType> where CarbType: CarbEntry, GlucoseType: GlucoseSampleValue, InsulinDoseType: InsulinDose {
        generatePrediction(
            start: start,
            glucoseHistory: glucoseHistory,
            doses: doses,
            carbEntries: carbEntries,
            basal: basal,
            sensitivity: sensitivityMgdlPerUnit.mgdlQuantities,
            carbRatio: carbRatio,
            target: targetMgdl.quantities,
            algorithmEffectsOptions: algorithmEffectsOptions,
            useIntegralRetrospectiveCorrection: useIntegralRetrospectiveCorrection,
            includingPositiveVelocityAndRC: includingPositiveVelocityAndRC,
            useMidAbsorptionISF: useMidAbsorptionISF,
            carbAbsorptionModel: carbAbsorptionModel,
            gradualTransitionsThreshold: gradualTransitionsThreshold,
            momentumVelocityMaximum: momentumVelocityMaximumMgdlPerMinute.map { LoopQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: $0) },
            emulation: emulation,
            experiments: experiments
        )
    }

    static func generatePrediction<CarbType, GlucoseType, InsulinDoseType>(
        start: Date,
        glucoseHistory: [GlucoseType],
        doses: [InsulinDoseType],
        carbEntries: [CarbType],
        basal: [AbsoluteScheduleValue<Double>],
        sensitivity: [AbsoluteScheduleValue<LoopQuantity>],
        carbRatio: [AbsoluteScheduleValue<Double>],
        target: QuantityRangeTimeline = [],
        algorithmEffectsOptions: AlgorithmEffectsOptions = .all,
        useIntegralRetrospectiveCorrection: Bool = false,
        includingPositiveVelocityAndRC: Bool = true,
        useMidAbsorptionISF: Bool = false,
        carbAbsorptionModel: CarbAbsorptionComputable = PiecewiseLinearAbsorption(),
        gradualTransitionsThreshold: Double? = 40.0,
        momentumVelocityMaximum: LoopQuantity? = nil,
        emulation: AlgorithmEmulationOptions = AlgorithmEmulationOptions(),
        experiments: Set<ExperimentOption> = []
    ) -> LoopPrediction<CarbType> where CarbType: CarbEntry, GlucoseType: GlucoseSampleValue, InsulinDoseType: InsulinDose {

        var prediction: [PredictedGlucoseValue] = []
        var insulinEffects: [GlucoseEffect] = []
        var carbEffects: [GlucoseEffect] = []
        var retrospectiveCorrectionEffects: [GlucoseEffect] = []
        var momentumEffects: [GlucoseEffect] = []
        var insulinCounteractionEffects: [GlucoseEffectVelocity] = []
        var retrospectiveGlucoseDiscrepanciesSummed: [GlucoseChange] = []
        var totalRetrospectiveCorrectionEffect: LoopQuantity?
        var activeInsulin: Double?
        var activeCarbs: Double?
        //var carbStatus: [CarbStatus] = []
        var dosesRelativeToBasal: [BasalRelativeDose] = []

        // Ensure basal history covers doses
        let doseStart = doses.first?.startDate ?? start
        if !basal.isEmpty, basal.first!.startDate <= doseStart {
            // Overlay basal history on basal doses, splitting doses to get amount delivered relative to basal
            dosesRelativeToBasal = doses.annotated(with: basal)

            activeInsulin = dosesRelativeToBasal.insulinOnBoard(at: start, useLegacyIntegration: emulation.legacyBasalIOB)

            var insulinEffectsInterval = dosesRelativeToBasal.effectsInterval() ?? DateInterval(start: start, end: start)

            // Extend range of insulin effects to cover glucose, if needed
            if let glucoseStart = glucoseHistory.first?.startDate, glucoseStart < insulinEffectsInterval.start {
                insulinEffectsInterval = insulinEffectsInterval.extendedToInclude(glucoseStart)
            }

            if let glucoseEnd = glucoseHistory.last?.endDate, glucoseEnd > insulinEffectsInterval.end {
                insulinEffectsInterval = insulinEffectsInterval.extendedToInclude(glucoseEnd)
            }

            if useMidAbsorptionISF {
                insulinEffects = dosesRelativeToBasal.glucoseEffectsMidAbsorptionISF(
                    insulinSensitivityHistory: sensitivity,
                    from: insulinEffectsInterval.start,
                    to: insulinEffectsInterval.end)
            } else {
                insulinEffects = dosesRelativeToBasal.glucoseEffects(
                    insulinSensitivityHistory: sensitivity,
                    from: insulinEffectsInterval.start,
                    to: insulinEffectsInterval.end)
            }

            // ICE
            insulinCounteractionEffects = glucoseHistory.counteractionEffects(to: insulinEffects)
        } else {
            activeInsulin = 0
        }

        // Carb Effects
        let carbStatus = carbEntries.map(
            to: insulinCounteractionEffects,
            carbRatio: carbRatio,
            insulinSensitivity: sensitivity
        )

        carbEffects = carbStatus.dynamicGlucoseEffects(
            from: start.addingTimeInterval(-IntegralRetrospectiveCorrection.retrospectionInterval),
            carbRatios: carbRatio,
            insulinSensitivities: sensitivity,
            absorptionModel: carbAbsorptionModel
        )

        activeCarbs = carbStatus.dynamicCarbsOnBoard(at: start, absorptionModel: carbAbsorptionModel)

        // RC
        let retrospectiveGlucoseDiscrepancies = insulinCounteractionEffects.subtracting(carbEffects)
        retrospectiveGlucoseDiscrepanciesSummed = retrospectiveGlucoseDiscrepancies.combinedSums(of: LoopMath.retrospectiveCorrectionGroupingInterval * 1.01)

        let rc: RetrospectiveCorrection

        // Experiments (no-ops when `experiments` is empty): the post-low rise-cut weights the rising side of
        // retrospective correction while its gate is open.
        var rcRiseScale = 1.0
        if let cut = ExperimentParameters(experiments: experiments, volatilityBaseline: nil).postLowRiseCut,
           cut.isActive(glucoseHistory: glucoseHistory) {
            rcRiseScale = cut.riseScale
        }

        if useIntegralRetrospectiveCorrection || experiments.contains(.integralRetrospectiveCorrection) {
            rc = IntegralRetrospectiveCorrection(
                effectDuration: LoopMath.retrospectiveCorrectionEffectDuration,
                maxCorrectionVelocity: emulation.disableIRCVelocityCeiling ? nil : IntegralRetrospectiveCorrection.defaultMaxCorrectionVelocity,
                useLegacyDecay: emulation.legacyRCDecay,
                riseScale: rcRiseScale
            )
        } else {
            rc = StandardRetrospectiveCorrection(
                effectDuration: LoopMath.retrospectiveCorrectionEffectDuration,
                useLegacyDecay: emulation.legacyRCDecay,
                riseScale: rcRiseScale)
        }

        if let latestGlucose = glucoseHistory.last {
            var integralClamp: IntegralRCClampSettings?
            if emulation.integralRCClamp,
               let isf = sensitivity.closestPrior(to: start)?.value,
               let basalRate = basal.closestPrior(to: start)?.value,
               let correctionRange = target.closestPrior(to: start)?.value
            {
                integralClamp = IntegralRCClampSettings(insulinSensitivity: isf, basalRate: basalRate, correctionRange: correctionRange)
            }

            // A fingerstick is usually entered because the CGM is in doubt, so the CGM readings
            // before it don't add a trend or a retrospective correction to the forecast.
            let usesGlucoseHistoryEffects = !latestGlucose.wasUserEntered

            if usesGlucoseHistoryEffects {
                retrospectiveCorrectionEffects = rc.computeEffect(
                    startingAt: latestGlucose,
                    retrospectiveGlucoseDiscrepanciesSummed: retrospectiveGlucoseDiscrepanciesSummed,
                    recencyInterval: TimeInterval(minutes: 15),
                    integralClamp: integralClamp,
                    retrospectiveCorrectionGroupingInterval: LoopMath.retrospectiveCorrectionGroupingInterval
                )
                totalRetrospectiveCorrectionEffect = rc.totalGlucoseCorrectionEffect
            }

            var effects = [[GlucoseEffect]]()

            if algorithmEffectsOptions.contains(.carbs) {
                effects.append(carbEffects)
            }

            if algorithmEffectsOptions.contains(.insulin) {
                effects.append(insulinEffects)
            }

            if usesGlucoseHistoryEffects, algorithmEffectsOptions.contains(.retrospection) {
                // Check if glucose data is smooth enough for RC
                // Use the same input window as retrospective correction             
                var useRC: Bool = true

                // Don't apply RC if glucose has large jumps
                let rcTransitionData = glucoseHistory.filterDateRange(
                    start.addingTimeInterval(-LoopMath.retrospectiveCorrectionGroupingInterval), 
                    start
                )   

                if !emulation.noGradualTransitionsGate,
                   !rcTransitionData.hasGradualTransitions(gradualTransitionThreshold: gradualTransitionsThreshold ?? 40.0) {
                    useRC = false
                }

                // Don't apply positive RC if that setting is disabled
                if !includingPositiveVelocityAndRC, 
                    let netRC = retrospectiveCorrectionEffects.netEffect(), 
                    netRC.quantity.doubleValue(for: .milligramsPerDeciliter) > 0 {
                        useRC = false
                    }
                
                if useRC {
                    effects.append(retrospectiveCorrectionEffects)
                }
            }

            // Glucose Momentum
            var useMomentum: Bool = true
            if usesGlucoseHistoryEffects, algorithmEffectsOptions.contains(.momentum) {
                let momentumInputData = glucoseHistory.filterDateRange(start.addingTimeInterval(-GlucoseMath.momentumDataInterval), start)
                momentumEffects = momentumInputData.linearMomentumEffect(velocityMaximum: momentumVelocityMaximum)
                if !includingPositiveVelocityAndRC, let netMomentum = momentumEffects.netEffect(), netMomentum.quantity.doubleValue(for: .milligramsPerDeciliter) > 0 {
                    // positive momentum is turned off
                    useMomentum = false
                }
            } else {
                useMomentum = false
            }

            prediction = LoopMath.predictGlucose(
                startingAt: latestGlucose,
                momentum: useMomentum ? momentumEffects : [],
                effects: effects
            )

            // Dosing requires prediction entries at least as long as the insulin model duration.
            // If our prediction is shorter than that, then extend it here.
            let finalDate = start.addingTimeInterval(InsulinMath.defaultInsulinActivityDuration)
            if let last = prediction.last, last.startDate < finalDate {
                prediction.append(PredictedGlucoseValue(startDate: finalDate, quantity: last.quantity))
            }
        }

        return LoopPrediction(
            glucose: prediction,
            effects: LoopAlgorithmEffects(
                insulin: insulinEffects,
                carbs: carbEffects,
                carbStatus: carbStatus,
                retrospectiveCorrection: retrospectiveCorrectionEffects,
                momentum: momentumEffects,
                insulinCounteraction: insulinCounteractionEffects,
                retrospectiveGlucoseDiscrepancies: retrospectiveGlucoseDiscrepanciesSummed,
                totalRetrospectiveCorrectionEffect: totalRetrospectiveCorrectionEffect?.doubleValue(for: .milligramsPerDeciliter)
            ),
            dosesRelativeToBasal: dosesRelativeToBasal,
            activeInsulin: activeInsulin,
            activeCarbs: activeCarbs
        )
    }

    /// Generates a forecast using pre-annotated insulin data.
    ///
    /// This overload is optimised for multi-step historical sweeps where the
    /// same dose history is evaluated at many consecutive time points.  By
    /// accepting a `PrecomputedInsulinInput` the caller can:
    ///
    ///   1. **Skip `annotated(with: basal)`** — the most expensive per-step
    ///      operation (~O(doses × basalSegments)).  Annotate the full window
    ///      once with `PrecomputedInsulinInput.build(...)`, then slice
    ///      `annotatedDoses` to the lookback window for each call.
    ///
    ///   2. **Skip `glucoseEffects(...)`** — when `precomputedInsulin.insulinEffects`
    ///      is non-nil the function clips the pre-built effect timeline to the
    ///      needed range instead of recomputing from scratch.  This is only
    ///      valid when ISF does not change between steps (i.e. you are NOT
    ///      sweeping ISF multipliers).
    ///
    /// All other effects (carbs, RC, momentum) are computed normally.
    ///
    /// - Parameters:
    ///   - start: The starting time of the glucose prediction.
    ///   - glucoseHistory: History of glucose values: t-10h to t.
    ///   - precomputedInsulin: Pre-annotated dose data for this step.  Caller
    ///     must slice `annotatedDoses` to `[t - insulinLookback, t]` (or
    ///     `[t - lookback, t + 6h]` for future-insulin mode).
    ///   - carbEntries: History of carb entries.
    ///   - sensitivityMgdlPerUnit: ISF timeline in mg/dL per unit — still required for carb + RC effects.
    ///   - carbRatio: Carb ratio timeline in grams per unit.
    ///   - targetMgdl: Correction range timeline in mg/dL. Used only for the integral-correction clamp when `emulation.integralRCClamp` is enabled; may be empty otherwise.
    ///   - scheduledBasalRate: Scheduled basal rate in U/h at `start`, for the integral-correction clamp.
    ///   - algorithmEffectsOptions: Which effects to include.
    ///   - useIntegralRetrospectiveCorrection: Use integral RC.
    ///   - includingPositiveVelocityAndRC: Include positive velocity/RC.
    ///   - useMidAbsorptionISF: Use mid-absorption ISF (ignored when
    ///     `precomputedInsulin.insulinEffects` is non-nil).
    ///   - carbAbsorptionModel: Carb absorption model.
    ///   - gradualTransitionsThreshold: RC smoothness gate (default 40 mg/dL).
    ///   - momentumVelocityMaximumMgdlPerMinute: Limit on the momentum effect, in mg/dL per minute.
    ///   - emulation: Options for reproducing earlier deployed algorithm behavior; the default emulates nothing.
    /// - Returns: A `LoopPrediction` struct.  `dosesRelativeToBasal` is
    ///   populated from `precomputedInsulin.annotatedDoses`.
    public static func generatePrediction<CarbType, GlucoseType>(
        start: Date,
        glucoseHistory: [GlucoseType],
        precomputedInsulin: PrecomputedInsulinInput,
        carbEntries: [CarbType],
        sensitivityMgdlPerUnit: [AbsoluteScheduleValue<Double>],
        carbRatio: [AbsoluteScheduleValue<Double>],
        targetMgdl: GlucoseRangeTimeline = [],
        scheduledBasalRate: Double? = nil,
        algorithmEffectsOptions: AlgorithmEffectsOptions = .all,
        useIntegralRetrospectiveCorrection: Bool = false,
        includingPositiveVelocityAndRC: Bool = true,
        useMidAbsorptionISF: Bool = false,
        carbAbsorptionModel: CarbAbsorptionComputable = PiecewiseLinearAbsorption(),
        gradualTransitionsThreshold: Double? = 40.0,
        momentumVelocityMaximumMgdlPerMinute: Double? = nil,
        emulation: AlgorithmEmulationOptions = AlgorithmEmulationOptions()
    ) -> LoopPrediction<CarbType> where CarbType: CarbEntry, GlucoseType: GlucoseSampleValue {
        generatePrediction(
            start: start,
            glucoseHistory: glucoseHistory,
            precomputedInsulin: precomputedInsulin,
            carbEntries: carbEntries,
            sensitivity: sensitivityMgdlPerUnit.mgdlQuantities,
            carbRatio: carbRatio,
            target: targetMgdl.quantities,
            scheduledBasalRate: scheduledBasalRate,
            algorithmEffectsOptions: algorithmEffectsOptions,
            useIntegralRetrospectiveCorrection: useIntegralRetrospectiveCorrection,
            includingPositiveVelocityAndRC: includingPositiveVelocityAndRC,
            useMidAbsorptionISF: useMidAbsorptionISF,
            carbAbsorptionModel: carbAbsorptionModel,
            gradualTransitionsThreshold: gradualTransitionsThreshold,
            momentumVelocityMaximum: momentumVelocityMaximumMgdlPerMinute.map { LoopQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: $0) },
            emulation: emulation
        )
    }

    static func generatePrediction<CarbType, GlucoseType>(
        start: Date,
        glucoseHistory: [GlucoseType],
        precomputedInsulin: PrecomputedInsulinInput,
        carbEntries: [CarbType],
        sensitivity: [AbsoluteScheduleValue<LoopQuantity>],
        carbRatio: [AbsoluteScheduleValue<Double>],
        target: QuantityRangeTimeline = [],
        scheduledBasalRate: Double? = nil,
        algorithmEffectsOptions: AlgorithmEffectsOptions = .all,
        useIntegralRetrospectiveCorrection: Bool = false,
        includingPositiveVelocityAndRC: Bool = true,
        useMidAbsorptionISF: Bool = false,
        carbAbsorptionModel: CarbAbsorptionComputable = PiecewiseLinearAbsorption(),
        gradualTransitionsThreshold: Double? = 40.0,
        momentumVelocityMaximum: LoopQuantity? = nil,
        emulation: AlgorithmEmulationOptions = AlgorithmEmulationOptions()
    ) -> LoopPrediction<CarbType> where CarbType: CarbEntry, GlucoseType: GlucoseSampleValue {

        let dosesRelativeToBasal = precomputedInsulin.annotatedDoses
        let activeInsulin = dosesRelativeToBasal.insulinOnBoard(at: start, useLegacyIntegration: emulation.legacyBasalIOB)

        // ── Insulin effects ──────────────────────────────────────────────────────
        // Fast path: clip the pre-computed effect timeline to the needed range.
        // Slow path: compute from annotated doses (still faster than the full
        //            overload because annotation is already done).
        let insulinEffects: [GlucoseEffect]
        if let prebuilt = precomputedInsulin.insulinEffects {
            // Use the pre-built effects directly.  Extra entries (outside the
            // needed range) are harmless; counteractionEffects() and
            // predictGlucose() only consume entries within their required window.
            // Pass the full array — callers should pre-build with a generous
            // `effectsTo` covering the full sweep end + activity duration.
            insulinEffects = prebuilt
        } else {
            var effectsInterval = dosesRelativeToBasal.effectsInterval() ?? DateInterval(start: start, end: start)
            if let glucoseStart = glucoseHistory.first?.startDate, glucoseStart < effectsInterval.start {
                effectsInterval = effectsInterval.extendedToInclude(glucoseStart)
            }
            if let glucoseEnd = glucoseHistory.last?.endDate, glucoseEnd > effectsInterval.end {
                effectsInterval = effectsInterval.extendedToInclude(glucoseEnd)
            }
            if useMidAbsorptionISF {
                insulinEffects = dosesRelativeToBasal.glucoseEffectsMidAbsorptionISF(
                    insulinSensitivityHistory: sensitivity,
                    from: effectsInterval.start,
                    to: effectsInterval.end
                )
            } else {
                insulinEffects = dosesRelativeToBasal.glucoseEffects(
                    insulinSensitivityHistory: sensitivity,
                    from: effectsInterval.start,
                    to: effectsInterval.end
                )
            }
        }

        // ── ICE, carbs, RC, momentum — identical to the standard overload ────────
        let insulinCounteractionEffects = glucoseHistory.counteractionEffects(to: insulinEffects)

        let carbStatus = carbEntries.map(
            to: insulinCounteractionEffects,
            carbRatio: carbRatio,
            insulinSensitivity: sensitivity
        )
        let carbEffects = carbStatus.dynamicGlucoseEffects(
            from: start.addingTimeInterval(-IntegralRetrospectiveCorrection.retrospectionInterval),
            carbRatios: carbRatio,
            insulinSensitivities: sensitivity,
            absorptionModel: carbAbsorptionModel
        )
        let activeCarbs = carbStatus.dynamicCarbsOnBoard(at: start, absorptionModel: carbAbsorptionModel)

        let retrospectiveGlucoseDiscrepancies = insulinCounteractionEffects.subtracting(carbEffects)
        let retrospectiveGlucoseDiscrepanciesSummed = retrospectiveGlucoseDiscrepancies
            .combinedSums(of: LoopMath.retrospectiveCorrectionGroupingInterval * 1.01)

        let rc: RetrospectiveCorrection = useIntegralRetrospectiveCorrection
            ? IntegralRetrospectiveCorrection(
                effectDuration: LoopMath.retrospectiveCorrectionEffectDuration,
                maxCorrectionVelocity: emulation.disableIRCVelocityCeiling ? nil : IntegralRetrospectiveCorrection.defaultMaxCorrectionVelocity,
                useLegacyDecay: emulation.legacyRCDecay
            )
            : StandardRetrospectiveCorrection(effectDuration: LoopMath.retrospectiveCorrectionEffectDuration, useLegacyDecay: emulation.legacyRCDecay)

        var prediction: [PredictedGlucoseValue] = []
        var retrospectiveCorrectionEffects: [GlucoseEffect] = []
        var momentumEffects: [GlucoseEffect] = []
        var totalRetrospectiveCorrectionEffect: LoopQuantity?

        if let latestGlucose = glucoseHistory.last {
            var integralClamp: IntegralRCClampSettings?
            if emulation.integralRCClamp,
               let isf = sensitivity.closestPrior(to: start)?.value,
               let basalRate = scheduledBasalRate,
               let correctionRange = target.closestPrior(to: start)?.value
            {
                integralClamp = IntegralRCClampSettings(insulinSensitivity: isf, basalRate: basalRate, correctionRange: correctionRange)
            }

            let usesGlucoseHistoryEffects = !latestGlucose.wasUserEntered

            if usesGlucoseHistoryEffects {
                retrospectiveCorrectionEffects = rc.computeEffect(
                    startingAt: latestGlucose,
                    retrospectiveGlucoseDiscrepanciesSummed: retrospectiveGlucoseDiscrepanciesSummed,
                    recencyInterval: TimeInterval(minutes: 15),
                    integralClamp: integralClamp,
                    retrospectiveCorrectionGroupingInterval: LoopMath.retrospectiveCorrectionGroupingInterval
                )
                totalRetrospectiveCorrectionEffect = rc.totalGlucoseCorrectionEffect
            }

            var effects = [[GlucoseEffect]]()
            if algorithmEffectsOptions.contains(.carbs)  { effects.append(carbEffects) }
            if algorithmEffectsOptions.contains(.insulin) { effects.append(insulinEffects) }

            if usesGlucoseHistoryEffects, algorithmEffectsOptions.contains(.retrospection) {
                var useRC = true
                let rcTransitionData = glucoseHistory.filterDateRange(
                    start.addingTimeInterval(-LoopMath.retrospectiveCorrectionGroupingInterval),
                    start
                )
                if !emulation.noGradualTransitionsGate,
                   !rcTransitionData.hasGradualTransitions(gradualTransitionThreshold: gradualTransitionsThreshold ?? 40.0) {
                    useRC = false
                }
                if !includingPositiveVelocityAndRC,
                   let netRC = retrospectiveCorrectionEffects.netEffect(),
                   netRC.quantity.doubleValue(for: .milligramsPerDeciliter) > 0 {
                    useRC = false
                }
                if useRC { effects.append(retrospectiveCorrectionEffects) }
            }

            var useMomentum = true
            if usesGlucoseHistoryEffects, algorithmEffectsOptions.contains(.momentum) {
                let momentumInputData = glucoseHistory.filterDateRange(
                    start.addingTimeInterval(-GlucoseMath.momentumDataInterval), start
                )
                momentumEffects = momentumInputData.linearMomentumEffect(velocityMaximum: momentumVelocityMaximum)
                if !includingPositiveVelocityAndRC,
                   let netMomentum = momentumEffects.netEffect(),
                   netMomentum.quantity.doubleValue(for: .milligramsPerDeciliter) > 0 {
                    useMomentum = false
                }
            } else {
                useMomentum = false
            }

            prediction = LoopMath.predictGlucose(
                startingAt: latestGlucose,
                momentum: useMomentum ? momentumEffects : [],
                effects: effects
            )

            let finalDate = start.addingTimeInterval(InsulinMath.defaultInsulinActivityDuration)
            if let last = prediction.last, last.startDate < finalDate {
                prediction.append(PredictedGlucoseValue(startDate: finalDate, quantity: last.quantity))
            }
        }

        return LoopPrediction(
            glucose: prediction,
            effects: LoopAlgorithmEffects(
                insulin: insulinEffects,
                carbs: carbEffects,
                carbStatus: carbStatus,
                retrospectiveCorrection: retrospectiveCorrectionEffects,
                momentum: momentumEffects,
                insulinCounteraction: insulinCounteractionEffects,
                retrospectiveGlucoseDiscrepancies: retrospectiveGlucoseDiscrepanciesSummed,
                totalRetrospectiveCorrectionEffect: totalRetrospectiveCorrectionEffect?.doubleValue(for: .milligramsPerDeciliter)
            ),
            dosesRelativeToBasal: dosesRelativeToBasal,
            activeInsulin: activeInsulin,
            activeCarbs: activeCarbs
        )
    }

    // Helper to generate prediction with LoopPredictionInput struct
    public static func generatePrediction<CarbType, GlucoseType, InsulinDoseType>(input: LoopPredictionInput<CarbType, GlucoseType, InsulinDoseType>) -> LoopPrediction<CarbType> {

        return generatePrediction(
            start: input.glucoseHistory.last?.startDate ?? Date(),
            glucoseHistory: input.glucoseHistory,
            doses: input.doses,
            carbEntries: input.carbEntries,
            basal: input.basal,
            sensitivity: input.sensitivityQuantities,
            carbRatio: input.carbRatio,
            target: input.targetQuantities,
            algorithmEffectsOptions: input.algorithmEffectsOptions,
            useIntegralRetrospectiveCorrection: input.useIntegralRetrospectiveCorrection,
            carbAbsorptionModel: input.carbAbsorptionModel.model,
            gradualTransitionsThreshold: input.gradualTransitionsThreshold,
            emulation: input.emulation ?? AlgorithmEmulationOptions()
        )
    }

    /// The automatic-bolus application factor: the glucose-based factor when that experiment is on (keyed on
    /// current glucose and the lower correction target in effect now), else the input's constant.
    static func automaticBolusApplicationFactor(input: any AlgorithmInput, currentGlucose: some GlucoseSampleValue) -> Double {
        if input.experiments.contains(.glucoseBasedApplicationFactor),
           let correctionRange = input.targetQuantities.closestPrior(to: input.predictionStart)?.value
        {
            return GlucoseBasedApplicationFactor.factor(
                glucose: currentGlucose.quantity.doubleValue(for: .milligramsPerDeciliter),
                lowerTarget: correctionRange.lowerBound.doubleValue(for: .milligramsPerDeciliter))
        }
        return input.automaticBolusApplicationFactor ?? defaultBolusPartialApplicationFactor
    }

    // Computes an amount of insulin to correct the given prediction
    static func insulinCorrection(
        prediction: [PredictedGlucoseValue],
        at deliveryDate: Date,
        target: QuantityRangeTimeline,
        suspendThreshold: LoopQuantity,
        sensitivity: [AbsoluteScheduleValue<LoopQuantity>],
        insulinModel: InsulinModel
    ) -> InsulinCorrection {
        return prediction.insulinCorrection(
            to: target,
            at: deliveryDate,
            suspendThreshold: suspendThreshold,
            insulinSensitivity: sensitivity,
            model: insulinModel)
    }

    // Computes a 30 minute temp basal dose to correct the given prediction
    static func recommendTempBasal(
        for correction: InsulinCorrection,
        neutralBasalRate: Double,
        activeInsulin: Double,
        maxBolus: Double,
        maxBasalRate: Double,
        maxActiveInsulin: Double
    ) -> TempBasalRecommendation {

        var maxBasalRate = maxBasalRate

        // TODO: Allow `highBasalThreshold` to be a configurable setting
        if case .aboveRange(min: let min, correcting: _, minTarget: let highBasalThreshold, units: _) = correction,
            min.quantity < highBasalThreshold
        {
            maxBasalRate = neutralBasalRate
        }

        // Enforce max active insulin
        let activeInsulinHeadroom = maxActiveInsulin - activeInsulin

        let maxThirtyMinuteRateToKeepActiveInsulinBelowLimit = activeInsulinHeadroom * (TimeInterval.hours(1) / tempBasalDuration) + neutralBasalRate  // 30 minutes of a U/hr rate
        maxBasalRate = Swift.min(maxThirtyMinuteRateToKeepActiveInsulinBelowLimit, maxBasalRate)

        return correction.asTempBasal(
            neutralBasalRate: neutralBasalRate,
            maxBasalRate: maxBasalRate,
            duration: tempBasalDuration
        )
    }

    // Computes a bolus or low-temp basal dose to correct the given prediction
    static func recommendAutomaticDose(
        for correction: InsulinCorrection,
        applicationFactor: Double,
        neutralBasalRate: Double,
        activeInsulin: Double,
        maxBolus: Double,
        maxBasalRate: Double,
        maxActiveInsulin: Double
    ) -> AutomaticDoseRecommendation {


        let deliveryHeadroom = max(0, maxActiveInsulin - activeInsulin)

        var deliveryMax = min(maxBolus * applicationFactor, deliveryHeadroom)

        if case .aboveRange(min: let min, correcting: _, minTarget: let minTarget, units: _) = correction,
            min.quantity < minTarget
        {
            deliveryMax = 0
        }

        let temp: TempBasalRecommendation = correction.asTempBasal(
            neutralBasalRate: neutralBasalRate,
            maxBasalRate: neutralBasalRate,
            duration: .minutes(30)
        )

        let bolusUnits = correction.asPartialBolus(
            partialApplicationFactor: applicationFactor,
            maxBolusUnits: deliveryMax
        )
        
        return AutomaticDoseRecommendation(basalAdjustment: temp, direction: .from(correction: correction), bolusUnits: bolusUnits)
    }

    // Computes a manual bolus to correct the given prediction
    static func recommendManualBolus(
        for correction: InsulinCorrection,
        maxBolus: Double,
        currentGlucose: GlucoseSampleValue,
        target: QuantityRangeTimeline
    ) -> ManualBolusRecommendation {
        var bolus = correction.asManualBolus(maxBolus: maxBolus)

        if let targetAtCurrentGlucose = target.closestPrior(to: currentGlucose.startDate),
           currentGlucose.quantity < targetAtCurrentGlucose.value.lowerBound
        {
            bolus.notice = .currentGlucoseBelowTarget(glucose: SimpleGlucoseValue(currentGlucose))
        }

        return bolus
    }

    struct CheckedInput {
        var latestGlucose: any GlucoseSampleValue
        var forecastEnd: Date
        var scheduledBasalRate: Double
        var suspendThreshold: LoopQuantity
    }

    /// The checks every run makes before forecasting, and the values they read.
    static func checkedInput<LoopAlgorithmInputType: AlgorithmInput>(_ input: LoopAlgorithmInputType) throws -> CheckedInput {
        let correctionTargets = input.targetQuantities
        let suspendThresholdSetting = input.suspendThresholdQuantity

        guard let latestGlucose = input.glucoseHistory.last else {
            throw AlgorithmError.missingGlucose
        }

        guard input.predictionStart.timeIntervalSince(latestGlucose.startDate) < inputDataRecencyInterval else {
            throw AlgorithmError.glucoseTooOld
        }

        // When running the algorithm for automated dosing, future basal should not be included
        if let basalEnd = input.doses.filter({ $0.deliveryType == .basal }).map({ $0.endDate }).max() {
            guard !input.recommendationType.automated || basalEnd <= input.predictionStart else {
                throw AlgorithmError.futureBasalNotAllowed
            }
        }

        let forecastEnd = input.predictionStart.addingTimeInterval(input.recommendationInsulinModel.effectDuration).dateCeiledToTimeInterval(GlucoseMath.defaultDelta)

        try validateSensitivityTimeline(for: input)

        // Make sure carb ratio and ISF cover every carb entry
        if let oldestCarbEntry = input.carbEntries.map({ $0.startDate }).min() {
            guard
                let carbRatioStart = input.carbRatio.first?.startDate, carbRatioStart <= oldestCarbEntry,
                let sensitivityStart = input.sensitivityMgdlPerUnit.first?.startDate, sensitivityStart <= oldestCarbEntry
            else {
                throw AlgorithmError.carbRatioOrSensitivityStartsAfterCarbEntry
            }
        }

        // Make sure Basal covers needed timeline
        guard let scheduledBasalRate = input.basal.closestPrior(to: input.predictionStart)?.value else {
            throw AlgorithmError.basalTimelineIncomplete
        }

        guard let suspendThreshold = suspendThresholdSetting ?? correctionTargets.closestPrior(to: input.predictionStart)?.value.lowerBound else {
            throw AlgorithmError.missingSuspendThreshold
        }

        return CheckedInput(latestGlucose: latestGlucose, forecastEnd: forecastEnd, scheduledBasalRate: scheduledBasalRate, suspendThreshold: suspendThreshold)
    }

    /// The forecast a run makes at `sensitivity`.
    static func forecast<LoopAlgorithmInputType: AlgorithmInput>(
        input: LoopAlgorithmInputType,
        sensitivity: [AbsoluteScheduleValue<LoopQuantity>]
    ) -> LoopPrediction<LoopAlgorithmInputType.CarbType> {
        generatePrediction(
            start: input.predictionStart,
            glucoseHistory: input.glucoseHistory,
            doses: input.doses,
            carbEntries: input.carbEntries,
            basal: input.basal,
            sensitivity: sensitivity,
            carbRatio: input.carbRatio,
            target: input.targetQuantities,
            algorithmEffectsOptions: .all,
            useIntegralRetrospectiveCorrection: input.useIntegralRetrospectiveCorrection,
            includingPositiveVelocityAndRC: input.includePositiveVelocityAndRC,
            useMidAbsorptionISF: input.useMidAbsorptionISF,
            carbAbsorptionModel: input.carbAbsorptionModel.model,
            gradualTransitionsThreshold: input.gradualTransitionsThreshold,
            emulation: input.emulation ?? AlgorithmEmulationOptions(),
            experiments: input.experiments
        )
    }

    /// The slow retrospective correction level from the forecast at the scheduled sensitivity.
    static func slowRetrospectiveCorrectionLevel<LoopAlgorithmInputType: AlgorithmInput>(
        prediction: LoopPrediction<LoopAlgorithmInputType.CarbType>,
        input: LoopAlgorithmInputType,
        parameters: ExperimentParameters.SlowRetrospectiveCorrection
    ) -> Double {
        let windowStart = input.predictionStart.addingTimeInterval(-parameters.window)
        let carbEffects = prediction.effects.carbStatus.dynamicGlucoseEffects(
            from: windowStart.addingTimeInterval(-GlucoseMath.defaultDelta),
            carbRatios: input.carbRatio,
            insulinSensitivities: input.sensitivityQuantities,
            absorptionModel: input.carbAbsorptionModel.model)
        return slowRetrospectiveCorrectionLevel(
            counteraction: prediction.effects.insulinCounteraction, carbEffects: carbEffects,
            now: input.predictionStart, parameters: parameters)
    }

    /// The `slowRetrospectiveCorrection` experiment's level for `input`, to pass to later runs as
    /// `AlgorithmInput.slowRetrospectiveCorrectionLevel`. `input` must hold the experiment's whole window
    /// (72 hours of glucose, with the doses and carbs that explain it). Nil when the experiment is not
    /// enabled; throws what `run(input:)` would fail with.
    public static func slowRetrospectiveCorrectionLevel<LoopAlgorithmInputType: AlgorithmInput>(input: LoopAlgorithmInputType) throws -> Double? {
        guard let parameters = ExperimentParameters(experiments: input.experiments, volatilityBaseline: nil).slowRetrospectiveCorrection else {
            return nil
        }
        _ = try checkedInput(input)
        let prediction = forecast(input: input, sensitivity: input.sensitivityQuantities)
        return slowRetrospectiveCorrectionLevel(prediction: prediction, input: input, parameters: parameters)
    }

    /// Runs the algorithm: forecasts glucose and recommends a dose.
    ///
    /// Inputs are plain numbers in fixed units: glucose and targets in mg/dL, sensitivity in mg/dL per unit,
    /// carbs in grams, carb ratio in grams per unit, insulin in units and rates in U/h. See `AlgorithmInput`.
    ///
    /// - Parameter input: The glucose, dose and carb history, therapy settings and options.
    /// - Returns: The forecast, the effects behind it, and the recommendation or the error that prevented one.
    public static func run<LoopAlgorithmInputType: AlgorithmInput>(input: LoopAlgorithmInputType) -> AlgorithmOutput<LoopAlgorithmInputType.CarbType> {

        let scheduledSensitivity = input.sensitivityQuantities
        let correctionTargets = input.targetQuantities
        let suspendThresholdSetting = input.suspendThresholdQuantity

        var prediction = LoopPrediction(
            glucose: [],
            effects: LoopAlgorithmEffects(
                insulin: [],
                carbs: [],
                carbStatus: [CarbStatus<LoopAlgorithmInputType.CarbType>](),
                retrospectiveCorrection: [],
                momentum: [],
                insulinCounteraction: [],
                retrospectiveGlucoseDiscrepancies: []
            ),
            dosesRelativeToBasal: []
        )

        // Now validate/recommend
        let result: Result<LoopAlgorithmDoseRecommendation,Error>
        var guardAndRunway: GuardAndRunwayOutput?
        var slowRetrospectiveCorrection: SlowRetrospectiveCorrectionOutput?

        do {
            let checked = try checkedInput(input)
            let latestGlucose = checked.latestGlucose
            let forecastEnd = checked.forecastEnd
            let scheduledBasalRate = checked.scheduledBasalRate
            let suspendThreshold = checked.suspendThreshold

            func predict(sensitivity: [AbsoluteScheduleValue<LoopQuantity>]) -> LoopPrediction<LoopAlgorithmInputType.CarbType> {
                forecast(input: input, sensitivity: sensitivity)
            }
            prediction = predict(sensitivity: scheduledSensitivity)

            // Experiment adjustments before dosing (no-ops when `experiments` is empty).
            let experimentParameters = ExperimentParameters(
                experiments: input.experiments,
                volatilityBaseline: input.experiments.contains(.guardAndRunway)
                    ? (input.volatilityBaseline ?? GlucoseVolatility.baseline(input.glucoseHistory)) : nil)

            // Slow retrospective correction: the level comes from the forecast at the scheduled ISF; the run
            // then uses ISF × multiplier throughout.
            var sensitivity = scheduledSensitivity
            if let slow = experimentParameters.slowRetrospectiveCorrection {
                let level = input.slowRetrospectiveCorrectionLevel
                    ?? slowRetrospectiveCorrectionLevel(prediction: prediction, input: input, parameters: slow)
                let multiplier = slowRetrospectiveCorrectionMultiplier(level: level, parameters: slow)
                slowRetrospectiveCorrection = SlowRetrospectiveCorrectionOutput(level: level, multiplier: multiplier)
                if multiplier != 1 {
                    sensitivity = sensitivityScaled(scheduledSensitivity, by: multiplier)
                    prediction = predict(sensitivity: sensitivity)
                }
            }

            // The runway reserve reads the forecast without the volatility band; its band term is its own.
            let volatility: Double? = experimentParameters.needsVolatility ? GlucoseVolatility.sigma5(input.glucoseHistory) : nil
            var runwayShift = 0.0
            if let reserve = experimentParameters.runwayReserve, let volatility,
               let sensitivity = sensitivity.closestPrior(to: input.predictionStart)?.value,
               let target = correctionTargets.closestPrior(to: input.predictionStart)?.value
            {
                let unit = LoopUnit.milligramsPerDeciliter
                runwayShift = runwayAimShift(
                    prediction: prediction.glucose, reserve: reserve,
                    currentGlucose: latestGlucose.quantity.doubleValue(for: unit),
                    activeCarbs: prediction.activeCarbs ?? 0, volatility: volatility,
                    sensitivity: sensitivity.doubleValue(for: unit), basalRate: scheduledBasalRate,
                    targetMidpoint: 0.5 * (target.lowerBound.doubleValue(for: unit) + target.upperBound.doubleValue(for: unit)),
                    suspendThreshold: suspendThreshold.doubleValue(for: unit),
                    insulinModel: input.recommendationInsulinModel)
            }
            // The volatility band lowers the forecast the low guard sees; the forecast itself is unchanged.
            var guardForecast: [PredictedGlucoseValue]? = nil
            if let band = experimentParameters.volatilityBand, let volatility {
                let bandApplied = !(band.carbGate && (prediction.activeCarbs ?? 0) > 0)
                var bandDepth = 0.0
                if bandApplied {
                    let banded = volatilityBanded(prediction.glucose, band: band, volatility: volatility)
                    bandDepth = zip(prediction.glucose, banded).map {
                        $0.quantity.doubleValue(for: .milligramsPerDeciliter) - $1.quantity.doubleValue(for: .milligramsPerDeciliter)
                    }.max() ?? 0
                    guardForecast = banded
                }
                guardAndRunway = GuardAndRunwayOutput(
                    volatility: volatility, bandApplied: bandApplied, bandDepth: bandDepth, runwayShift: runwayShift,
                    postLowRiseCutActive: experimentParameters.postLowRiseCut?.isActive(glucoseHistory: input.glucoseHistory) ?? false,
                    band: band)
            }

            let sensitivityForDosing: [AbsoluteScheduleValue<LoopQuantity>]
            if input.useMidAbsorptionISF {
                sensitivityForDosing = sensitivity
            } else {
                // This sets a single ISF value for the duration of the dose.
                let sensitivityEnd = max(forecastEnd, prediction.effects.insulin.last?.startDate ?? .distantPast)
                let sensitivityAtPredictionStart = sensitivity.first { $0.startDate <= input.predictionStart && $0.endDate >= input.predictionStart }!
                let sensitivityOverPrediction = AbsoluteScheduleValue(
                    startDate: sensitivityAtPredictionStart.startDate,
                    endDate: sensitivityEnd,
                    value: sensitivityAtPredictionStart.value
                )
                sensitivityForDosing = [sensitivityOverPrediction]
            }

            // The runway shift lowers the aim of automatic dosing only; the manual bolus recommendation
            // keeps the user's target.
            let correctionTarget = runwayShift > 0 && input.recommendationType != .manualBolus
                ? targetLowered(correctionTargets, by: runwayShift) : correctionTargets
            var correction = insulinCorrection(
                prediction: prediction.glucose,
                at: input.predictionStart,
                target: correctionTarget,
                suspendThreshold: suspendThreshold,
                sensitivity: sensitivityForDosing,
                insulinModel: input.recommendationInsulinModel)
            if let guardForecast {
                correction = guarded(correction, by: insulinCorrection(
                    prediction: guardForecast,
                    at: input.predictionStart,
                    target: correctionTarget,
                    suspendThreshold: suspendThreshold,
                    sensitivity: sensitivityForDosing,
                    insulinModel: input.recommendationInsulinModel))
            }

            let maxActiveInsulin = input.maxBolus * (input.maxActiveInsulinMultiplier ?? 2)

            switch input.recommendationType {
            case .manualBolus:
                let recommendation = recommendManualBolus(
                    for: correction,
                    maxBolus: input.maxBolus,
                    currentGlucose: latestGlucose,
                    target: correctionTargets)
                result = .success(.init(manual: recommendation))
            case .automaticBolus:
                let recommendation = recommendAutomaticDose(
                    for: correction,
                    applicationFactor: automaticBolusApplicationFactor(input: input, currentGlucose: latestGlucose),
                    neutralBasalRate: scheduledBasalRate,
                    activeInsulin: prediction.activeInsulin!,
                    maxBolus: input.maxBolus,
                    maxBasalRate: input.maxBasalRate,
                    maxActiveInsulin: maxActiveInsulin)
                result = .success(.init(automatic: recommendation))
            case .tempBasal:
                let recommendation = recommendTempBasal(
                    for: correction,
                    neutralBasalRate: scheduledBasalRate,
                    activeInsulin: prediction.activeInsulin!,
                    maxBolus: input.maxBolus,
                    maxBasalRate: input.maxBasalRate,
                    maxActiveInsulin: maxActiveInsulin)
                result = .success(.init(automatic: AutomaticDoseRecommendation(basalAdjustment: recommendation, direction: .from(correction: correction))))
            }
        } catch let error as AlgorithmError where error == .missingGlucose || error == .glucoseTooOld {
            result = .failure(error)
            prediction = predictionWithoutGlucoseForecast(for: input) ?? prediction
        } catch {
            result = .failure(error)
        }

        return AlgorithmOutput(
            recommendationResult: result,
            predictedGlucose: prediction.glucose,
            effects: prediction.effects,
            dosesRelativeToBasal: prediction.dosesRelativeToBasal,
            activeInsulin: prediction.activeInsulin,
            activeCarbs: prediction.activeCarbs,
            guardAndRunway: guardAndRunway,
            slowRetrospectiveCorrection: slowRetrospectiveCorrection
        )
    }

    /// Throws if the sensitivity timeline doesn't cover the doses, the glucose history, and the effect
    /// of a recommended dose.
    private static func validateSensitivityTimeline<Input: AlgorithmInput>(for input: Input) throws {
        let glucoseStart = input.glucoseHistory.first?.startDate ?? input.predictionStart

        let recommendationEffectInterval = DateInterval(
            start: input.predictionStart,
            duration: input.recommendationInsulinModel.effectDuration)
        let neededISFInterval = timelineIntervalForSensitivity(
            doses: input.doses,
            glucoseHistoryStart: glucoseStart,
            recommendationEffectInterval: recommendationEffectInterval
        )
        let sensitivity = input.sensitivityMgdlPerUnit
        guard let sensitivityStartDate = sensitivity.first?.startDate, sensitivityStartDate <= neededISFInterval.start else {
            throw AlgorithmError.sensitivityTimelineStartsTooLate
        }
        guard let sensitivityEndDate = sensitivity.last?.endDate, sensitivityEndDate >= neededISFInterval.end else {
            throw AlgorithmError.sensitivityTimelineEndsTooEarly
        }
    }

    /// When glucose is missing or too old to forecast from (e.g. during CGM signal loss), `run` can't
    /// make a recommendation, but active insulin, active carbs, carb status, and doses relative to basal
    /// don't depend on a current glucose reading. This computes those so apps can keep showing
    /// insulin and carbs on board. The glucose forecast and glucose effects stay empty, since they'd be
    /// based on stale glucose.
    ///
    /// Returns nil if the sensitivity timeline doesn't cover the input.
    private static func predictionWithoutGlucoseForecast<Input: AlgorithmInput>(for input: Input) -> LoopPrediction<Input.CarbType>? {
        guard (try? validateSensitivityTimeline(for: input)) != nil else {
            return nil
        }

        let prediction = forecast(input: input, sensitivity: input.sensitivityQuantities)

        return LoopPrediction(
            glucose: [],
            effects: LoopAlgorithmEffects(
                insulin: [],
                carbs: [],
                carbStatus: prediction.effects.carbStatus,
                retrospectiveCorrection: [],
                momentum: [],
                insulinCounteraction: [],
                retrospectiveGlucoseDiscrepancies: []
            ),
            dosesRelativeToBasal: prediction.dosesRelativeToBasal,
            activeInsulin: prediction.activeInsulin,
            activeCarbs: prediction.activeCarbs
        )
    }
}
