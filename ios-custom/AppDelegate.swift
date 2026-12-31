import UIKit
import Capacitor
import HealthKit
import WebKit

@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?
    private var bridgeAttachAttempts = 0
    private var isBridgeAttached = false

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        return true
    }

    func applicationWillResignActive(_ application: UIApplication) {}

    func applicationDidEnterBackground(_ application: UIApplication) {}

    func applicationWillEnterForeground(_ application: UIApplication) {
        KrokersiHealthManager.shared.syncOnForegroundIfNeeded()
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        if !isBridgeAttached {
            bridgeAttachAttempts = 0
        }
        attachHealthBridgeIfReady()
        KrokersiHealthManager.shared.syncOnForegroundIfNeeded()
    }

    func applicationWillTerminate(_ application: UIApplication) {}

    func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        return ApplicationDelegateProxy.shared.application(app, open: url, options: options)
    }

    func application(_ application: UIApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void) -> Bool {
        return ApplicationDelegateProxy.shared.application(application, continue: userActivity, restorationHandler: restorationHandler)
    }

    private func attachHealthBridgeIfReady() {
        if let bridgeVC = window?.rootViewController as? CAPBridgeViewController,
           bridgeVC.isViewLoaded,
           let webView = bridgeVC.webView {
            isBridgeAttached = true
            KrokersiHealthManager.shared.attach(to: webView)
            return
        }

        guard bridgeAttachAttempts < 15 else { return }
        bridgeAttachAttempts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.attachHealthBridgeIfReady()
        }
    }
}

final class KrokersiHealthManager: NSObject, WKScriptMessageHandler {

    static let shared = KrokersiHealthManager()

    private static let apiURL = "https://krokersi.com/app/api_kroki.php"
    private static let apiToken = "KrokersiNatywna2026"
    private static let handlerName = "krokersiHealth"
    private static let maxDailySteps = 60000

    private static let modeAuto = "auto"
    private static let modeWatchOnly = "watch_only"
    private static let modePhoneOnly = "phone_only"

    private lazy var healthStore: HKHealthStore? = {
        return HKHealthStore.isHealthDataAvailable() ? HKHealthStore() : nil
    }()

    private let defaults = UserDefaults.standard
    private let syncQueue = DispatchQueue(label: "pl.krokersi.healthkit.sync", qos: .utility)

    private weak var attachedWebView: WKWebView?
    private var observerQuery: HKObserverQuery?
    private var isSyncing = false
    private var lastAutoSyncTime: TimeInterval = 0
    private var lastBgObserverSyncTime: TimeInterval = 0

    private override init() {
        super.init()
    }

    // MARK: - Thread-safe Date Helpers

    private func formatDateKey(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    private func todayDateStr() -> String {
        return formatDateKey(Date())
    }

    private func hasHealthShareDescription() -> Bool {
        guard let desc = Bundle.main.object(forInfoDictionaryKey: "NSHealthShareUsageDescription") as? String else {
            return false
        }
        return !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - WebView Bridge Attachment

    func attach(to webView: WKWebView) {
        let work = {
            let initialSteps = self.defaults.integer(forKey: "krokersi_today_steps")
            let mode = self.getStepMode()

            if self.attachedWebView === webView {
                self.injectBootstrap(into: webView, initialSteps: initialSteps, mode: mode)
                return
            }
            if let old = self.attachedWebView {
                old.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
            }
            self.attachedWebView = webView
            let ucc = webView.configuration.userContentController
            ucc.removeScriptMessageHandler(forName: Self.handlerName)
            ucc.add(self, name: Self.handlerName)

            let script = WKUserScript(
                source: Self.bootstrapJS(initialSteps: initialSteps, mode: mode),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            ucc.addUserScript(script)
            self.injectBootstrap(into: webView, initialSteps: initialSteps, mode: mode)
        }

        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func injectBootstrap(into webView: WKWebView, initialSteps: Int, mode: String) {
        let js = Self.bootstrapJS(initialSteps: initialSteps, mode: mode)
        DispatchQueue.main.async {
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private static func bootstrapJS(initialSteps: Int, mode: String) -> String {
        return """
        (function(){
            window.__krokersiIOSLocalSteps = \(initialSteps);
            window.__krokersiIOSStepMode = '\(mode)';
            if (window.KrokersiIOS) { return; }
            function post(action, payload) {
                try {
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(handlerName)) {
                        window.webkit.messageHandlers.\(handlerName).postMessage(Object.assign({ action: action }, payload || {}));
                    }
                } catch (e) {}
            }
            window.KrokersiIOS = {
                isIOSHealthKit: true,
                setUserId: function(id) { post('setUserId', { userId: String(id || '') }); },
                getHealthStatus: function() { post('getStatus'); },
                connectHealth: function() { post('connect'); },
                syncHealth: function() { post('sync'); },
                openHealthSettings: function() { post('openSettings'); },
                setStepSourceMode: function(m) {
                    window.__krokersiIOSStepMode = String(m || 'auto');
                    post('setMode', { mode: String(m || 'auto') });
                },
                getStepSourceMode: function() { return window.__krokersiIOSStepMode || 'auto'; },
                syncAdminOffsetForDate: function(dateStr, offset) {
                    post('syncAdminOffset', { date: String(dateStr || ''), offset: parseInt(offset, 10) || 0 });
                },
                getLocalSteps: function() { return parseInt(window.__krokersiIOSLocalSteps, 10) || 0; }
            };
            try { window.dispatchEvent(new Event('krokersiIOSReady')); } catch (e) {}
        })();
        """
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName,
              let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }

        switch action {
        case "setUserId":
            let uid = (body["userId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            handleSetUserId(uid)
        case "getStatus":
            pushStatusToWeb()
        case "connect":
            connectHealthKit()
        case "sync":
            requestAuthorizationIfNeededAndSync(forceOverride: false, userInitiated: true)
        case "openSettings":
            openHealthSettings()
        case "setMode":
            let mode = body["mode"] as? String ?? Self.modeAuto
            handleSetStepMode(mode)
        case "syncAdminOffset":
            let dateStr = body["date"] as? String ?? ""
            let offset = (body["offset"] as? Int) ?? Int(body["offset"] as? Double ?? 0)
            handleSyncAdminOffset(dateStr: dateStr, offset: offset)
        default:
            break
        }
    }

    // MARK: - State & Preferences (all mutations serialized on syncQueue)

    private func clampSteps(_ val: Int) -> Int {
        return max(0, min(val, Self.maxDailySteps))
    }

    private func getUserId() -> String {
        return (defaults.string(forKey: "krokersi_user_id") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func getStepMode() -> String {
        let m = defaults.string(forKey: "krokersi_step_mode") ?? Self.modeAuto
        if m == Self.modeWatchOnly || m == Self.modePhoneOnly {
            return m
        }
        return Self.modeAuto
    }

    private func getTodayAdminOffset() -> Int {
        let today = todayDateStr()
        if defaults.string(forKey: "krokersi_admin_offset_date") == today {
            return defaults.integer(forKey: "krokersi_admin_offset_today")
        }
        return 0
    }

    private func setTodayAdminOffset(_ offset: Int, dateStr: String) {
        let today = todayDateStr()
        guard dateStr == today else { return }
        let clamped = max(-Self.maxDailySteps, min(offset, Self.maxDailySteps))
        defaults.set(clamped, forKey: "krokersi_admin_offset_today")
        defaults.set(today, forKey: "krokersi_admin_offset_date")
    }

    private func resetDayCacheIfNeeded() {
        let today = todayDateStr()
        if defaults.string(forKey: "krokersi_today_date") != today {
            defaults.set(today, forKey: "krokersi_today_date")
            defaults.set(0, forKey: "krokersi_today_raw_steps")
            defaults.set(0, forKey: "krokersi_today_watch_steps")
            defaults.set(0, forKey: "krokersi_today_phone_steps")
            defaults.set(0, forKey: "krokersi_today_all_steps")
            defaults.set(0, forKey: "krokersi_today_steps")
            defaults.set(0, forKey: "krokersi_admin_offset_today")
            defaults.set("", forKey: "krokersi_admin_offset_date")
        }
    }

    private func getCachedEffectiveTodaySteps() -> Int {
        resetDayCacheIfNeeded()
        let mode = getStepMode()
        let raw: Int
        if mode == Self.modeWatchOnly {
            raw = defaults.integer(forKey: "krokersi_today_watch_steps")
        } else if mode == Self.modePhoneOnly {
            raw = defaults.integer(forKey: "krokersi_today_phone_steps")
        } else {
            raw = defaults.integer(forKey: "krokersi_today_all_steps")
        }
        let eff = clampSteps(max(0, raw + getTodayAdminOffset()))
        defaults.set(eff, forKey: "krokersi_today_steps")
        return eff
    }

    private func handleSetUserId(_ newUid: String) {
        guard !newUid.isEmpty else { return }
        syncQueue.async { [weak self] in
            guard let self = self else { return }
            let prev = self.getUserId()
            if !prev.isEmpty && prev != newUid {
                self.defaults.set(newUid, forKey: "krokersi_user_id")
                self.defaults.set("", forKey: "krokersi_today_date")
                self.defaults.set(0, forKey: "krokersi_today_raw_steps")
                self.defaults.set(0, forKey: "krokersi_today_watch_steps")
                self.defaults.set(0, forKey: "krokersi_today_phone_steps")
                self.defaults.set(0, forKey: "krokersi_today_all_steps")
                self.defaults.set(0, forKey: "krokersi_today_steps")
                self.defaults.set(0, forKey: "krokersi_admin_offset_today")
                self.defaults.set("", forKey: "krokersi_admin_offset_date")
                self.defaults.set(0.0, forKey: "krokersi_last_sync_ts")
                self.lastAutoSyncTime = 0
            } else if prev != newUid {
                self.defaults.set(newUid, forKey: "krokersi_user_id")
            }
            self.syncOnForegroundIfNeeded()
        }
    }

    private func handleSetStepMode(_ rawMode: String) {
        syncQueue.async { [weak self] in
            guard let self = self else { return }
            let mode: String
            if rawMode == Self.modeWatchOnly {
                mode = Self.modeWatchOnly
            } else if rawMode == Self.modePhoneOnly {
                mode = Self.modePhoneOnly
            } else {
                mode = Self.modeAuto
            }
            self.defaults.set(mode, forKey: "krokersi_step_mode")
            _ = self.getCachedEffectiveTodaySteps()
            self.pushStatusToWeb()
            self.requestAuthorizationIfNeededAndSync(forceOverride: true, userInitiated: false)
        }
    }

    private func handleSyncAdminOffset(dateStr: String, offset: Int) {
        syncQueue.async { [weak self] in
            guard let self = self else { return }
            let today = self.todayDateStr()
            guard dateStr == today else { return }
            let prevOffset = self.getTodayAdminOffset()
            self.setTodayAdminOffset(offset, dateStr: today)
            let eff = self.getCachedEffectiveTodaySteps()
            self.updateWebLocalSteps(eff)
            if prevOffset != offset {
                self.pushStatusToWeb()
            }
        }
    }

    // MARK: - HealthKit Authorization & Observer

    private func checkAuthorizationState(completion: @escaping (Bool, Bool) -> Void) {
        guard HKHealthStore.isHealthDataAvailable(),
              hasHealthShareDescription(),
              let store = healthStore,
              let stepType = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
            completion(false, false)
            return
        }
        store.getRequestStatusForAuthorization(toShare: [], read: [stepType]) { status, error in
            if error != nil {
                completion(true, false)
                return
            }
            completion(true, status == .unnecessary)
        }
    }

    private func registerObserverQuery() {
        syncQueue.async { [weak self] in
            guard let self = self,
                  self.observerQuery == nil,
                  self.hasHealthShareDescription(),
                  let store = self.healthStore,
                  let stepType = HKQuantityType.quantityType(forIdentifier: .stepCount) else { return }

            let query = HKObserverQuery(sampleType: stepType, predicate: nil) { [weak self] _, completionHandler, error in
                guard let self = self, error == nil else {
                    completionHandler()
                    return
                }
                self.syncQueue.async {
                    let now = Date().timeIntervalSince1970
                    if (now - self.lastBgObserverSyncTime) < 180.0 || self.getUserId().isEmpty {
                        completionHandler()
                        return
                    }
                    self.lastBgObserverSyncTime = now
                    self.performSync(forceOverride: false, userInitiated: false) { _ in
                        completionHandler()
                    }
                }
            }
            self.observerQuery = query
            store.execute(query)
        }
    }

    func syncOnForegroundIfNeeded() {
        syncQueue.async { [weak self] in
            guard let self = self, !self.getUserId().isEmpty else { return }
            let now = Date().timeIntervalSince1970
            if (now - self.lastAutoSyncTime) < 30.0 {
                self.pushStatusToWeb()
                return
            }
            self.checkAuthorizationState { [weak self] available, connected in
                guard let self = self else { return }
                if available && connected {
                    self.syncQueue.async {
                        self.lastAutoSyncTime = Date().timeIntervalSince1970
                    }
                    self.registerObserverQuery()
                    self.performSync(forceOverride: false, userInitiated: false, completion: nil)
                } else {
                    self.pushStatusToWeb()
                }
            }
        }
    }

    private func connectHealthKit() {
        guard HKHealthStore.isHealthDataAvailable(),
              hasHealthShareDescription(),
              let store = healthStore,
              let stepType = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
            emitError("Apple Zdrowie (HealthKit) nie jest dostępne na tym urządzeniu.")
            pushStatusToWeb()
            return
        }

        store.getRequestStatusForAuthorization(toShare: [], read: [stepType]) { [weak self] status, _ in
            guard let self = self else { return }
            if status == .unnecessary {
                self.openHealthSettings()
            } else {
                DispatchQueue.main.async {
                    store.requestAuthorization(toShare: [], read: [stepType]) { success, error in
                        if success {
                            self.registerObserverQuery()
                            self.performSync(forceOverride: false, userInitiated: true, completion: nil)
                        } else {
                            self.emitError(error?.localizedDescription ?? "Brak uprawnień Apple Zdrowie.")
                            self.pushStatusToWeb()
                        }
                    }
                }
            }
        }
    }

    private func requestAuthorizationIfNeededAndSync(forceOverride: Bool, userInitiated: Bool) {
        guard HKHealthStore.isHealthDataAvailable(),
              hasHealthShareDescription(),
              let store = healthStore,
              let stepType = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
            if userInitiated {
                emitError("Apple Zdrowie (HealthKit) nie jest dostępne na tym urządzeniu.")
            }
            pushStatusToWeb()
            return
        }

        store.getRequestStatusForAuthorization(toShare: [], read: [stepType]) { [weak self] status, _ in
            guard let self = self else { return }
            if status == .shouldRequest {
                DispatchQueue.main.async {
                    store.requestAuthorization(toShare: [], read: [stepType]) { success, error in
                        if success {
                            self.registerObserverQuery()
                            self.performSync(forceOverride: forceOverride, userInitiated: userInitiated, completion: nil)
                        } else {
                            if userInitiated {
                                self.emitError(error?.localizedDescription ?? "Brak uprawnień Apple Zdrowie.")
                            }
                            self.pushStatusToWeb()
                        }
                    }
                }
            } else {
                self.registerObserverQuery()
                self.performSync(forceOverride: forceOverride, userInitiated: userInitiated, completion: nil)
            }
        }
    }

    private func openHealthSettings() {
        DispatchQueue.main.async {
            if let healthURL = URL(string: "x-apple-health://") {
                UIApplication.shared.open(healthURL, options: [:]) { opened in
                    if !opened, let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(settingsURL, options: [:], completionHandler: nil)
                    }
                }
            } else if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(settingsURL, options: [:], completionHandler: nil)
            }
        }
    }

    // MARK: - HealthKit 3-Day Anti-Cheat Query & Classification

    private struct DayHealthStats {
        let dayKey: String
        let autoSteps: Int
        let watchSteps: Int
        let phoneSteps: Int
        let ignoredManual: Int
        let watchSourceCounts: [String: Int]
    }

    private func isPhoneSource(sample: HKQuantitySample) -> Bool {
        let bundle = sample.sourceRevision.source.bundleIdentifier.lowercased()
        let product = (sample.sourceRevision.productType ?? "").lowercased()
        let model = (sample.device?.model ?? "").lowercased()

        if product.hasPrefix("watch") || model.contains("watch") {
            return false
        }
        if bundle.hasPrefix("com.apple.health") {
            if product.hasPrefix("iphone") || model.contains("iphone") || product.isEmpty {
                return true
            }
        }
        return false
    }

    private func resolveWatchFriendlyName(sample: HKQuantitySample) -> String {
        let bundle = sample.sourceRevision.source.bundleIdentifier.lowercased()
        let product = (sample.sourceRevision.productType ?? "").lowercased()
        let model = (sample.device?.model ?? "").lowercased()
        let rawName = sample.sourceRevision.source.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerName = rawName.lowercased()

        if product.hasPrefix("watch") || model.contains("watch") {
            return "Apple Watch"
        }
        if bundle.contains("garmin") || lowerName.contains("garmin") { return "Garmin Connect" }
        if bundle.contains("huami") || bundle.contains("zepp") || bundle.contains("amazfit") || lowerName.contains("zepp") || lowerName.contains("amazfit") {
            return "Zepp (Amazfit)"
        }
        if bundle.contains("xiaomi") || bundle.contains("mihealth") { return "Mi Fitness" }
        if bundle.contains("fitbit") { return "Fitbit" }
        if bundle.contains("polar") { return "Polar Flow" }
        if bundle.contains("suunto") { return "Suunto" }
        if bundle.contains("huawei") { return "Huawei Health" }
        if bundle.contains("withings") { return "Withings" }
        if bundle.contains("coros") { return "COROS" }
        if bundle.contains("strava") { return "Strava" }

        return rawName.isEmpty ? "Smartwatch" : rawName
    }

    private func notManualPredicate() -> NSPredicate {
        let isManual = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyWasUserEntered, allowedValues: [true])
        return NSCompoundPredicate(notPredicateWithSubpredicate: isManual)
    }

    private func queryCumulativeSum(store: HKHealthStore, stepType: HKQuantityType, predicate: NSPredicate, completion: @escaping (Int) -> Void) {
        let q = HKStatisticsQuery(quantityType: stepType, quantitySamplePredicate: predicate, options: .cumulativeSum) { _, result, _ in
            let count = Int((result?.sumQuantity()?.doubleValue(for: .count()) ?? 0.0).rounded())
            completion(max(0, min(count, Self.maxDailySteps)))
        }
        store.execute(q)
    }

    private func fetchDayStats(store: HKHealthStore, dayOffset: Int, stepType: HKQuantityType, completion: @escaping (DayHealthStats) -> Void) {
        let cal = Calendar.current
        let now = Date()
        let todayStart = cal.startOfDay(for: now)
        guard let dayStart = cal.date(byAdding: .day, value: -dayOffset, to: todayStart),
              let nextDayStart = cal.date(byAdding: .day, value: 1, to: dayStart) else {
            syncQueue.async {
                completion(DayHealthStats(dayKey: self.todayDateStr(), autoSteps: 0, watchSteps: 0, phoneSteps: 0, ignoredManual: 0, watchSourceCounts: [:]))
            }
            return
        }
        let dayEnd = (dayOffset == 0) ? now : nextDayStart
        let dayKey = formatDateKey(dayStart)
        let datePred = HKQuery.predicateForSamples(withStart: dayStart, end: dayEnd, options: .strictStartDate)

        let sampleQuery = HKSampleQuery(sampleType: stepType, predicate: datePred, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { [weak self] _, samples, _ in
            guard let self = self else {
                completion(DayHealthStats(dayKey: dayKey, autoSteps: 0, watchSteps: 0, phoneSteps: 0, ignoredManual: 0, watchSourceCounts: [:]))
                return
            }

            let qtySamples = (samples as? [HKQuantitySample]) ?? []
            var manualSum = 0
            var watchSources = Set<HKSource>()
            var phoneSources = Set<HKSource>()
            var watchSourceCounts: [String: Int] = [:]

            for s in qtySamples {
                let cnt = Int(s.quantity.doubleValue(for: .count()).rounded())
                guard cnt > 0 else { continue }
                let wasManual = (s.metadata?[HKMetadataKeyWasUserEntered] as? Bool) ?? false
                if wasManual {
                    manualSum += cnt
                    continue
                }
                if self.isPhoneSource(sample: s) {
                    phoneSources.insert(s.sourceRevision.source)
                } else {
                    watchSources.insert(s.sourceRevision.source)
                    let label = self.resolveWatchFriendlyName(sample: s)
                    watchSourceCounts[label, default: 0] += cnt
                }
            }

            let nonManual = self.notManualPredicate()
            let autoPred = NSCompoundPredicate(andPredicateWithSubpredicates: [datePred, nonManual])

            let group = DispatchGroup()
            var autoSum = 0
            var watchSum = 0
            var phoneSum = 0

            group.enter()
            self.queryCumulativeSum(store: store, stepType: stepType, predicate: autoPred) { val in
                self.syncQueue.async {
                    autoSum = val
                    group.leave()
                }
            }

            if !watchSources.isEmpty {
                group.enter()
                let wPred = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    datePred, nonManual, HKQuery.predicateForObjects(from: watchSources)
                ])
                self.queryCumulativeSum(store: store, stepType: stepType, predicate: wPred) { val in
                    self.syncQueue.async {
                        watchSum = val
                        group.leave()
                    }
                }
            }

            if !phoneSources.isEmpty {
                group.enter()
                let pPred = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    datePred, nonManual, HKQuery.predicateForObjects(from: phoneSources)
                ])
                self.queryCumulativeSum(store: store, stepType: stepType, predicate: pPred) { val in
                    self.syncQueue.async {
                        phoneSum = val
                        group.leave()
                    }
                }
            }

            group.notify(queue: self.syncQueue) {
                completion(DayHealthStats(
                    dayKey: dayKey,
                    autoSteps: autoSum,
                    watchSteps: watchSum,
                    phoneSteps: phoneSum,
                    ignoredManual: manualSum,
                    watchSourceCounts: watchSourceCounts
                ))
            }
        }
        store.execute(sampleQuery)
    }

    // MARK: - Full 3-Day Sync to api_kroki.php

    private func performSync(forceOverride: Bool, userInitiated: Bool, completion: ((Bool) -> Void)?) {
        syncQueue.async { [weak self] in
            guard let self = self else {
                completion?(false)
                return
            }
            if self.isSyncing {
                completion?(false)
                return
            }
            let userId = self.getUserId()
            guard !userId.isEmpty else {
                if userInitiated {
                    self.emitSyncComplete(success: false, todaySteps: 0, watchToday: 0, allToday: 0, phoneToday: 0, sourceName: "", ignoredManual: 0, error: "Brak zalogowanego użytkownika")
                }
                completion?(false)
                return
            }
            guard HKHealthStore.isHealthDataAvailable(),
                  self.hasHealthShareDescription(),
                  let store = self.healthStore,
                  let stepType = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
                if userInitiated {
                    self.emitSyncComplete(success: false, todaySteps: 0, watchToday: 0, allToday: 0, phoneToday: 0, sourceName: "", ignoredManual: 0, error: "HealthKit niedostępny")
                }
                completion?(false)
                return
            }

            self.isSyncing = true
            let group = DispatchGroup()
            var dayResults: [DayHealthStats?] = [nil, nil, nil]

            for offset in 0..<3 {
                group.enter()
                self.fetchDayStats(store: store, dayOffset: offset, stepType: stepType) { stats in
                    self.syncQueue.async {
                        dayResults[offset] = stats
                        group.leave()
                    }
                }
            }

            group.notify(queue: self.syncQueue) {
                let validDays = dayResults.compactMap { $0 }
                guard let todayStats = validDays.first else {
                    self.isSyncing = false
                    completion?(false)
                    return
                }

                let mode = self.getStepMode()
                var totalIgnoredManual = 0
                var aggWatchSources: [String: Int] = [:]
                for d in validDays {
                    totalIgnoredManual += d.ignoredManual
                    for (k, v) in d.watchSourceCounts {
                        aggWatchSources[k, default: 0] += v
                    }
                }

                let topWatchSource = aggWatchSources.max(by: { $0.value < $1.value })?.key ?? ""
                let hasWatchSource = !aggWatchSources.isEmpty

                self.resetDayCacheIfNeeded()
                let todayKey = todayStats.dayKey
                let rawToday: Int
                if mode == Self.modeWatchOnly {
                    rawToday = todayStats.watchSteps
                } else if mode == Self.modePhoneOnly {
                    rawToday = todayStats.phoneSteps
                } else {
                    rawToday = todayStats.autoSteps
                }
                let effectiveToday = self.clampSteps(max(0, rawToday + self.getTodayAdminOffset()))

                self.defaults.set(todayKey, forKey: "krokersi_today_date")
                self.defaults.set(rawToday, forKey: "krokersi_today_raw_steps")
                self.defaults.set(todayStats.watchSteps, forKey: "krokersi_today_watch_steps")
                self.defaults.set(todayStats.phoneSteps, forKey: "krokersi_today_phone_steps")
                self.defaults.set(todayStats.autoSteps, forKey: "krokersi_today_all_steps")
                self.defaults.set(effectiveToday, forKey: "krokersi_today_steps")
                self.defaults.set(totalIgnoredManual, forKey: "krokersi_ignored_manual")
                self.defaults.set(hasWatchSource, forKey: "krokersi_has_watch_source")
                if !topWatchSource.isEmpty {
                    self.defaults.set(topWatchSource, forKey: "krokersi_last_source")
                }

                var dniPayload: [[String: Any]] = []
                for (idx, d) in validDays.enumerated() {
                    if idx == 0 {
                        dniPayload.append([
                            "data": d.dayKey,
                            "kroki": effectiveToday,
                            "raw_kroki": rawToday
                        ])
                    } else {
                        let dayVal: Int
                        if mode == Self.modeWatchOnly {
                            dayVal = d.watchSteps
                        } else if mode == Self.modePhoneOnly {
                            dayVal = d.phoneSteps
                        } else {
                            dayVal = d.autoSteps
                        }
                        dniPayload.append([
                            "data": d.dayKey,
                            "kroki": dayVal
                        ])
                    }
                }

                var body: [String: Any] = [
                    "user_id": userId,
                    "token": Self.apiToken,
                    "source": "healthkit",
                    "dni": dniPayload
                ]
                if forceOverride || mode == Self.modeWatchOnly || mode == Self.modePhoneOnly {
                    body["force_override"] = true
                }

                self.postToServer(payload: body) { ok, resDict, errMsg in
                    self.syncQueue.async {
                        self.isSyncing = false
                        var finalSteps = effectiveToday

                        if ok, let res = resDict {
                            self.defaults.set(Date().timeIntervalSince1970 * 1000.0, forKey: "krokersi_last_sync_ts")
                            self.lastAutoSyncTime = Date().timeIntervalSince1970
                            if let srvOffset = res["admin_offset"] as? Int {
                                self.setTodayAdminOffset(srvOffset, dateStr: todayKey)
                                finalSteps = self.clampSteps(max(0, rawToday + srvOffset))
                                self.defaults.set(finalSteps, forKey: "krokersi_today_steps")
                            } else if let srvSteps = res["aktualne_kroki"] as? Int {
                                finalSteps = self.clampSteps(srvSteps)
                                self.defaults.set(finalSteps, forKey: "krokersi_today_steps")
                            }
                        }

                        self.updateWebLocalSteps(finalSteps)
                        self.pushStatusToWeb()
                        if userInitiated {
                            self.emitSyncComplete(
                                success: ok,
                                todaySteps: finalSteps,
                                watchToday: todayStats.watchSteps,
                                allToday: todayStats.autoSteps,
                                phoneToday: todayStats.phoneSteps,
                                sourceName: topWatchSource.isEmpty ? "Apple Zdrowie" : topWatchSource,
                                ignoredManual: totalIgnoredManual,
                                error: ok ? "" : (errMsg ?? "Błąd połączenia z serwerem")
                            )
                        }
                        completion?(ok)
                    }
                }
            }
        }
    }

    private func postToServer(payload: [String: Any], completion: @escaping (Bool, [String: Any]?, String?) -> Void) {
        guard let url = URL(string: Self.apiURL),
              let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            completion(false, nil, "Błąd danych JSON")
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = jsonData

        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error = error {
                completion(false, nil, error.localizedDescription)
                return
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                completion(false, nil, "Błąd odpowiedzi serwera")
                return
            }
            let status = obj["status"] as? String ?? ""
            if status == "sukces" {
                completion(true, obj, nil)
            } else {
                completion(false, obj, obj["komunikat"] as? String ?? "Błąd serwera")
            }
        }.resume()
    }

    // MARK: - Push to WebView

    private func updateWebLocalSteps(_ steps: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let wv = self?.attachedWebView else { return }
            wv.evaluateJavaScript("window.__krokersiIOSLocalSteps = \(steps);", completionHandler: nil)
        }
    }

    private func pushStatusToWeb() {
        checkAuthorizationState { [weak self] available, connected in
            guard let self = self else { return }
            self.syncQueue.async {
                self.resetDayCacheIfNeeded()
                let eff = self.getCachedEffectiveTodaySteps()
                let mode = self.getStepMode()
                let watchSteps = self.defaults.integer(forKey: "krokersi_today_watch_steps")
                let phoneSteps = self.defaults.integer(forKey: "krokersi_today_phone_steps")
                let allSteps = self.defaults.integer(forKey: "krokersi_today_all_steps")
                let lastSyncMs = Int64(self.defaults.double(forKey: "krokersi_last_sync_ts"))
                let lastSource = self.defaults.string(forKey: "krokersi_last_source") ?? ""
                let hasWatch = self.defaults.bool(forKey: "krokersi_has_watch_source")
                let ignoredManual = self.defaults.integer(forKey: "krokersi_ignored_manual")

                let dict: [String: Any] = [
                    "platform": "ios",
                    "available": available,
                    "needsUpdate": false,
                    "connected": connected,
                    "backgroundSupported": false,
                    "backgroundGranted": false,
                    "lastSource": lastSource,
                    "hasWatchSource": hasWatch,
                    "lastSyncTs": lastSyncMs,
                    "todaySteps": eff,
                    "phoneTodaySteps": phoneSteps,
                    "hcTodaySteps": watchSteps,
                    "watchTodaySteps": watchSteps,
                    "hcAllTodaySteps": allSteps,
                    "stepMode": mode,
                    "ignoredManualSteps": ignoredManual,
                    "acRejectedToday": 0,
                    "acLastReason": ""
                ]

                guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
                      let jsonStr = String(data: data, encoding: .utf8) else { return }

                DispatchQueue.main.async {
                    guard let wv = self.attachedWebView else { return }
                    let js = "window.__krokersiIOSLocalSteps = \(eff); window.__krokersiIOSStepMode = '\(mode)'; if(typeof window.onHealthConnectStatus === 'function') window.onHealthConnectStatus(\(jsonStr));"
                    wv.evaluateJavaScript(js, completionHandler: nil)
                }
            }
        }
    }

    private func emitSyncComplete(success: Bool, todaySteps: Int, watchToday: Int, allToday: Int, phoneToday: Int, sourceName: String, ignoredManual: Int, error: String) {
        let dict: [String: Any] = [
            "success": success,
            "todaySteps": todaySteps,
            "hcTodaySteps": watchToday,
            "watchTodaySteps": watchToday,
            "hcAllTodaySteps": allToday,
            "phoneTodaySteps": phoneToday,
            "sourceName": sourceName,
            "ignoredManualSteps": ignoredManual,
            "error": error
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let jsonStr = String(data: data, encoding: .utf8) else { return }

        DispatchQueue.main.async { [weak self] in
            guard let wv = self?.attachedWebView else { return }
            let js = "if(typeof window.onHealthConnectSyncComplete === 'function') window.onHealthConnectSyncComplete(\(jsonStr));"
            wv.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func emitError(_ msg: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [msg], options: []),
              let arrStr = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let wv = self?.attachedWebView else { return }
            let js = "if(typeof window.onHealthConnectError === 'function') window.onHealthConnectError((\(arrStr))[0]);"
            wv.evaluateJavaScript(js, completionHandler: nil)
        }
    }
}
