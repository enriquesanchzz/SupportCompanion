//
//  AppStateManager.swift
//  SupportCompanion
//
//  Created by Tobias Almén on 2024-11-19.
//

import Foundation
import Combine
import SwiftUI

class AppStateManager: ObservableObject {
    static let shared = AppStateManager()
    lazy var systemUpdatesManager = SystemUpdatesManager(appState: self)
    lazy var pendingMunkiUpdatesManager = PendingMunkiUpdatesManager(appState: self)
    lazy var applicationsInfoManager = ApplicationsInfoManager(appState: self)
    lazy var pendingIntuneUpdatesManager = PendingIntuneUpdatesManager(appState: self)
    lazy var evergreenInfoManager = EvergreenInfoManager(appState: self)
    lazy var elevationManager = ElevationManager(appState: self)
    var jsonCardManager: JsonCardManager?
    @Published var isRefreshing: Bool = false
    @Published var deviceInfoManager = DeviceInfoManager.shared
    @Published var storageInfoManager = StorageInfoManager.shared
    @Published var mdmInfoManager = MdmInfoManager.shared
    @Published var batteryInfoManager = BatteryInfoManager.shared
    @Published var ssoInfoManager = SSOInfoManager.shared
    @Published var userInfoManager = UserInfoManager.shared
    @Published var preferences = Preferences()
    @Published var installPercentage: Double = 0.0
    @Published var installedAppsCount: Int = 0
    @Published var pendingUpdatesCount: Int = 0
    @Published var pendingMunkiUpdates: [PendingMunkiUpdate] = []
    @Published var pendingIntuneUpdates: [PendingIntuneUpdate] = []
    @Published var installedApplications: [InstalledApp] = []
    @Published var systemUpdateCache: SystemUpdates = SystemUpdates(id: UUID(), count: 0, updates: [])
    @Published var windowIsVisible: Bool = false
    @Published var storageUsageColor: Color = Color(NSColor.controlAccentColor)
    @Published var JsonCards: [JsonCard] = []
    @Published var catalogs: [String] = []
    @Published var isDemotionActive: Bool = false
    @Published var timeToDemote: TimeInterval = 0
    @Published var ramUsagePercentage: Double = 0
    @Published var ramAlertStatusMessage: String = Constants.RamAlerts.noAlertsYet

    private var cancellables: Set<AnyCancellable> = Set<AnyCancellable>()
    private var ramAlertTimer: Timer?
    private var isSendingRamAlert = false
    private let iso8601Formatter = ISO8601DateFormatter()
    var showWindowCallback: (() -> Void)?

    func startBackgroundTasks() {
        if preferences.mode == Constants.modes.munki {
            pendingMunkiUpdatesManager.startUpdateCheckTimer()
        }
        if preferences.mode == Constants.modes.intune {
            pendingIntuneUpdatesManager.startUpdateCheckTimer()
        }
        systemUpdatesManager.startMonitoring()
        storageInfoManager.startMonitoring()
        deviceInfoManager.startMonitoring()
        startRAMAlertMonitoring()
    }

    func stopBackgroundTasks() {
        pendingMunkiUpdatesManager.stopUpdateCheckTimer()
        pendingIntuneUpdatesManager.stopUpdateCheckTimer()
        systemUpdatesManager.stopMonitoring()
        storageInfoManager.stopMonitoring()
        deviceInfoManager.stopMonitoring()
        stopRAMAlertMonitoring()
    }
    
    init() {
        // Forward changes from `SystemUpdatesManager`
        systemUpdatesManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        
        storageInfoManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        
        deviceInfoManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        
        ssoInfoManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        
        userInfoManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        setupCardManager()
    }

    func startDemotionTimer(duration: TimeInterval) {
        elevationManager.startDemotionTimer(duration: duration) { [weak self] remainingTime in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.timeToDemote = remainingTime
                self.isDemotionActive = remainingTime > 0
            }
        }
    }

    func stopDemotionTimer() {
        elevationManager.stopDemotionTimer()
        self.timeToDemote = 0
        self.isDemotionActive = false
    }

    var isRAMAlertConfigured: Bool {
        !preferences.ramAlertJiraBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !preferences.ramAlertJiraProjectKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !preferences.ramAlertJiraEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !preferences.ramAlertJiraApiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var lastRAMAlertDate: Date? {
        guard !preferences.ramAlertLastSentAt.isEmpty else { return nil }
        return iso8601Formatter.date(from: preferences.ramAlertLastSentAt)
    }

    func startRAMAlertMonitoring() {
        stopRAMAlertMonitoring()
        refreshRAMAlertStatus()

        let intervalMinutes = max(1, preferences.ramAlertCheckIntervalMinutes)
        let interval = TimeInterval(intervalMinutes * 60)

        ramAlertTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.refreshRAMAlertStatus()
        }
    }

    func stopRAMAlertMonitoring() {
        ramAlertTimer?.invalidate()
        ramAlertTimer = nil
    }

    func refreshRAMAlertStatus() {
        let currentUsage = getRAMUsagePercentage()
        DispatchQueue.main.async {
            self.ramUsagePercentage = currentUsage

            guard self.preferences.ramAlertEnabled else {
                self.ramAlertStatusMessage = "RAM alerting is disabled."
                return
            }

            if currentUsage < self.preferences.ramAlertThreshold {
                self.ramAlertStatusMessage = Constants.RamAlerts.awaitingThreshold
            }
        }

        sendRAMAlertIfNeeded(force: false)
    }

    func sendTestRAMAlert() {
        sendRAMAlertIfNeeded(force: true)
    }

    private func sendRAMAlertIfNeeded(force: Bool) {
        guard preferences.ramAlertEnabled else { return }
        guard !isSendingRamAlert else { return }

        let currentUsage = getRAMUsagePercentage()
        DispatchQueue.main.async {
            self.ramUsagePercentage = currentUsage
        }

        if !force && currentUsage < preferences.ramAlertThreshold {
            return
        }

        guard isRAMAlertConfigured else {
            DispatchQueue.main.async {
                self.ramAlertStatusMessage = Constants.RamAlerts.missingConfiguration
            }
            return
        }

        if !force,
           let lastAlertDate = lastRAMAlertDate {
            let cooldownSeconds = TimeInterval(max(1, preferences.ramAlertCooldownMinutes) * 60)
            if Date().timeIntervalSince(lastAlertDate) < cooldownSeconds {
                let remaining = Int((cooldownSeconds - Date().timeIntervalSince(lastAlertDate)) / 60)
                DispatchQueue.main.async {
                    self.ramAlertStatusMessage = "Cooldown active. Next alert in \(max(remaining, 1)) minute(s)."
                }
                return
            }
        }

        isSendingRamAlert = true

        let deviceInfo = deviceInfoManager.deviceInfo
        let hostName = deviceInfo?.hostName ?? fetchComputerName()
        let serialNumber = deviceInfo?.serialNumber ?? getSerialNumber()
        let model = deviceInfo?.model ?? getModelName()
        let osVersion = deviceInfo?.osVersion ?? getOSVersion()
        let ipAddress = deviceInfo?.ipAddress ?? getAllIPAddresses().joined(separator: ", ")
        let threshold = preferences.ramAlertThreshold

        Task {
            let result = await ActionHelpers.sendHighRAMAlertToJira(
                baseURL: preferences.ramAlertJiraBaseURL,
                projectKey: preferences.ramAlertJiraProjectKey,
                issueType: preferences.ramAlertJiraIssueType,
                email: preferences.ramAlertJiraEmail,
                apiToken: preferences.ramAlertJiraApiToken,
                ramUsagePercentage: currentUsage,
                threshold: threshold,
                hostName: hostName,
                serialNumber: serialNumber,
                model: model,
                osVersion: osVersion,
                ipAddress: ipAddress
            )

            await MainActor.run {
                self.isSendingRamAlert = false

                switch result {
                case .success(let message):
                    self.preferences.ramAlertLastSentAt = self.iso8601Formatter.string(from: Date())
                    self.ramAlertStatusMessage = message
                case .failure(let error):
                    self.ramAlertStatusMessage = error.localizedDescription
                case .info(let message):
                    self.ramAlertStatusMessage = message
                }
            }
        }
    }

    private func setupCardManager() {
        guard !preferences.customCardPath.isEmpty else { return }
        jsonCardManager = JsonCardManager(appState: self)
        jsonCardManager?.loadFromFile(preferences.customCardPath)
        jsonCardManager?.watchFile(preferences.customCardPath)
    }

    func refreshJsonCards() {
        jsonCardManager?.loadFromFile(preferences.customCardPath)
    }
    
    @MainActor
    func refreshAll() {
        isRefreshing = true
        Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { self.deviceInfoManager.refresh() }
                group.addTask { self.storageInfoManager.refresh() }
                group.addTask { self.mdmInfoManager.refresh() }
                group.addTask { self.systemUpdatesManager.refresh() }
                group.addTask { self.batteryInfoManager.refresh() }
                group.addTask { self.userInfoManager.refresh() }
                group.addTask { self.refreshRAMAlertStatus() }
            }
            self.isRefreshing = false
        }
    }
}
