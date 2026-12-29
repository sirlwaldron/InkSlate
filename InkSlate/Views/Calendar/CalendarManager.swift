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
        let sid = event.eventIdentifier ?? ""
        let start = event.startDate?.timeIntervalSince1970 ?? 0
        return "\(sid)-\(start)"
    }
}

#if canImport(UIKit)
func inkEventCalendarColor(for event: EKEvent) -> Color {
    guard let cg = event.calendar?.cgColor else { return .blue }
    return Color(UIColor(cgColor: cg))
}
#else
func inkEventCalendarColor(for event: EKEvent) -> Color {
    guard let cg = event.calendar?.cgColor, let ns = NSColor(cgColor: cg) else { return .blue }
    return Color(nsColor: ns)
}
#endif

// MARK: - Calendar Manager
@MainActor
final class CalendarManager: ObservableObject {
    static let shared = CalendarManager()

    @Published var selectedDate = Date()
    @Published var events: [EKEvent] = []
    @Published private(set) var eventsByDay: [Date: [EKEvent]] = [:]
    @Published var allCalendars: [EKCalendar] = []
    @Published var selectedCalendars: Set<String> = []
    @Published var isLoading = false
    @Published var authorizationStatus: EKAuthorizationStatus = .notDetermined
    @Published var searchQuery: String = ""

    let store = EKEventStore()
    private let selectedCalendarsKey = "selectedCalendarIdentifiers"
    private let hasCustomizedSelectionKey = "hasCustomizedCalendarSelection"
    private var hasUserCustomizedSelection = false
    private var reloadTask: Task<Void, Never>?
    private var storeChangeTask: Task<Void, Never>?
    private var loadToken = UUID()

    private var dayCalendar: Calendar { Calendar.current }

    init() {
        authorizationStatus = EKEventStore.authorizationStatus(for: .event)
        hasUserCustomizedSelection = UserDefaults.standard.bool(forKey: hasCustomizedSelectionKey)
        if let saved = UserDefaults.standard.array(forKey: selectedCalendarsKey) as? [String] {
            selectedCalendars = Set(saved)
        }
        NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: store,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleStoreChanged()
            }
        }
    }

    /// Debounce iCloud/Calendar sync bursts so the UI doesn’t thrash mid-update.
    private func handleStoreChanged() {
        storeChangeTask?.cancel()
        storeChangeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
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
        authorizationStatus = EKEventStore.authorizationStatus(for: .event)
    }

    /// Requests full calendar access only while status is still `.notDetermined`.
    /// After the user chooses (full, write-only, or deny), the system will not show the dialog again —
    /// upgrades must go through Settings. Avoid calling `requestFullAccessToEvents()` for `.writeOnly`
    /// or it can keep re-prompting.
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
            await reloadEverything()
        }
    }

    /// Re-check TCC status after the user may have changed it in Settings (no system prompt).
    func refreshAccessFromSettings() {
        refreshAuthorizationStatus()
        if canReadEvents {
            reloadEvents()
        }
    }

    private func reloadEverything() async {
        loadCalendars()
        try? await Task.sleep(nanoseconds: 100_000_000)
        loadEvents(center: selectedDate)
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
        if canReadEvents {
            reloadEvents()
        } else {
            events = []
            eventsByDay = [:]
        }
    }

    func loadEvents(center: Date? = nil) {
        guard canReadEvents else {
            events = []
            eventsByDay = [:]
            isLoading = false
            return
        }

        reloadTask?.cancel()
        let token = UUID()
        loadToken = token

        isLoading = true

        let base = center ?? selectedDate
        let cal = dayCalendar
        let startOfBase = cal.startOfDay(for: base)
        let startDate = cal.date(byAdding: .month, value: -24, to: startOfBase) ?? startOfBase
        let endDate = cal.date(byAdding: .month, value: 24, to: startOfBase) ?? startOfBase

        let visibleCalendarIDs: [String] = (!hasUserCustomizedSelection && selectedCalendars.isEmpty)
            ? allCalendars.map(\.calendarIdentifier)
            : allCalendars.compactMap { selectedCalendars.contains($0.calendarIdentifier) ? $0.calendarIdentifier : nil }

        guard !visibleCalendarIDs.isEmpty else {
            events = []
            eventsByDay = [:]
            isLoading = false
            return
        }

        reloadTask = Task { @MainActor [weak self] in
            guard let self else { return }

            let calendars = visibleCalendarIDs.compactMap { self.store.calendar(withIdentifier: $0) }
            let predicate = self.store.predicateForEvents(withStart: startDate, end: endDate, calendars: calendars)
            let fetched = self.store.events(matching: predicate).sorted { $0.startDate < $1.startDate }
            let grouped = Self.groupEventsByDay(fetched, calendar: cal)

            guard !Task.isCancelled, self.loadToken == token else { return }
            self.events = fetched
            self.eventsByDay = grouped
            self.isLoading = false
        }
    }

    func eventsForDay(_ date: Date) -> [EKEvent] {
        let dayStart = dayCalendar.startOfDay(for: date)
        guard let list = eventsByDay[dayStart], !list.isEmpty else { return [] }
        var seen = Set<String>()
        return list.filter { event in
            let key = "\(event.eventIdentifier ?? "")-\(event.startDate?.timeIntervalSince1970 ?? 0)"
            return seen.insert(key).inserted
        }
    }

    /// Map an EventKit all-day timestamp to its local day key.
    /// Per Apple's `EKEvent.h`, floating all-day dates are expressed in the local timezone.
    static func allDayCivilDay(from date: Date, displayCalendar cal: Calendar) -> Date {
        cal.startOfDay(for: date)
    }

    private static func groupEventsByDay(_ events: [EKEvent], calendar cal: Calendar) -> [Date: [EKEvent]] {
        var dict: [Date: [EKEvent]] = [:]

        for event in events {
            if event.isAllDay {
                // Per Apple's EKEvent.h, all-day endDate is inclusive (23:59:59 on the last day).
                // Handle the edge case where endDate is exact local midnight on a subsequent day.
                let startDay = allDayCivilDay(from: event.startDate, displayCalendar: cal)
                let effectiveEndDate: Date
                if event.endDate > startDay && cal.startOfDay(for: event.endDate) == event.endDate {
                    effectiveEndDate = event.endDate.addingTimeInterval(-1)
                } else {
                    effectiveEndDate = event.endDate
                }
                let endDay = max(startDay, allDayCivilDay(from: effectiveEndDate, displayCalendar: cal))
                var d = startDay
                while d <= endDay {
                    dict[d, default: []].append(event)
                    guard let next = cal.date(byAdding: .day, value: 1, to: d) else { break }
                    let normalizedNext = cal.startOfDay(for: next)
                    guard normalizedNext > d else { break }
                    d = normalizedNext
                }
            } else {
                // Timed events: walk days with exclusive end semantics so an event that
                // ends exactly at midnight does not paint the following day.
                var d = cal.startOfDay(for: event.startDate)
                while true {
                    guard let rawNext = cal.date(byAdding: .day, value: 1, to: d) else { break }
                    let dayEnd = cal.startOfDay(for: rawNext)
                    guard dayEnd > d else { break }
                    // `startDate >= d` keeps zero-length events that start exactly at midnight
                    // (their end is not > d) while still excluding events that merely end at midnight.
                    if event.startDate < dayEnd && (event.endDate > d || event.startDate >= d) {
                        dict[d, default: []].append(event)
                    }
                    guard event.endDate > dayEnd else { break }
                    d = dayEnd
                }
            }
        }

        for (k, v) in dict {
            dict[k] = v.sorted { $0.startDate < $1.startDate }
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
        loadEvents(center: selectedDate)
    }

    private func saveCalendarSelection() {
        UserDefaults.standard.set(hasUserCustomizedSelection, forKey: hasCustomizedSelectionKey)
        UserDefaults.standard.set(Array(selectedCalendars), forKey: selectedCalendarsKey)
    }

    func reloadEvents() {
        loadCalendars()
        loadEvents(center: selectedDate)
    }

    /// Returns false (and tells the user) when EventKit refuses, e.g. a read-only or subscribed calendar.
    @discardableResult
    func deleteEvent(_ event: EKEvent) -> Bool {
        do {
            try store.remove(event, span: .thisEvent, commit: true)
            reloadEvents()
            return true
        } catch {
            ErrorHandlingService.shared.reportOperationFailure(
                module: "Calendar",
                detail: "Couldn't delete the event: \(error.localizedDescription)"
            )
            return false
        }
    }
}
