import SwiftUI
@preconcurrency import EventKit
import Combine
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Sheet/detail selection wrapper — avoids retroactive `EKEvent: Identifiable` (can trap at launch on newer SDKs).
struct IdentifiedCalendarEvent: Identifiable {
    let event: EKEvent
    var id: String {
        CalendarManager.eventDedupeKey(for: event)
    }
}

#if canImport(UIKit)
func inkCalendarColor(for calendar: EKCalendar?) -> Color {
    guard let cg = calendar?.cgColor else { return .blue }
    return Color(UIColor(cgColor: cg))
}

func inkEventCalendarColor(for event: EKEvent) -> Color {
    inkCalendarColor(for: event.calendar)
}
#else
func inkCalendarColor(for calendar: EKCalendar?) -> Color {
    guard let cg = calendar?.cgColor, let ns = NSColor(cgColor: cg) else { return .blue }
    return Color(nsColor: ns)
}

func inkEventCalendarColor(for event: EKEvent) -> Color {
    inkCalendarColor(for: event.calendar)
}
#endif

private final class CalendarFetchCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

// MARK: - Calendar Manager
@MainActor
final class CalendarManager: ObservableObject {
    static let shared = CalendarManager()

    @Published var selectedDate = Date()
    @Published var events: [EKEvent] = []
    @Published private(set) var eventsByDay: [Date: [EKEvent]] = [:]
    @Published var allCalendars: [EKCalendar] = []
    @Published var selectedCalendars: Set<String> = []
    @Published var authorizationStatus: EKAuthorizationStatus = .notDetermined

    let store = EKEventStore()
    private let selectedCalendarsKey = "selectedCalendarIdentifiers"
    private let hasCustomizedSelectionKey = "hasCustomizedCalendarSelection"
    private let fetchQueue = DispatchQueue(label: "com.inkslate.calendar.eventkit.fetch", qos: .userInitiated)
    private let defaultHalfWindowMonths = 12
    private let boundaryRefetchMarginMonths = 3

    private var hasUserCustomizedSelection = false
    private var reloadTask: Task<Void, Never>?
    private var storeChangeTask: Task<Void, Never>?
    private nonisolated(unsafe) var storeChangedObserver: NSObjectProtocol?
    private var loadToken = UUID()
    private var lastKnownAuthStatus: EKAuthorizationStatus

    private(set) var activeCenterDate: Date = Date()
    private(set) var lastLoadedCenter: Date?
    private var activeMonthsBefore: Int = 12
    private var activeMonthsAfter: Int = 12
    private var loadedWindowStart: Date?
    private var loadedWindowEnd: Date?
    private var loadedCalendarIDs: Set<String> = []

    private var dayCalendar: Calendar { Calendar.autoupdatingCurrent }

    init() {
        let initialStatus = EKEventStore.authorizationStatus(for: .event)
        authorizationStatus = initialStatus
        lastKnownAuthStatus = initialStatus
        hasUserCustomizedSelection = UserDefaults.standard.bool(forKey: hasCustomizedSelectionKey)
        if let saved = UserDefaults.standard.array(forKey: selectedCalendarsKey) as? [String] {
            selectedCalendars = Set(saved)
        }
        storeChangedObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: store,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleStoreChanged()
            }
        }
    }

    deinit {
        if let storeChangedObserver {
            NotificationCenter.default.removeObserver(storeChangedObserver)
        }
    }

    /// Debounce iCloud/Calendar sync bursts (300ms) so the UI does not thrash mid-update.
    private func handleStoreChanged() {
        storeChangeTask?.cancel()
        storeChangeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            self?.reloadEvents()
        }
    }

    var canReadEvents: Bool {
        authorizationStatus == .fullAccess
    }

    var canWriteEvents: Bool {
        authorizationStatus == .fullAccess || authorizationStatus == .writeOnly
    }

    func refreshAuthorizationStatus() {
        let newStatus = EKEventStore.authorizationStatus(for: .event)
        let transitionedToFullAccess = (lastKnownAuthStatus != .fullAccess && newStatus == .fullAccess)
        let lostFullAccess = (lastKnownAuthStatus == .fullAccess && newStatus != .fullAccess)
        lastKnownAuthStatus = newStatus

        if authorizationStatus != newStatus {
            authorizationStatus = newStatus
        }

        if transitionedToFullAccess {
            store.reset()
            invalidateLoadedWindow()
        } else if lostFullAccess {
            clearLoadedEvents()
            allCalendars = []
        }
    }

    /// Requests full calendar access only while status is still `.notDetermined`.
    /// After the user chooses (full, write-only, or deny), upgrades must go through Settings.
    func requestAccess() async {
        refreshAuthorizationStatus()
        guard authorizationStatus == .notDetermined else {
            if canReadEvents {
                await reloadEverything()
            }
            return
        }
        do {
            _ = try await store.requestFullAccessToEvents()
        } catch {
            #if DEBUG
            print("Calendar access request failed: \(error.localizedDescription)")
            #endif
        }
        refreshAuthorizationStatus()
        if canReadEvents {
            store.reset()
            invalidateLoadedWindow()
            await reloadEverything()
        }
    }

    /// Re-check TCC status after the user may have changed it in Settings (no system prompt).
    func refreshAccessFromSettings() {
        let previousStatus = authorizationStatus
        refreshAuthorizationStatus()
        if canReadEvents {
            if previousStatus != .fullAccess {
                store.reset()
                invalidateLoadedWindow()
                reloadEvents()
            } else if loadedWindowStart == nil {
                reloadEvents()
            } else {
                loadCalendars()
                loadEvents(
                    center: activeCenterDate,
                    monthsBefore: activeMonthsBefore,
                    monthsAfter: activeMonthsAfter,
                    force: false
                )
            }
        }
    }

    private func reloadEverything() async {
        loadCalendars()
        try? await Task.sleep(nanoseconds: 100_000_000)
        loadEvents(center: activeCenterDate, force: true)
    }

    func loadCalendars() {
        allCalendars = store.calendars(for: .event)
        let validIDs = Set(allCalendars.map(\.calendarIdentifier))
        if hasUserCustomizedSelection {
            let pruned = selectedCalendars.intersection(validIDs)
            if pruned != selectedCalendars {
                selectedCalendars = pruned
                saveCalendarSelection()
            }
        } else {
            selectedCalendars = validIDs
            UserDefaults.standard.set(Array(selectedCalendars), forKey: selectedCalendarsKey)
        }
    }

    func resetSelection() {
        selectedCalendars = []
        hasUserCustomizedSelection = false
        UserDefaults.standard.removeObject(forKey: selectedCalendarsKey)
        UserDefaults.standard.removeObject(forKey: hasCustomizedSelectionKey)
        invalidateLoadedWindow()
        if canReadEvents {
            reloadEvents()
        } else {
            clearLoadedEvents()
        }
    }

    private func invalidateLoadedWindow() {
        loadedWindowStart = nil
        loadedWindowEnd = nil
        loadedCalendarIDs = []
        lastLoadedCenter = nil
    }

    private func clearLoadedEvents() {
        reloadTask?.cancel()
        events = []
        eventsByDay = [:]
        invalidateLoadedWindow()
    }

    private func isWindowCovered(
        for base: Date,
        monthsBefore: Int,
        monthsAfter: Int,
        calendarIDs: Set<String>,
        calendar cal: Calendar
    ) -> Bool {
        guard let windowStart = loadedWindowStart,
              let windowEnd = loadedWindowEnd,
              loadedCalendarIDs == calendarIDs else {
            return false
        }

        let startOfBase = cal.startOfDay(for: base)
        let marginBefore = min(boundaryRefetchMarginMonths, max(1, monthsBefore))
        let marginAfter = min(boundaryRefetchMarginMonths, max(1, monthsAfter))

        let neededStart: Date
        if monthsBefore > defaultHalfWindowMonths {
            neededStart = cal.date(byAdding: .month, value: -monthsBefore, to: startOfBase) ?? startOfBase
        } else {
            neededStart = cal.date(byAdding: .month, value: -marginBefore, to: startOfBase) ?? startOfBase
        }

        let neededEnd: Date
        if monthsAfter > defaultHalfWindowMonths {
            neededEnd = cal.date(byAdding: .month, value: monthsAfter, to: startOfBase) ?? startOfBase
        } else {
            neededEnd = cal.date(byAdding: .month, value: marginAfter, to: startOfBase) ?? startOfBase
        }

        return neededStart >= windowStart && neededEnd <= windowEnd
    }

    func loadEvents(
        center: Date? = nil,
        monthsBefore: Int? = nil,
        monthsAfter: Int? = nil,
        force: Bool = false
    ) {
        guard canReadEvents else {
            clearLoadedEvents()
            return
        }

        if allCalendars.isEmpty {
            loadCalendars()
        }

        let base = center ?? activeCenterDate
        let before = max(1, monthsBefore ?? defaultHalfWindowMonths)
        let after = max(1, monthsAfter ?? defaultHalfWindowMonths)

        activeCenterDate = base
        activeMonthsBefore = before
        activeMonthsAfter = after

        let visibleCalendarIDs: [String] = (!hasUserCustomizedSelection && selectedCalendars.isEmpty)
            ? allCalendars.map(\.calendarIdentifier)
            : allCalendars.compactMap { selectedCalendars.contains($0.calendarIdentifier) ? $0.calendarIdentifier : nil }

        guard !visibleCalendarIDs.isEmpty else {
            clearLoadedEvents()
            return
        }

        let cal = dayCalendar
        let calendarIDSet = Set(visibleCalendarIDs)

        if !force && isWindowCovered(
            for: base,
            monthsBefore: before,
            monthsAfter: after,
            calendarIDs: calendarIDSet,
            calendar: cal
        ) {
            return
        }

        reloadTask?.cancel()
        let token = UUID()
        loadToken = token

        let startOfBase = cal.startOfDay(for: base)
        let startDate = cal.date(byAdding: .month, value: -before, to: startOfBase) ?? startOfBase
        let endDate = cal.date(byAdding: .month, value: after, to: startOfBase) ?? startOfBase

        let storeRef = self.store
        let queue = self.fetchQueue

        reloadTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }

            let cancelFlag = CalendarFetchCancellationFlag()
            let fetchedResult: ([EKEvent], [Date: [EKEvent]]) = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    queue.async {
                        if cancelFlag.isCancelled {
                            continuation.resume(returning: ([], [:]))
                            return
                        }
                        let calendars = visibleCalendarIDs.compactMap { storeRef.calendar(withIdentifier: $0) }
                        guard !calendars.isEmpty else {
                            continuation.resume(returning: ([], [:]))
                            return
                        }
                        let predicate = storeRef.predicateForEvents(
                            withStart: startDate,
                            end: endDate,
                            calendars: calendars
                        )
                        let raw = storeRef.events(matching: predicate)
                        if cancelFlag.isCancelled {
                            continuation.resume(returning: ([], [:]))
                            return
                        }
                        let sorted = Self.sortAndDedupeEvents(raw)
                        if cancelFlag.isCancelled {
                            continuation.resume(returning: ([], [:]))
                            return
                        }
                        let grouped = Self.groupEventsByDay(
                            sorted,
                            windowStart: startDate,
                            windowEnd: endDate,
                            calendar: cal
                        )
                        continuation.resume(returning: (sorted, grouped))
                    }
                }
            } onCancel: {
                cancelFlag.cancel()
            }

            guard !Task.isCancelled, self.loadToken == token else { return }
            self.events = fetchedResult.0
            self.eventsByDay = fetchedResult.1
            self.loadedWindowStart = startDate
            self.loadedWindowEnd = endDate
            self.loadedCalendarIDs = calendarIDSet
            self.lastLoadedCenter = base
        }
    }

    /// Returns pre-deduplicated, sorted events for the given day (O(1) dictionary lookup).
    func eventsForDay(_ date: Date) -> [EKEvent] {
        let dayStart = dayCalendar.startOfDay(for: date)
        return eventsByDay[dayStart] ?? []
    }

    nonisolated static func eventDedupeKey(for event: EKEvent) -> String {
        let sid = event.eventIdentifier ?? event.calendarItemIdentifier
        let start = event.startDate?.timeIntervalSince1970 ?? 0
        return "\(sid)-\(start)"
    }

    /// Maps an EventKit all-day timestamp to its local civil day key.
    /// Floating all-day events (`eventTimeZone == nil`) are already expressed in the local timezone.
    /// Non-floating all-day events (e.g. UTC-anchored) extract year/month/day in `eventTimeZone` first.
    nonisolated static func allDayCivilDay(
        from date: Date,
        eventTimeZone: TimeZone? = nil,
        displayCalendar cal: Calendar
    ) -> Date {
        guard let tz = eventTimeZone, tz != cal.timeZone else {
            return cal.startOfDay(for: date)
        }
        var sourceCal = cal
        sourceCal.timeZone = tz
        let comps = sourceCal.dateComponents([.year, .month, .day], from: date)
        return cal.date(from: comps).map { cal.startOfDay(for: $0) } ?? cal.startOfDay(for: date)
    }

    /// Computes inclusive civil start/end day bounds for an all-day event.
    nonisolated static func allDayCivilBounds(
        for event: EKEvent,
        displayCalendar cal: Calendar
    ) -> (startDay: Date, endDay: Date)? {
        guard let start = event.startDate, let end = event.endDate else { return nil }
        let tz = event.timeZone
        var sourceCal = cal
        if let tz {
            sourceCal.timeZone = tz
        }
        let startDay = allDayCivilDay(from: start, eventTimeZone: tz, displayCalendar: cal)
        let startInSource = sourceCal.startOfDay(for: start)
        let effectiveEndDate: Date
        if end > startInSource && sourceCal.startOfDay(for: end) == end {
            effectiveEndDate = end.addingTimeInterval(-1)
        } else {
            effectiveEndDate = end
        }
        let endDay = max(startDay, allDayCivilDay(from: effectiveEndDate, eventTimeZone: tz, displayCalendar: cal))
        return (startDay, endDay)
    }

    private nonisolated static func sortAndDedupeEvents(_ events: [EKEvent]) -> [EKEvent] {
        var seen = Set<String>()
        var unique: [EKEvent] = []
        unique.reserveCapacity(events.count)
        for event in events {
            guard event.startDate != nil, event.endDate != nil else { continue }
            let key = eventDedupeKey(for: event)
            if seen.insert(key).inserted {
                unique.append(event)
            }
        }
        unique.sort { lhs, rhs in
            let lStart = lhs.startDate ?? .distantPast
            let rStart = rhs.startDate ?? .distantPast
            if lStart != rStart { return lStart < rStart }
            return (lhs.title ?? "").localizedCaseInsensitiveCompare(rhs.title ?? "") == .orderedAscending
        }
        return unique
    }

    private nonisolated static func groupEventsByDay(
        _ events: [EKEvent],
        windowStart: Date,
        windowEnd: Date,
        calendar cal: Calendar
    ) -> [Date: [EKEvent]] {
        var dict: [Date: [EKEvent]] = [:]
        var seenPerDay: [Date: Set<String>] = [:]
        let minDay = cal.startOfDay(for: windowStart)
        let maxDay = cal.startOfDay(for: windowEnd)

        for event in events {
            guard let start = event.startDate, let end = event.endDate else { continue }
            let key = eventDedupeKey(for: event)

            if event.isAllDay {
                guard let bounds = allDayCivilBounds(for: event, displayCalendar: cal) else { continue }
                var d = max(bounds.startDay, minDay)
                let clampedEnd = min(bounds.endDay, maxDay)
                while d <= clampedEnd {
                    if seenPerDay[d, default: []].insert(key).inserted {
                        dict[d, default: []].append(event)
                    }
                    guard let next = cal.date(byAdding: .day, value: 1, to: d) else { break }
                    let normalizedNext = cal.startOfDay(for: next)
                    guard normalizedNext > d else { break }
                    d = normalizedNext
                }
            } else {
                // Timed events: walk days with exclusive end semantics so an event ending
                // exactly at midnight does not paint the following day.
                var d = max(cal.startOfDay(for: start), minDay)
                while d <= maxDay {
                    guard let rawNext = cal.date(byAdding: .day, value: 1, to: d) else { break }
                    let dayEnd = cal.startOfDay(for: rawNext)
                    guard dayEnd > d else { break }
                    if start < dayEnd && (end > d || start >= d) {
                        if seenPerDay[d, default: []].insert(key).inserted {
                            dict[d, default: []].append(event)
                        }
                    }
                    guard end > dayEnd else { break }
                    d = dayEnd
                }
            }
        }

        for (k, v) in dict {
            dict[k] = v.sorted { lhs, rhs in
                if lhs.isAllDay != rhs.isAllDay {
                    return lhs.isAllDay
                }
                let lStart = lhs.startDate ?? .distantPast
                let rStart = rhs.startDate ?? .distantPast
                if lStart != rStart { return lStart < rStart }
                return (lhs.title ?? "").localizedCaseInsensitiveCompare(rhs.title ?? "") == .orderedAscending
            }
        }
        return dict
    }

    func toggleCalendar(_ calendar: EKCalendar) {
        hasUserCustomizedSelection = true
        if selectedCalendars.contains(calendar.calendarIdentifier) {
            selectedCalendars.remove(calendar.calendarIdentifier)
        } else {
            selectedCalendars.insert(calendar.calendarIdentifier)
        }
        saveCalendarSelection()
        loadEvents(
            center: activeCenterDate,
            monthsBefore: activeMonthsBefore,
            monthsAfter: activeMonthsAfter,
            force: true
        )
    }

    private func saveCalendarSelection() {
        UserDefaults.standard.set(hasUserCustomizedSelection, forKey: hasCustomizedSelectionKey)
        UserDefaults.standard.set(Array(selectedCalendars), forKey: selectedCalendarsKey)
    }

    func reloadEvents() {
        loadCalendars()
        loadEvents(
            center: activeCenterDate,
            monthsBefore: activeMonthsBefore,
            monthsAfter: activeMonthsAfter,
            force: true
        )
    }

    /// Saves an event to EventKit using the requested recurrence span (`.thisEvent` or `.futureEvents`).
    /// Throws on failure so callers such as `EventEditorView` can reset and show an error alert.
    func saveEvent(_ event: EKEvent, span: EKSpan = .thisEvent) throws {
        reloadTask?.cancel()
        try store.save(event, span: span, commit: true)
        reloadEvents()
    }

    /// Removes an event from EventKit using the requested recurrence span (`.thisEvent` or `.futureEvents`).
    /// Throws on failure so callers such as `EventDetailView` can display an alert directly in context.
    func deleteEvent(_ event: EKEvent, span: EKSpan = .thisEvent) throws {
        reloadTask?.cancel()
        try store.remove(event, span: span, commit: true)
        reloadEvents()
    }
}
