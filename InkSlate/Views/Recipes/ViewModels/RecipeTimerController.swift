import Combine
import CoreData
import CryptoKit
#if os(iOS)
import AudioToolbox
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Stable synthetic step ids

enum RecipeTimerStepID {
    static func cookTime(for recipe: Recipe) -> UUID {
        let base = recipe.id?.uuidString ?? recipe.objectID.uriRepresentation().absoluteString
        let digest = SHA256.hash(data: Data("InkSlate.recipeCookTime.\(base)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return uuidFrom16Bytes(bytes)
    }

    private static func uuidFrom16Bytes(_ bytes: [UInt8]) -> UUID {
        precondition(bytes.count == 16)
        let tuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: tuple)
    }
}

// MARK: - Completed Timer Alert

struct CompletedTimerAlert: Identifiable, Equatable {
    let id: UUID
    let stepID: UUID
    let title: String
    let completedAt: Date

    init(id: UUID = UUID(), stepID: UUID, title: String, completedAt: Date = Date()) {
        self.id = id
        self.stepID = stepID
        self.title = title
        self.completedAt = completedAt
    }
}

// MARK: - Persistent recipe timers (survives switching modules & leaving recipe detail / cook mode)

@MainActor
final class RecipeTimerController: ObservableObject {
    static let shared = RecipeTimerController()

    @Published var activeTimers: [UUID: TimerState] = [:]
    @Published var completedTimerAlerts: [CompletedTimerAlert] = []

    struct TimerState: Equatable {
        var totalSeconds: Int
        var remainingSeconds: Int
        var isRunning: Bool
        var endDate: Date?
    }

    struct ActiveTimerSummary: Identifiable, Equatable {
        let id: UUID
        let title: String
        let remainingSeconds: Int
        let isRunning: Bool
    }

    private var timerCancellables: [UUID: AnyCancellable] = [:]
    private var notificationTasks: [UUID: Task<Void, Never>] = [:]
    private var notificationTitles: [UUID: String] = [:]
    private static let persistenceKey = "recipeTimer.activeSnapshots"
    private var lifecycleObservers: [NSObjectProtocol] = []

    init() {
        restorePersistedTimers()

        let resignObserver = NotificationCenter.default.addObserver(
            forName: PlatformLifecycle.willResignActive,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.persistActiveTimers() }
        }
        lifecycleObservers.append(resignObserver)

        let activeObserver = NotificationCenter.default.addObserver(
            forName: PlatformLifecycle.didBecomeActive,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reconcileRunningTimers() }
        }
        lifecycleObservers.append(activeObserver)

        let timeChangeObserver = NotificationCenter.default.addObserver(
            forName: PlatformLifecycle.significantTimeChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reconcileRunningTimers() }
        }
        lifecycleObservers.append(timeChangeObserver)
    }

    var activeTimerSummaries: [ActiveTimerSummary] {
        activeTimers.map { stepID, state in
            ActiveTimerSummary(
                id: stepID,
                title: notificationTitles[stepID] ?? "Cook timer",
                remainingSeconds: state.remainingSeconds,
                isRunning: state.isRunning
            )
        }
        .sorted { lhs, rhs in
            if lhs.remainingSeconds != rhs.remainingSeconds {
                return lhs.remainingSeconds < rhs.remainingSeconds
            }
            return lhs.title < rhs.title
        }
    }

    func startTimer(for step: RecipeStep, minutes: Int, notificationContextLabel: String? = nil) {
        let totalSeconds = minutes * 60
        guard totalSeconds > 0 else { return }
        let stepID = step.id

        stopTimer(for: stepID)
        cancelNotificationTask(for: stepID)
        completedTimerAlerts.removeAll { $0.stepID == stepID }

        let label = notificationContextLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        notificationTitles[stepID] = (label?.isEmpty == false) ? label : step.instruction

        let endDate = Date().addingTimeInterval(TimeInterval(totalSeconds))
        activeTimers[stepID] = TimerState(
            totalSeconds: totalSeconds,
            remainingSeconds: totalSeconds,
            isRunning: true,
            endDate: endDate
        )

        startTickTimer(for: stepID)
        scheduleCookNotificationIfRunning(for: stepID)
        persistActiveTimers()
    }

    func toggleTimer(for step: RecipeStep) {
        toggleTimer(for: step.id)
    }

    func toggleTimer(for stepID: UUID) {
        guard var state = activeTimers[stepID] else { return }

        if state.isRunning {
            let remaining = computeRemainingSeconds(for: state)
            if remaining <= 0 {
                finishTimer(for: stepID, playAlert: true)
                return
            }
            state.remainingSeconds = remaining
            state.isRunning = false
            state.endDate = nil
            stopTimer(for: stepID)
            activeTimers[stepID] = state
        } else {
            guard state.remainingSeconds > 0 else {
                finishTimer(for: stepID, playAlert: false)
                return
            }
            state.isRunning = true
            state.endDate = Date().addingTimeInterval(TimeInterval(state.remainingSeconds))
            activeTimers[stepID] = state
            startTickTimer(for: stepID)
        }

        scheduleCookNotificationIfRunning(for: stepID)
        persistActiveTimers()
    }

    func extendTimer(for step: RecipeStep, bySeconds seconds: Int = 60) {
        extendTimer(for: step.id, bySeconds: seconds)
    }

    func extendTimer(for stepID: UUID, bySeconds seconds: Int = 60) {
        guard seconds > 0, var state = activeTimers[stepID] else { return }

        let currentRemaining = computeRemainingSeconds(for: state)
        let updatedRemaining = currentRemaining + seconds
        state.totalSeconds = max(state.totalSeconds + seconds, updatedRemaining)
        state.remainingSeconds = updatedRemaining
        if state.isRunning {
            state.endDate = Date().addingTimeInterval(TimeInterval(updatedRemaining))
        }

        activeTimers[stepID] = state
        if state.isRunning {
            scheduleCookNotificationIfRunning(for: stepID)
        }
        persistActiveTimers()
    }

    func resetTimer(for step: RecipeStep) {
        cancelTimers(for: [step.id])
    }

    func resetTimer(for stepID: UUID) {
        cancelTimers(for: [stepID])
    }

    func dismissCompletedAlert(id: UUID) {
        completedTimerAlerts.removeAll { $0.id == id }
    }

    func dismissAllCompletedAlerts() {
        completedTimerAlerts.removeAll()
    }

    func cancelTimers(for recipe: Recipe) {
        var stepIDs: [UUID] = [RecipeTimerStepID.cookTime(for: recipe)]
        stepIDs.append(contentsOf: recipe.recipeSteps.map(\.id))
        cancelTimers(for: stepIDs)
    }

    func cancelTimers(for stepIDs: [UUID]) {
        guard !stepIDs.isEmpty else { return }
        let idSet = Set(stepIDs)
        for stepID in stepIDs {
            stopTimer(for: stepID)
            cancelNotificationTask(for: stepID)
            activeTimers.removeValue(forKey: stepID)
            notificationTitles.removeValue(forKey: stepID)
            InkSlateNotificationService.shared.cancelCookTimerNotification(stepID: stepID)
        }
        completedTimerAlerts.removeAll { idSet.contains($0.stepID) }
        persistActiveTimers()
    }

    func stopTimer(for stepID: UUID) {
        timerCancellables[stepID]?.cancel()
        timerCancellables.removeValue(forKey: stepID)
    }

    private func startTickTimer(for stepID: UUID) {
        stopTimer(for: stepID)
        let timer = Timer.publish(every: 1.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateTimer(for: stepID)
            }
        timerCancellables[stepID] = timer
    }

    private func cancelNotificationTask(for stepID: UUID) {
        notificationTasks[stepID]?.cancel()
        notificationTasks.removeValue(forKey: stepID)
    }

    private func computeRemainingSeconds(for state: TimerState) -> Int {
        if state.isRunning, let endDate = state.endDate {
            return max(0, Int(ceil(endDate.timeIntervalSinceNow)))
        }
        return max(0, state.remainingSeconds)
    }

    private func updateTimer(for stepID: UUID) {
        guard var state = activeTimers[stepID], state.isRunning else { return }

        let remaining: Int
        if let endDate = state.endDate {
            remaining = max(0, Int(ceil(endDate.timeIntervalSinceNow)))
        } else {
            remaining = max(0, state.remainingSeconds - 1)
        }

        if remaining <= 0 {
            finishTimer(for: stepID, playAlert: true)
            return
        }

        if state.remainingSeconds != remaining {
            state.remainingSeconds = remaining
            activeTimers[stepID] = state
        }
    }

    private func finishTimer(for stepID: UUID, playAlert: Bool, recordAlert: Bool = true) {
        let label = notificationTitles[stepID] ?? "Cook timer"
        stopTimer(for: stepID)
        cancelNotificationTask(for: stepID)
        activeTimers.removeValue(forKey: stepID)
        notificationTitles.removeValue(forKey: stepID)
        InkSlateNotificationService.shared.cancelCookTimerNotification(stepID: stepID)
        persistActiveTimers()

        if recordAlert && !completedTimerAlerts.contains(where: { $0.stepID == stepID }) {
            completedTimerAlerts.append(
                CompletedTimerAlert(stepID: stepID, title: label, completedAt: Date())
            )
        }

        if playAlert {
            playForegroundCompletionSoundAndHaptic()
        }
    }

    private func playForegroundCompletionSoundAndHaptic() {
        #if os(iOS)
        AudioServicesPlaySystemSound(1005)
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        #elseif os(macOS)
        NSSound.beep()
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        #endif
    }

    func reconcileRunningTimers() {
        var didChange = false
        var playedSound = false
        for stepID in Array(activeTimers.keys) {
            guard var state = activeTimers[stepID], state.isRunning else { continue }
            let remaining = computeRemainingSeconds(for: state)
            if remaining <= 0 {
                let expiredRecently: Bool = {
                    guard let endDate = state.endDate else { return true }
                    return abs(endDate.timeIntervalSinceNow) < 10
                }()
                let shouldPlay = expiredRecently && !playedSound
                if shouldPlay { playedSound = true }
                finishTimer(for: stepID, playAlert: shouldPlay, recordAlert: true)
                didChange = true
            } else if state.remainingSeconds != remaining {
                state.remainingSeconds = remaining
                activeTimers[stepID] = state
                didChange = true
            }
        }
        if didChange {
            persistActiveTimers()
        }
    }

    private func scheduleCookNotificationIfRunning(for stepID: UUID) {
        cancelNotificationTask(for: stepID)
        guard let state = activeTimers[stepID], state.isRunning else {
            InkSlateNotificationService.shared.cancelCookTimerNotification(stepID: stepID)
            return
        }
        guard computeRemainingSeconds(for: state) > 0 else {
            InkSlateNotificationService.shared.cancelCookTimerNotification(stepID: stepID)
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }

            // Resolve notification authorization FIRST so time spent in the system
            // permission prompt is accounted for when computing the final fire interval.
            if InkSlateNotificationService.shared.cookTimerNotificationsEnabled {
                let status = await InkSlateNotificationService.shared.authorizationStatus()
                if status == .notDetermined && !Task.isCancelled {
                    _ = await InkSlateNotificationService.shared.requestAuthorization()
                }
            }

            guard !Task.isCancelled else { return }
            guard let latest = self.activeTimers[stepID], latest.isRunning else {
                InkSlateNotificationService.shared.cancelCookTimerNotification(stepID: stepID)
                return
            }

            // Recompute remainingSeconds from endDate.timeIntervalSinceNow AFTER authorization.
            let latestRemaining: Int
            if let endDate = latest.endDate {
                latestRemaining = max(0, Int(ceil(endDate.timeIntervalSinceNow)))
            } else {
                latestRemaining = max(0, latest.remainingSeconds)
            }

            guard latestRemaining > 0, !Task.isCancelled else {
                InkSlateNotificationService.shared.cancelCookTimerNotification(stepID: stepID)
                return
            }

            let line = self.notificationTitles[stepID] ?? "Timer"
            await InkSlateNotificationService.shared.scheduleCookTimerNotificationIfNeeded(
                stepID: stepID,
                remainingSeconds: latestRemaining,
                title: "Cook timer",
                body: line
            )
            if Task.isCancelled || self.activeTimers[stepID]?.isRunning != true {
                InkSlateNotificationService.shared.cancelCookTimerNotification(stepID: stepID)
            }
        }
        notificationTasks[stepID] = task
    }

    func timeString(from seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let remainingSeconds = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        }
        return String(format: "%02d:%02d", minutes, remainingSeconds)
    }

    deinit {
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        lifecycleObservers.removeAll()
        timerCancellables.values.forEach { $0.cancel() }
        timerCancellables.removeAll()
        notificationTasks.values.forEach { $0.cancel() }
        notificationTasks.removeAll()
    }

    private struct PersistedTimerSnapshot: Codable {
        var stepID: UUID
        var totalSeconds: Int
        var remainingSeconds: Int
        var isRunning: Bool
        var endDate: Date?
        var notificationTitle: String?
        var savedAt: Date
    }

    private func persistActiveTimers() {
        if activeTimers.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.persistenceKey)
            return
        }
        let now = Date()
        let snapshots = activeTimers.map { id, state in
            PersistedTimerSnapshot(
                stepID: id,
                totalSeconds: state.totalSeconds,
                remainingSeconds: computeRemainingSeconds(for: state),
                isRunning: state.isRunning,
                endDate: state.isRunning ? state.endDate : nil,
                notificationTitle: notificationTitles[id],
                savedAt: now
            )
        }
        if let data = try? JSONEncoder().encode(snapshots) {
            UserDefaults.standard.set(data, forKey: Self.persistenceKey)
        }
    }

    private func restorePersistedTimers() {
        guard let data = UserDefaults.standard.data(forKey: Self.persistenceKey),
              let snapshots = try? JSONDecoder().decode([PersistedTimerSnapshot].self, from: data)
        else { return }

        for snap in snapshots where snap.remainingSeconds > 0 {
            let remaining: Int
            let resolvedEndDate: Date?
            if snap.isRunning {
                let endDate = snap.endDate ?? snap.savedAt.addingTimeInterval(TimeInterval(snap.remainingSeconds))
                remaining = max(0, Int(ceil(endDate.timeIntervalSinceNow)))
                resolvedEndDate = endDate
            } else {
                remaining = max(0, snap.remainingSeconds)
                resolvedEndDate = nil
            }
            guard remaining > 0 else { continue }

            activeTimers[snap.stepID] = TimerState(
                totalSeconds: snap.totalSeconds,
                remainingSeconds: remaining,
                isRunning: snap.isRunning,
                endDate: resolvedEndDate
            )
            if let title = snap.notificationTitle {
                notificationTitles[snap.stepID] = title
            }

            if snap.isRunning {
                startTickTimer(for: snap.stepID)
                scheduleCookNotificationIfRunning(for: snap.stepID)
            }
        }

        persistActiveTimers()
    }

    func activeTimerRows(for recipe: Recipe) -> [RecipeCardTimerRow] {
        guard !activeTimers.isEmpty else { return [] }
        var rows: [RecipeCardTimerRow] = []
        let cookId = RecipeTimerStepID.cookTime(for: recipe)
        if let state = activeTimers[cookId] {
            rows.append(
                RecipeCardTimerRow(
                    id: cookId,
                    title: "Cook",
                    remainingSeconds: state.remainingSeconds,
                    isRunning: state.isRunning
                )
            )
        }
        for (index, step) in recipe.recipeSteps.enumerated() {
            guard let state = activeTimers[step.id] else { continue }
            rows.append(
                RecipeCardTimerRow(
                    id: step.id,
                    title: "Step \(index + 1)",
                    remainingSeconds: state.remainingSeconds,
                    isRunning: state.isRunning
                )
            )
        }
        return rows
    }
}

struct RecipeCardTimerRow: Identifiable, Equatable {
    let id: UUID
    let title: String
    let remainingSeconds: Int
    let isRunning: Bool
}
