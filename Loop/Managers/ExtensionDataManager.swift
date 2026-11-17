//
//  ExtensionDataManager.swift
//  Loop
//
//  Created by Bharat Mediratta on 11/25/16.
//  Copyright © 2016 Nathan Racklyeft. All rights reserved.
//

import HealthKit
import UIKit
import LoopKit


final class ExtensionDataManager {
    unowned let deviceManager: DeviceDataManager
    private let automaticDosingStatus: AutomaticDosingStatus

    init(deviceDataManager: DeviceDataManager,
         automaticDosingStatus: AutomaticDosingStatus)
    {
        self.deviceManager = deviceDataManager
        self.automaticDosingStatus = automaticDosingStatus

        NotificationCenter.default.addObserver(self, selector: #selector(notificationReceived(_:)), name: .LoopDataUpdated, object: deviceDataManager.loopManager)
        NotificationCenter.default.addObserver(self, selector: #selector(notificationReceived(_:)), name: .PumpManagerChanged, object: nil)
       
        // Wait until LoopDataManager has had a chance to initialize itself
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.update()
        }
    }

    fileprivate static var defaults: UserDefaults? {
        return UserDefaults.appGroup
    }

    static var context: StatusExtensionContext? {
        get {
            return defaults?.statusExtensionContext
        }
        set {
            defaults?.statusExtensionContext = newValue
        }
    }

    static var intentExtensionInfo: IntentExtensionInfo? {
        get {
            return defaults?.intentExtensionInfo
        }
        set {
            defaults?.intentExtensionInfo = newValue
        }
    }

    static var lastLoopCompleted: Date? {
        context?.lastLoopCompleted
    }

    @objc private func notificationReceived(_ notification: Notification) {
        update()
    }
    
    private func update() {
        createStatusContext(glucoseUnit:  deviceManager.preferredGlucoseUnit) { (context) in
            if let context = context {
                ExtensionDataManager.context = context
            }
        }
        
        createIntentsContext { (info) in
            if let info = info, ExtensionDataManager.intentExtensionInfo?.overridePresetNames != info.overridePresetNames {
                ExtensionDataManager.intentExtensionInfo = info
            }
        }

        writeSettingsSnapshotIfChanged()
    }

    // MARK: - Read-only settings copy for the health dashboard (Claude v5.7.3)
    //
    // A COPY of the therapy settings, written into the App Group so Uri's health
    // dashboard can SHOW them. Nothing ever reads this key back inside Loop, so
    // it cannot change dosing: Loop's real settings stay where they always were.
    // Written at launch and whenever the copy would differ (checked on every
    // LoopDataUpdated, which includes settings changes). Cheap: a few small
    // dictionaries, and no write at all when nothing changed.

    static let settingsSnapshotKey = "healthDashboardSettingsSnapshot"
    static let settingsSnapshotVersion = 1

    private func writeSettingsSnapshotIfChanged() {
        guard let defaults = ExtensionDataManager.defaults else { return }
        let body = settingsSnapshotBody(unit: deviceManager.preferredGlucoseUnit)
        let old = defaults.dictionary(forKey: Self.settingsSnapshotKey) ?? [:]
        var oldBody = old
        oldBody.removeValue(forKey: "updatedAt")
        if NSDictionary(dictionary: oldBody).isEqual(to: body) { return }
        var snapshot = body
        snapshot["updatedAt"] = Date()
        defaults.set(snapshot, forKey: Self.settingsSnapshotKey)
    }

    private func settingsSnapshotBody(unit: HKUnit) -> [String: Any] {
        let settings = deviceManager.loopManager.settings
        let therapy = deviceManager.loopManager.therapySettings

        func value(_ q: HKQuantity) -> Double { q.doubleValue(for: unit) }
        func range(_ r: ClosedRange<HKQuantity>) -> [String: Any] {
            ["min": value(r.lowerBound), "max": value(r.upperBound)]
        }
        func entries(_ items: [RepeatingScheduleValue<Double>]) -> [[String: Any]] {
            items.map { ["start": $0.startTime, "value": $0.value] }
        }

        var raw: [String: Any] = [
            "version": Self.settingsSnapshotVersion,
            "glucoseUnit": unit.unitString,
            "closedLoop": settings.dosingEnabled,
            "dosingStrategy": settings.automaticDosingStrategy == .automaticBolus ? "automaticBolus" : "tempBasalOnly",
        ]

        if let schedule = settings.glucoseTargetRangeSchedule {
            raw["correctionRange"] = schedule.items.map { item -> [String: Any] in
                ["start": item.startTime,
                 "min": HKQuantity(unit: schedule.unit, doubleValue: item.value.minValue).doubleValue(for: unit),
                 "max": HKQuantity(unit: schedule.unit, doubleValue: item.value.maxValue).doubleValue(for: unit)]
            }
        }
        if let r = settings.preMealTargetRange { raw["preMealRange"] = range(r) }
        if let r = settings.legacyWorkoutTargetRange { raw["workoutRange"] = range(r) }

        if let isf = therapy.insulinSensitivitySchedule {
            raw["insulinSensitivity"] = isf.items.map { item -> [String: Any] in
                ["start": item.startTime,
                 "value": HKQuantity(unit: isf.unit, doubleValue: item.value).doubleValue(for: unit)]
            }
        }
        if let cr = therapy.carbRatioSchedule { raw["carbRatio"] = entries(cr.items) }
        if let basal = therapy.basalRateSchedule {
            raw["basal"] = entries(basal.items)
            raw["scheduledBasalPerDay"] = basal.total()
        }

        if let v = settings.maximumBasalRatePerHour { raw["maxBasal"] = v }
        if let v = settings.maximumBolus { raw["maxBolus"] = v }
        if let t = settings.suspendThreshold { raw["suspendThreshold"] = value(t.quantity) }
        if let model = settings.defaultRapidActingModel { raw["insulinModel"] = model.rawValue }

        raw["overridePresets"] = settings.overridePresets.map { preset -> [String: Any] in
            var p: [String: Any] = ["name": preset.name, "symbol": preset.symbol]
            switch preset.duration {
            case .finite(let seconds): p["duration"] = seconds
            case .indefinite: p["duration"] = -1.0
            }
            if let r = preset.settings.targetRange { p["targetRange"] = range(r) }
            if let s = preset.settings.insulinNeedsScaleFactor { p["insulinNeedsScale"] = s }
            return p
        }

        // What the statistics page itself uses (see StatsLiveReport.rememberedSettings).
        let remembered = StatsLiveReport.rememberedSettings()
        if let v = remembered.currentISF { raw["statsISFAverageMgdl"] = v }
        if let v = remembered.currentCarbRatio { raw["statsCarbRatioAverage"] = v }
        if let v = remembered.scheduledBasalPerDay { raw["statsScheduledBasalPerDay"] = v }
        raw["statsBasalScheduleHistory"] = remembered.basalSchedule.map { entry -> [String: Any] in
            var e: [String: Any] = ["start": entry.startOffset, "unitsPerHour": entry.unitsPerHour]
            if let since = entry.since { e["since"] = since }
            return e
        }

        return raw
    }
    
    private func createIntentsContext(_ completion: @escaping (_ context: IntentExtensionInfo?) -> Void) {
        let presets = deviceManager.loopManager.settings.overridePresets
        let info = IntentExtensionInfo(overridePresetNames: presets.map { $0.name })
        completion(info)
    }

    private func createStatusContext(glucoseUnit: HKUnit, _ completionHandler: @escaping (_ context: StatusExtensionContext?) -> Void) {

        let basalDeliveryState = deviceManager.pumpManager?.status.basalDeliveryState

        deviceManager.loopManager.getLoopState { (manager, state) in
            let dataManager = self.deviceManager
            var context = StatusExtensionContext()

            context.createdAt = Date()
        
            #if IOS_SIMULATOR
                // If we're in the simulator, there's a higher likelihood that we don't have
                // a fully configured app. Inject some baseline debug data to let us test the
                // experience. This data will be overwritten by actual data below, if available.
                context.batteryPercentage = 0.25
                context.netBasal = NetBasalContext(
                    rate: 2.1,
                    percentage: 0.6,
                    start:
                    Date(timeIntervalSinceNow: -250),
                    end: Date(timeIntervalSinceNow: .minutes(30))
                )
                context.predictedGlucose = PredictedGlucoseContext(
                    values: (1...36).map { 89.123 + Double($0 * 5) }, // 3 hours of linear data
                    unit: HKUnit.milligramsPerDeciliter,
                    startDate: Date(),
                    interval: TimeInterval(minutes: 5))

                let lastLoopCompleted = Date(timeIntervalSinceNow: -TimeInterval(minutes: 0))
            #else
                let lastLoopCompleted = manager.lastLoopCompleted
            #endif

            context.lastLoopCompleted = lastLoopCompleted
            
            context.isClosedLoop = self.automaticDosingStatus.automaticDosingEnabled
            
            context.preMealPresetAllowed = self.automaticDosingStatus.automaticDosingEnabled && manager.settings.preMealTargetRange != nil
            context.preMealPresetActive = manager.settings.preMealTargetEnabled()
            context.customPresetActive = manager.settings.nonPreMealOverrideEnabled()

            // Drop the first element in predictedGlucose because it is the currentGlucose
            // and will have a different interval to the next element
            if let predictedGlucose = state.predictedGlucoseIncludingPendingInsulin?.dropFirst(),
                predictedGlucose.count > 1 {
                let first = predictedGlucose[predictedGlucose.startIndex]
                let second = predictedGlucose[predictedGlucose.startIndex.advanced(by: 1)]
                context.predictedGlucose = PredictedGlucoseContext(
                    values: predictedGlucose.map { $0.quantity.doubleValue(for: glucoseUnit) },
                    unit: glucoseUnit,
                    startDate: first.startDate,
                    interval: second.startDate.timeIntervalSince(first.startDate))
            }

            if let basalDeliveryState = basalDeliveryState,
                let basalSchedule = manager.basalRateScheduleApplyingOverrideHistory,
                let netBasal = basalDeliveryState.getNetBasal(basalSchedule: basalSchedule, settings: manager.settings)
            {
                context.netBasal = NetBasalContext(rate: netBasal.rate, percentage: netBasal.percent, start: netBasal.start, end: netBasal.end)
            }

            context.batteryPercentage = dataManager.pumpManager?.status.pumpBatteryChargeRemaining
            context.reservoirCapacity = dataManager.pumpManager?.pumpReservoirCapacity

            if let glucoseDisplay = dataManager.glucoseDisplay(for: dataManager.glucoseStore.latestGlucose) {
                context.glucoseDisplay = GlucoseDisplayableContext(
                    isStateValid: glucoseDisplay.isStateValid,
                    stateDescription: glucoseDisplay.stateDescription,
                    trendType: glucoseDisplay.trendType,
                    trendRate: glucoseDisplay.trendRate,
                    isLocal: glucoseDisplay.isLocal,
                    glucoseRangeCategory: glucoseDisplay.glucoseRangeCategory
                )
            }
            
            if let pumpManagerHUDProvider = dataManager.pumpManagerHUDProvider {
                context.pumpManagerHUDViewContext = PumpManagerHUDViewContext(pumpManagerHUDViewRawValue: PumpManagerHUDViewRawValueFromHUDProvider(pumpManagerHUDProvider))
            }
            
            context.pumpStatusHighlightContext = DeviceStatusHighlightContext(from: dataManager.pumpStatusHighlight)
            context.pumpLifecycleProgressContext = DeviceLifecycleProgressContext(from: dataManager.pumpLifecycleProgress)

            context.cgmStatusHighlightContext = DeviceStatusHighlightContext(from: dataManager.cgmStatusHighlight)
            context.cgmLifecycleProgressContext = DeviceLifecycleProgressContext(from: dataManager.cgmLifecycleProgress)

            context.carbsOnBoard = state.carbsOnBoard?.quantity.doubleValue(for: .gram())
            
            completionHandler(context)
        }
    }
}


extension ExtensionDataManager: CustomDebugStringConvertible {
    var debugDescription: String {
        return [
            "## StatusExtensionDataManager",
            "appGroupName: \(Bundle.main.appGroupSuiteName)",
            "statusExtensionContext: \(String(reflecting: ExtensionDataManager.context))",
            ""
        ].joined(separator: "\n")
    }
}
