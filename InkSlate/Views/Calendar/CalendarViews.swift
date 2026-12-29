import SwiftUI
@preconcurrency import EventKit
import Combine
#if canImport(UIKit)
import UIKit
#endif
#if os(macOS)
import AppKit
#endif

// MARK: - Identified Day (navigation)
struct IdentifiedDay: Identifiable, Hashable {
    let date: Date
    var id: TimeInterval {
        Calendar.autoupdatingCurrent.startOfDay(for: date).timeIntervalSince1970
    }
}

// MARK: - Default New Event Helper
private func defaultNewEventStart(for referenceDate: Date) -> Date {
    let cal = Calendar.autoupdatingCurrent
    if cal.isDateInToday(referenceDate) {
        return Date()
    }
    var components = cal.dateComponents([.year, .month, .day], from: referenceDate)
    components.hour = 9
    components.minute = 0
    return cal.date(from: components) ?? referenceDate
}

// MARK: - Main Calendar View
struct CalendarMainView: View {
    @ObservedObject private var manager = CalendarManager.shared
    @State private var showingSettings = false
    @State private var showingUpcomingEvents = false
    @State private var showingCreateEvent = false
    @State private var dayDestination: IdentifiedDay?
    @State private var currentMonth = Date()
    @State private var showingYearView = false

    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()

                if hasAccess {
                    VStack(spacing: DesignSystem.Spacing.lg) {
                        CalendarHeader(
                            currentMonth: $currentMonth,
                            showingYearView: $showingYearView,
                            onToday: {
                                let today = Date()
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    manager.selectedDate = today
                                    currentMonth = today
                                }
                                manager.loadEvents(center: today)
                            },
                            onCreateEvent: { showingCreateEvent = true },
                            onUpcoming: { showingUpcomingEvents = true },
                            onSettings: { showingSettings = true }
                        )
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                        .padding(.top, DesignSystem.Spacing.sm)

                        CombinedCalendarView(
                            manager: manager,
                            currentMonth: $currentMonth,
                            onDaySelected: { date in
                                manager.selectedDate = date
                                dayDestination = IdentifiedDay(date: date)
                            }
                        )
                    }
                    .overlay {
                        if showingYearView {
                            YearView(
                                currentYear: Calendar.autoupdatingCurrent.component(.year, from: currentMonth),
                                selectedMonth: $currentMonth,
                                isPresented: $showingYearView
                            )
                            .transition(.scale.combined(with: .opacity))
                            .zIndex(1000)
                            .animation(.spring(response: 0.3), value: showingYearView)
                        }
                    }
                } else {
                    PermissionView(
                        status: manager.authorizationStatus,
                        onRequest: { await manager.requestAccess() },
                        onRecheck: { manager.refreshAccessFromSettings() }
                    )
                }
            }
            .navigationBarHiddenIfPossible(true)
            .navigationDestination(item: $dayDestination) { day in
                DayEventsView(date: day.date, manager: manager)
            }
            .inkSlateSheet(isPresented: $showingSettings) {
                CalendarSettingsView(manager: manager)
            }
            .inkSlateSheet(isPresented: $showingUpcomingEvents) {
                UpcomingEventsListView(manager: manager)
            }
            .inkSlateSheet(isPresented: $showingCreateEvent) {
                EventEditorView(
                    event: nil,
                    startTime: defaultNewEventStart(for: manager.selectedDate),
                    manager: manager
                )
            }
            .onChange(of: showingUpcomingEvents) { _, isShowing in
                if !isShowing {
                    manager.loadEvents(center: currentMonth)
                }
            }
            .onAppear {
                manager.refreshAuthorizationStatus()
                if manager.canReadEvents {
                    manager.loadEvents(center: currentMonth)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.didBecomeActive)) { _ in
                manager.refreshAccessFromSettings()
            }
            .onChange(of: currentMonth) { _, newMonth in
                manager.loadEvents(center: newMonth)
            }
        }
    }

    private var hasAccess: Bool {
        manager.canReadEvents
    }
}

// MARK: - Calendar Header
struct CalendarHeader: View {
    @Binding var currentMonth: Date
    @Binding var showingYearView: Bool
    let onToday: () -> Void
    let onCreateEvent: () -> Void
    let onUpcoming: () -> Void
    let onSettings: () -> Void

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.md) {
            HStack(spacing: DesignSystem.Spacing.md) {
                monthStepButton(systemName: "chevron.left", label: "Previous month") {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        currentMonth = Calendar.autoupdatingCurrent.date(byAdding: .month, value: -1, to: currentMonth) ?? currentMonth
                    }
                }
                Spacer(minLength: 0)
                Button(action: { withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) { showingYearView.toggle() } }) {
                    Text(currentMonth, format: .dateTime.month(.wide).year())
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                        .padding(.vertical, DesignSystem.Spacing.sm + 2)
                        .background(
                            Capsule()
                                .fill(DesignSystem.Colors.backgroundSecondary)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityHint("Double tap to choose a month or year")
                Spacer(minLength: 0)
                monthStepButton(systemName: "chevron.right", label: "Next month") {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        currentMonth = Calendar.autoupdatingCurrent.date(byAdding: .month, value: 1, to: currentMonth) ?? currentMonth
                    }
                }
            }

            HStack(spacing: DesignSystem.Spacing.sm) {
                Button(action: onToday) {
                    HStack(spacing: 6) {
                        Image(systemName: "sun.max.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Today")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundColor(DesignSystem.Colors.accent)
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                    .padding(.vertical, DesignSystem.Spacing.sm + 2)
                    .background(
                        Capsule()
                            .fill(DesignSystem.Colors.accent.opacity(0.1))
                            .overlay(
                                Capsule()
                                    .stroke(DesignSystem.Colors.accent.opacity(0.35), lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityHint("Recenter calendar on today")

                Spacer(minLength: 0)

                Button(action: onCreateEvent) {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(DesignSystem.Colors.textInverse)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(DesignSystem.Colors.accent))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Create event")

                Button(action: onUpcoming) {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(DesignSystem.Colors.backgroundSecondary))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Upcoming events")

                Button(action: onSettings) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(DesignSystem.Colors.backgroundSecondary))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Calendar settings")
            }
        }
        .padding(.vertical, DesignSystem.Spacing.md + 2)
        .padding(.horizontal, DesignSystem.Spacing.md)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xxl + 4, style: .continuous)
                .fill(DesignSystem.Colors.surface)
                .shadow(color: DesignSystem.Shadows.small, radius: 14, x: 0, y: 5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xxl + 4, style: .continuous)
                .stroke(DesignSystem.Colors.border.opacity(0.4), lineWidth: 1)
        )
    }

    private func monthStepButton(systemName: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .frame(width: 38, height: 38)
                .background(Circle().fill(DesignSystem.Colors.backgroundSecondary))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Year View
struct YearView: View {
    let currentYear: Int
    @State private var displayedYear: Int
    @Binding var selectedMonth: Date
    @Binding var isPresented: Bool

    init(currentYear: Int, selectedMonth: Binding<Date>, isPresented: Binding<Bool>) {
        self.currentYear = currentYear
        _displayedYear = State(initialValue: currentYear)
        _selectedMonth = selectedMonth
        _isPresented = isPresented
    }

    private var months: [Date] {
        let cal = Calendar.autoupdatingCurrent
        return (1...12).compactMap { month in
            var components = DateComponents()
            components.year = displayedYear
            components.month = month
            components.day = 1
            return cal.date(from: components)
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.3)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation {
                        isPresented = false
                    }
                }

            VStack(spacing: 0) {
                HStack {
                    Button(action: {
                        withAnimation {
                            displayedYear -= 1
                        }
                    }) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(DesignSystem.Colors.backgroundSecondary))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Previous year")

                    Spacer()

                    Text(verbatim: "\(displayedYear)")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    Spacer()

                    Button(action: {
                        withAnimation {
                            displayedYear += 1
                        }
                    }) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(DesignSystem.Colors.backgroundSecondary))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Next year")
                }
                .padding(.horizontal, DesignSystem.Spacing.xl)
                .padding(.vertical, DesignSystem.Spacing.lg)

                LazyVGrid(columns: [
                    GridItem(.flexible(), spacing: DesignSystem.Spacing.md),
                    GridItem(.flexible(), spacing: DesignSystem.Spacing.md),
                    GridItem(.flexible(), spacing: DesignSystem.Spacing.md)
                ], spacing: DesignSystem.Spacing.lg) {
                    ForEach(months, id: \.self) { month in
                        MonthMiniView(month: month, selectedMonth: $selectedMonth, isPresented: $isPresented)
                    }
                }
                .padding(.horizontal, DesignSystem.Spacing.xl)
                .padding(.bottom, DesignSystem.Spacing.xl)
            }
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xxl + 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xxl + 8, style: .continuous)
                    .stroke(DesignSystem.Colors.border.opacity(0.35), lineWidth: 1)
            )
            .padding(DesignSystem.Spacing.xl)
            .shadow(color: DesignSystem.Shadows.small, radius: 24, x: 0, y: 12)
        }
        .onAppear {
            displayedYear = currentYear
        }
        .onChange(of: currentYear) { _, newValue in
            if isPresented {
                displayedYear = newValue
            }
        }
    }
}

// MARK: - Month Mini View
struct MonthMiniView: View {
    let month: Date
    @Binding var selectedMonth: Date
    @Binding var isPresented: Bool

    private var isSelected: Bool {
        Calendar.autoupdatingCurrent.isDate(month, equalTo: selectedMonth, toGranularity: .month)
    }

    private var isCurrentMonth: Bool {
        Calendar.autoupdatingCurrent.isDate(month, equalTo: Date(), toGranularity: .month)
    }

    var body: some View {
        Button(action: {
            withAnimation {
                selectedMonth = month
                isPresented = false
            }
        }) {
            VStack(spacing: 8) {
                Text(month, format: .dateTime.month(.abbreviated))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(
                        isSelected ? .white :
                        isCurrentMonth ? DesignSystem.Colors.accent :
                        DesignSystem.Colors.textPrimary
                    )

                MonthMiniGrid(month: month, isSelected: isSelected)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, DesignSystem.Spacing.lg)
            .padding(.horizontal, DesignSystem.Spacing.md)
            .background(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl + 2, style: .continuous)
                    .fill(isSelected ? DesignSystem.Colors.accent : DesignSystem.Colors.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl + 2, style: .continuous)
                    .stroke(isCurrentMonth && !isSelected ? DesignSystem.Colors.accent.opacity(0.55) : Color.clear, lineWidth: 1.5)
            )
            .shadow(color: isSelected ? DesignSystem.Colors.accent.opacity(0.25) : Color.clear, radius: 10, x: 0, y: 4)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Localized Weekday Symbols Helper
private func localizedWeekdaySymbols(calendar: Calendar = .autoupdatingCurrent) -> [String] {
    let symbols = calendar.veryShortWeekdaySymbols
    guard !symbols.isEmpty else { return ["S", "M", "T", "W", "T", "F", "S"] }
    let startIndex = max(0, min(calendar.firstWeekday - 1, symbols.count - 1))
    return Array(symbols[startIndex...]) + Array(symbols[..<startIndex])
}

// MARK: - Month Mini Grid
struct MonthMiniGrid: View {
    let month: Date
    let isSelected: Bool

    private var monthDates: [[Date]] {
        let cal = Calendar.autoupdatingCurrent
        guard let startOfMonth = cal.date(from: cal.dateComponents([.year, .month], from: month)),
              let dayRange = cal.range(of: .day, in: .month, for: startOfMonth) else {
            return []
        }
        let firstWeekday = cal.component(.weekday, from: startOfMonth)
        let firstWeekdayOffset = (firstWeekday - cal.firstWeekday + 7) % 7

        var dates: [Date] = []

        if firstWeekdayOffset > 0 {
            for offset in 1...firstWeekdayOffset {
                if let date = cal.date(byAdding: .day, value: -offset, to: startOfMonth) {
                    dates.append(date)
                }
            }
            dates.reverse()
        }

        for day in 0..<dayRange.count {
            if let date = cal.date(byAdding: .day, value: day, to: startOfMonth) {
                dates.append(date)
            }
        }

        let remainder = dates.count % 7
        let remaining = remainder == 0 ? 0 : (7 - remainder)
        if remaining > 0, let lastDate = dates.last {
            for day in 1...remaining {
                if let date = cal.date(byAdding: .day, value: day, to: lastDate) {
                    dates.append(date)
                }
            }
        }

        return dates.chunked(into: 7)
    }

    var body: some View {
        let cal = Calendar.autoupdatingCurrent
        VStack(spacing: 2) {
            HStack(spacing: 2) {
                ForEach(Array(localizedWeekdaySymbols(calendar: cal).enumerated()), id: \.offset) { _, day in
                    Text(day)
                        .font(.system(size: 8, weight: .medium))
                        .foregroundColor(isSelected ? Color.white.opacity(0.75) : DesignSystem.Colors.textTertiary)
                        .frame(maxWidth: .infinity)
                }
            }

            ForEach(Array(monthDates.enumerated()), id: \.offset) { _, week in
                HStack(spacing: 2) {
                    ForEach(Array(week.enumerated()), id: \.offset) { _, date in
                        let isCurrentMonth = cal.isDate(date, equalTo: month, toGranularity: .month)
                        let isToday = cal.isDateInToday(date)

                        Text("\(cal.component(.day, from: date))")
                            .font(.system(size: 9, weight: isToday ? .bold : .regular))
                            .foregroundColor(dayTextColor(isCurrentMonth: isCurrentMonth, isToday: isToday))
                            .frame(maxWidth: .infinity)
                            .frame(height: 14)
                            .background {
                                if isSelected && isToday && isCurrentMonth {
                                    Circle()
                                        .fill(Color.white.opacity(0.28))
                                }
                            }
                    }
                }
            }
        }
    }

    private func dayTextColor(isCurrentMonth: Bool, isToday: Bool) -> Color {
        if isSelected {
            if isCurrentMonth {
                return isToday ? .white : Color.white.opacity(0.92)
            }
            return Color.white.opacity(0.45)
        } else {
            if isCurrentMonth {
                return isToday ? DesignSystem.Colors.accent : DesignSystem.Colors.textPrimary
            }
            return DesignSystem.Colors.textTertiary
        }
    }
}

// MARK: - Combined Calendar View
struct CombinedCalendarView: View {
    @ObservedObject var manager: CalendarManager
    @Binding var currentMonth: Date
    let onDaySelected: (Date) -> Void

    var body: some View {
        ScrollView {
            MonthCalendarGrid(
                currentMonth: currentMonth,
                selectedDate: $manager.selectedDate,
                manager: manager,
                onDaySelected: onDaySelected
            )
            .padding(.bottom, DesignSystem.Spacing.sm)
            .background(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xxl + 4, style: .continuous)
                    .fill(DesignSystem.Colors.surface)
                    .shadow(color: DesignSystem.Shadows.small, radius: 14, x: 0, y: 5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xxl + 4, style: .continuous)
                    .stroke(DesignSystem.Colors.border.opacity(0.45), lineWidth: 1)
            )
            .padding(.horizontal, DesignSystem.Spacing.lg)
            .padding(.bottom, DesignSystem.Spacing.xxl)
        }
        .scrollIndicators(.hidden)
    }
}

// MARK: - Day Events View
struct DayEventsView: View {
    let date: Date
    @ObservedObject var manager: CalendarManager
    @State private var selectedEvent: IdentifiedCalendarEvent?
    @State private var showingEventEditor = false

    private var dayEvents: [EKEvent] {
        manager.eventsForDay(date)
    }

    private var allDayEvents: [EKEvent] {
        dayEvents.filter(\.isAllDay)
    }

    private var timedEvents: [EKEvent] {
        dayEvents.filter { !$0.isAllDay }
            .sorted { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
    }

    var body: some View {
        ZStack {
            DesignSystem.Colors.background.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.lg) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(formatDateHeader(date))
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                        Text(date, format: .dateTime.month(.wide).day().year())
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                        if !dayEvents.isEmpty {
                            Text("\(dayEvents.count) event\(dayEvents.count == 1 ? "" : "s")")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(DesignSystem.Colors.textTertiary)
                        }
                    }
                    .padding(.horizontal, DesignSystem.Spacing.xl)
                    .padding(.top, DesignSystem.Spacing.md)

                    if !dayEvents.isEmpty {
                        if !allDayEvents.isEmpty {
                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                                Text("ALL DAY")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(DesignSystem.Colors.textTertiary)
                                    .tracking(1.1)
                                    .padding(.horizontal, DesignSystem.Spacing.xl)

                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: DesignSystem.Spacing.md) {
                                        ForEach(Array(allDayEvents.enumerated()), id: \.offset) { _, event in
                                            AllDayEventChip(event: event)
                                                .onTapGesture { selectedEvent = IdentifiedCalendarEvent(event: event) }
                                        }
                                    }
                                    .padding(.horizontal, DesignSystem.Spacing.xl)
                                    .padding(.bottom, DesignSystem.Spacing.sm)
                                }
                            }
                        }

                        VStack(spacing: DesignSystem.Spacing.md) {
                            ForEach(Array(timedEvents.enumerated()), id: \.offset) { _, event in
                                EventRow(event: event)
                                    .onTapGesture { selectedEvent = IdentifiedCalendarEvent(event: event) }
                            }
                        }
                        .padding(.horizontal, DesignSystem.Spacing.xl)
                    } else {
                        VStack(spacing: DesignSystem.Spacing.lg) {
                            Image(systemName: "calendar.badge.plus")
                                .font(.system(size: 44, weight: .light))
                                .foregroundStyle(DesignSystem.Colors.textTertiary)
                            Text("No events this day")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                            Text("Add a new event to get started.")
                                .font(.system(size: 14))
                                .foregroundColor(DesignSystem.Colors.textTertiary)
                                .multilineTextAlignment(.center)
                            Button(action: { showingEventEditor = true }) {
                                HStack(spacing: 8) {
                                    Image(systemName: "plus.circle.fill")
                                    Text("Add Event")
                                }
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 14)
                                .background(DesignSystem.Colors.accent)
                                .cornerRadius(12)
                            }
                            .buttonStyle(.plain)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, DesignSystem.Spacing.xxl + 8)
                        .padding(.horizontal, DesignSystem.Spacing.xl)
                    }
                }
                .padding(.bottom, DesignSystem.Spacing.xxl)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle(date.formatted(.dateTime.month(.abbreviated).day()))
        .inlineNavigationTitle()
        .navigationBarHiddenIfPossible(false)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: { showingEventEditor = true }) {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                }
                .accessibilityLabel("Add event")
            }
        }
        .inkSlateSheet(item: $selectedEvent) { selection in
            EventDetailView(event: selection.event, manager: manager)
        }
        .inkSlateSheet(isPresented: $showingEventEditor) {
            EventEditorView(event: nil, startTime: defaultNewEventStart(for: date), manager: manager)
        }
        .onAppear {
            manager.loadEvents(center: date)
        }
    }

    private func formatDateHeader(_ date: Date) -> String {
        let cal = Calendar.autoupdatingCurrent
        if cal.isDateInToday(date) {
            return "Today"
        } else if cal.isDateInTomorrow(date) {
            return "Tomorrow"
        } else if cal.isDateInYesterday(date) {
            return "Yesterday"
        } else {
            return date.formatted(.dateTime.weekday(.wide))
        }
    }
}

// MARK: - Month Calendar Grid
struct MonthCalendarGrid: View {
    let currentMonth: Date
    @Binding var selectedDate: Date
    @ObservedObject var manager: CalendarManager
    let onDaySelected: (Date) -> Void

    private var monthDates: [[Date]] {
        let cal = Calendar.autoupdatingCurrent
        guard let startOfMonth = cal.date(from: cal.dateComponents([.year, .month], from: currentMonth)),
              let dayRange = cal.range(of: .day, in: .month, for: startOfMonth) else {
            return []
        }
        let firstWeekday = cal.component(.weekday, from: startOfMonth)
        let firstWeekdayOffset = (firstWeekday - cal.firstWeekday + 7) % 7

        var dates: [Date] = []

        if firstWeekdayOffset > 0 {
            for offset in 1...firstWeekdayOffset {
                if let date = cal.date(byAdding: .day, value: -offset, to: startOfMonth) {
                    dates.append(date)
                }
            }
            dates.reverse()
        }

        for day in 0..<dayRange.count {
            if let date = cal.date(byAdding: .day, value: day, to: startOfMonth) {
                dates.append(date)
            }
        }

        let remaining = max(0, 42 - dates.count)
        if remaining > 0, let lastDate = dates.last {
            for day in 1...remaining {
                if let date = cal.date(byAdding: .day, value: day, to: lastDate) {
                    dates.append(date)
                }
            }
        }

        return dates.chunked(into: 7)
    }

    var body: some View {
        let cal = Calendar.autoupdatingCurrent
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(Array(localizedWeekdaySymbols(calendar: cal).enumerated()), id: \.offset) { _, day in
                    Text(day)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.vertical, DesignSystem.Spacing.lg)
            .padding(.horizontal, DesignSystem.Spacing.xl)
            .background(DesignSystem.Colors.backgroundSecondary.opacity(0.55))

            Divider()
                .background(DesignSystem.Colors.border.opacity(0.35))

            ForEach(Array(monthDates.enumerated()), id: \.offset) { _, week in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(week.enumerated()), id: \.offset) { _, date in
                        let dayEvents = manager.eventsForDay(date)
                        let isSelected = cal.isDate(date, inSameDayAs: selectedDate)
                        let isToday = cal.isDateInToday(date)
                        let isCurrentMonth = cal.isDate(date, equalTo: currentMonth, toGranularity: .month)
                        let dayNum = cal.component(.day, from: date)

                        MonthDayCell(
                            date: date,
                            dayNumber: dayNum,
                            events: dayEvents,
                            isSelected: isSelected,
                            isToday: isToday,
                            isCurrentMonth: isCurrentMonth
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                                selectedDate = date
                            }
                            onDaySelected(date)
                        }
                    }
                }
                .padding(.horizontal, DesignSystem.Spacing.md)
                .padding(.vertical, DesignSystem.Spacing.xs)
            }
            .padding(.bottom, DesignSystem.Spacing.md)
        }
    }
}

struct MonthDayCell: View {
    private static let maxLines = 3

    let date: Date
    let dayNumber: Int
    let events: [EKEvent]
    let isSelected: Bool
    let isToday: Bool
    let isCurrentMonth: Bool

    /// Shows up to 3 event rows, or 2 event rows + "+N more" when more than 3 events exist,
    /// keeping every day cell a uniform height with >= 10pt legible typography.
    private var visibleEvents: [EKEvent] {
        if events.count > Self.maxLines {
            return Array(events.prefix(Self.maxLines - 1))
        }
        return events
    }

    private var overflowCount: Int {
        max(0, events.count - visibleEvents.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Spacer(minLength: 0)
                Text("\(dayNumber)")
                    .font(.system(size: 13.5, weight: isSelected || isToday ? .bold : .semibold))
                    .foregroundColor(dayNumberColor)
                    .frame(width: 26, height: 26)
                    .background(
                        Circle()
                            .fill(isSelected ? DesignSystem.Colors.accent : Color.clear)
                    )
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(visibleEvents.enumerated()), id: \.offset) { _, event in
                    HStack(alignment: .center, spacing: 3) {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(inkEventCalendarColor(for: event))
                            .frame(width: 3, height: 11)
                        Text(eventTitle(for: event))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(eventTitleColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 13)
                }

                if overflowCount > 0 {
                    Text("+\(overflowCount) more")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .lineLimit(1)
                        .frame(height: 13, alignment: .leading)
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 88, alignment: .topLeading)
        .padding(.horizontal, 3)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                .fill(cellFill)
        )
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                    .stroke(DesignSystem.Colors.accent.opacity(0.85), lineWidth: 1.75)
            } else if isToday && isCurrentMonth {
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                    .stroke(DesignSystem.Colors.accent.opacity(0.45), lineWidth: 1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText)
    }

    private var accessibilityLabelText: String {
        let dayString = date.formatted(.dateTime.weekday(.wide).month(.wide).day())
        if events.isEmpty {
            return "\(dayString), no events"
        }
        return "\(dayString), \(events.count) event\(events.count == 1 ? "" : "s")"
    }

    private var cellFill: Color {
        if isSelected { return DesignSystem.Colors.accent.opacity(0.14) }
        return Color.clear
    }

    private var dayNumberColor: Color {
        if isSelected { return .white }
        if isToday { return DesignSystem.Colors.accent }
        if isCurrentMonth { return DesignSystem.Colors.textPrimary }
        return DesignSystem.Colors.textTertiary
    }

    private var eventTitleColor: Color {
        if !isCurrentMonth { return DesignSystem.Colors.textTertiary }
        return DesignSystem.Colors.textPrimary
    }

    private func eventTitle(for event: EKEvent) -> String {
        let raw = (event.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "Event" : raw
    }
}

// MARK: - Event Row
struct EventRow: View {
    let event: EKEvent

    private var eventColor: Color {
        inkEventCalendarColor(for: event)
    }

    var body: some View {
        HStack(spacing: DesignSystem.Spacing.lg) {
            VStack(alignment: .leading, spacing: 2) {
                if let start = event.startDate {
                    Text(start, format: .dateTime.hour().minute())
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                } else {
                    Text("—")
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                }

                if let end = event.endDate {
                    Text(end, format: .dateTime.hour().minute())
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }
            .frame(width: 72, alignment: .leading)

            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(eventColor)
                .frame(width: 4)

            VStack(alignment: .leading, spacing: 4) {
                Text(event.title ?? "Untitled")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(DesignSystem.Colors.textPrimary)

                if let location = event.location, !location.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "mappin.circle.fill")
                            .font(.system(size: 11))
                        Text(location)
                            .font(.system(size: 13))
                    }
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, DesignSystem.Spacing.lg)
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl, style: .continuous)
                .fill(DesignSystem.Colors.backgroundSecondary.opacity(0.35))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl, style: .continuous)
                .stroke(DesignSystem.Colors.border.opacity(0.4), lineWidth: 1)
        )
        .shadow(color: DesignSystem.Shadows.small, radius: 6, x: 0, y: 2)
    }
}

// MARK: - All Day Event Chip
struct AllDayEventChip: View {
    let event: EKEvent

    private var eventColor: Color {
        inkEventCalendarColor(for: event)
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(eventColor)
                .frame(width: 7, height: 7)

            Text(event.title ?? "Untitled")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.vertical, DesignSystem.Spacing.md)
        .background(
            Capsule(style: .continuous)
                .fill(eventColor.opacity(0.12))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(eventColor.opacity(0.45), lineWidth: 1)
                )
        )
    }
}

// MARK: - Event Detail View
struct EventDetailView: View {
    let event: EKEvent
    @ObservedObject var manager: CalendarManager
    @Environment(\.dismiss) var dismiss
    @State private var showingDeleteConfirmation = false
    @State private var showingRecurringDeleteDialog = false
    @State private var showingDeleteError = false
    @State private var deleteErrorMessage = ""
    @State private var showingEdit = false
    @State private var refreshRevision = 0

    private var canModifyEvent: Bool {
        event.calendar?.allowsContentModifications == true
    }

    private var scheduleLines: (primary: String, secondary: String?) {
        let cal = Calendar.autoupdatingCurrent
        if event.isAllDay {
            if let bounds = CalendarManager.allDayCivilBounds(for: event, displayCalendar: cal) {
                if bounds.startDay == bounds.endDay {
                    return (
                        bounds.startDay.formatted(.dateTime.weekday(.wide).month(.wide).day().year()),
                        "All day"
                    )
                } else {
                    let startStr = bounds.startDay.formatted(.dateTime.month(.abbreviated).day().year())
                    let endStr = bounds.endDay.formatted(.dateTime.month(.abbreviated).day().year())
                    return ("\(startStr) – \(endStr)", "All day")
                }
            }
            return ("All day", nil)
        }

        guard let start = event.startDate, let end = event.endDate else {
            return ("Time unavailable", nil)
        }

        if cal.isDate(start, inSameDayAs: end) {
            let dateLine = start.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
            let timeLine = "\(start.formatted(date: .omitted, time: .shortened)) – \(end.formatted(date: .omitted, time: .shortened))"
            return (dateLine, timeLine)
        } else {
            let startStr = start.formatted(date: .abbreviated, time: .shortened)
            let endStr = end.formatted(date: .abbreviated, time: .shortened)
            return ("\(startStr) – \(endStr)", nil)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                let schedule = scheduleLines
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xl) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(inkEventCalendarColor(for: event))
                        .frame(height: 4)
                        .padding(.bottom, DesignSystem.Spacing.xs)

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                        Text(event.title ?? "Untitled")
                            .font(.system(size: 26, weight: .bold, design: .rounded))
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        if let calendar = event.calendar {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(inkCalendarColor(for: calendar))
                                    .frame(width: 9, height: 9)
                                Text(calendar.title)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                                if !calendar.allowsContentModifications {
                                    Text("Read-only")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(DesignSystem.Colors.textSecondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            Capsule()
                                                .fill(DesignSystem.Colors.backgroundSecondary)
                                        )
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.lg) {
                        HStack(alignment: .top, spacing: DesignSystem.Spacing.md) {
                            Image(systemName: event.isAllDay ? "calendar" : "clock.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(DesignSystem.Colors.accent)
                                .frame(width: 28, alignment: .center)

                            VStack(alignment: .leading, spacing: 4) {
                                Text(schedule.primary)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                                if let secondary = schedule.secondary {
                                    Text(secondary)
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundColor(DesignSystem.Colors.textSecondary)
                                }
                            }
                        }

                        if event.hasRecurrenceRules {
                            HStack(alignment: .center, spacing: DesignSystem.Spacing.md) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(DesignSystem.Colors.accent)
                                    .frame(width: 28, alignment: .center)
                                Text("Recurring event")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                            }
                        }

                        if let location = event.location, !location.isEmpty {
                            HStack(alignment: .top, spacing: DesignSystem.Spacing.md) {
                                Image(systemName: "mappin.circle.fill")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(DesignSystem.Colors.accent)
                                    .frame(width: 28, alignment: .center)
                                Text(location)
                                    .font(.system(size: 16))
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                            }
                        }

                        if let notes = event.notes, !notes.isEmpty {
                            Text(notes)
                                .font(.system(size: 15))
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                                .padding(DesignSystem.Spacing.lg)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                                        .fill(DesignSystem.Colors.backgroundSecondary.opacity(0.6))
                                )
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .background(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl, style: .continuous)
                            .fill(DesignSystem.Colors.surface)
                            .shadow(color: DesignSystem.Shadows.small, radius: 10, x: 0, y: 3)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl, style: .continuous)
                            .stroke(DesignSystem.Colors.border.opacity(0.35), lineWidth: 1)
                    )

                    if canModifyEvent {
                        Button(action: {
                            if event.hasRecurrenceRules {
                                showingRecurringDeleteDialog = true
                            } else {
                                showingDeleteConfirmation = true
                            }
                        }) {
                            HStack {
                                Image(systemName: "trash")
                                Text("Delete Event")
                            }
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.error)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, DesignSystem.Spacing.lg)
                            .background(
                                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                                    .fill(DesignSystem.Colors.error.opacity(0.12))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .id(refreshRevision)
                .padding(DesignSystem.Spacing.xl)
            }
            .background(DesignSystem.Colors.background)
            .navigationTitle("Event Details")
            .inlineNavigationTitle()
            .toolbar {
                if canModifyEvent {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Edit") { showingEdit = true }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") { dismiss() }
                }
            }
            .inkSlateSheet(isPresented: $showingEdit) {
                EventEditorView(event: event, startTime: nil, manager: manager)
            }
            .onAppear {
                refreshEvent()
            }
            .onChange(of: showingEdit) { _, isShowing in
                if !isShowing {
                    refreshEvent()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged, object: manager.store)) { _ in
                refreshEvent()
            }
            .alert("Delete Event", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) { }
                Button("Delete", role: .destructive) {
                    performDelete(span: .thisEvent)
                }
            } message: {
                Text("Are you sure you want to delete this event?")
            }
            .confirmationDialog(
                "Delete Recurring Event",
                isPresented: $showingRecurringDeleteDialog,
                titleVisibility: .visible
            ) {
                Button("This Event Only", role: .destructive) {
                    performDelete(span: .thisEvent)
                }
                Button("All Future Events", role: .destructive) {
                    performDelete(span: .futureEvents)
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This is a repeating event. Choose which occurrences to delete.")
            }
            .alert("Unable to Delete Event", isPresented: $showingDeleteError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(deleteErrorMessage)
            }
        }
    }

    private func refreshEvent() {
        let stillExists = event.refresh()
        if !stillExists {
            dismiss()
            return
        }
        refreshRevision &+= 1
    }

    private func performDelete(span: EKSpan) {
        do {
            try manager.deleteEvent(event, span: span)
            dismiss()
        } catch {
            deleteErrorMessage = "Failed to delete event: \(error.localizedDescription)"
            showingDeleteError = true
        }
    }
}

// MARK: - Calendar Settings View
struct CalendarSettingsView: View {
    @ObservedObject var manager: CalendarManager
    @Environment(\.dismiss) var dismiss

    private struct CalendarSourceGroup: Identifiable {
        let id: String
        let title: String
        let calendars: [EKCalendar]
    }

    private var groupedCalendars: [CalendarSourceGroup] {
        let grouped = Dictionary(grouping: manager.allCalendars) { calendar in
            calendar.source?.sourceIdentifier ?? "other"
        }
        return grouped.map { key, calendars in
            let sourceTitle = calendars.first?.source?.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (sourceTitle?.isEmpty == false) ? sourceTitle! : "Other"
            let sorted = calendars.sorted {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
            return CalendarSourceGroup(id: key, title: title, calendars: sorted)
        }
        .sorted {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if groupedCalendars.isEmpty {
                    Section("Calendars") {
                        Text("No calendars available")
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                } else {
                    ForEach(groupedCalendars) { group in
                        Section(group.title) {
                            ForEach(group.calendars, id: \.calendarIdentifier) { calendar in
                                CalendarToggleRow(calendar: calendar, manager: manager)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Calendars")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                manager.loadCalendars()
            }
        }
    }
}

struct CalendarToggleRow: View {
    let calendar: EKCalendar
    @ObservedObject var manager: CalendarManager

    private var isSelected: Bool {
        manager.selectedCalendars.contains(calendar.calendarIdentifier)
    }

    var body: some View {
        Toggle(isOn: Binding(
            get: { isSelected },
            set: { _ in manager.toggleCalendar(calendar) }
        )) {
            HStack(spacing: DesignSystem.Spacing.sm) {
                Circle()
                    .fill(inkCalendarColor(for: calendar))
                    .frame(width: 10, height: 10)

                Text(calendar.title)
                    .foregroundColor(DesignSystem.Colors.textPrimary)

                if !calendar.allowsContentModifications {
                    Text("Read-only")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(DesignSystem.Colors.backgroundSecondary)
                        )
                }
            }
        }
        .tint(inkCalendarColor(for: calendar))
    }
}

// MARK: - Upcoming Events List View
struct UpcomingEventsListView: View {
    @ObservedObject var manager: CalendarManager
    @Environment(\.dismiss) var dismiss
    @State private var selectedEvent: IdentifiedCalendarEvent?
    @State private var showingEventEditor = false
    @State private var filterOption: EventFilterOption = .week
    @State private var searchText = ""
    @State private var debouncedSearchText = ""

    enum EventFilterOption: String, CaseIterable {
        case today = "Today"
        case week = "This Week"
        case month = "This Month"
        case all = "Next 2 years"

        var dateRange: (start: Date, end: Date) {
            let cal = Calendar.autoupdatingCurrent
            let now = Date()
            let startOfToday = cal.startOfDay(for: now)

            switch self {
            case .today:
                let endOfToday = cal.date(byAdding: .day, value: 1, to: startOfToday) ?? startOfToday
                return (startOfToday, endOfToday)
            case .week:
                let endOfWeek = cal.date(byAdding: .day, value: 7, to: startOfToday) ?? startOfToday
                return (startOfToday, endOfWeek)
            case .month:
                let comps = cal.dateComponents([.year, .month], from: now)
                let startOfThisMonth = cal.date(from: comps) ?? startOfToday
                let startOfNextMonth = cal.date(byAdding: .month, value: 1, to: startOfThisMonth) ?? startOfThisMonth
                return (startOfToday, startOfNextMonth)
            case .all:
                let endHorizon = cal.date(byAdding: .year, value: 2, to: startOfToday) ?? startOfToday
                return (startOfToday, endHorizon)
            }
        }

        var requiredMonthsAfter: Int {
            switch self {
            case .all: return 25
            default: return 12
            }
        }
    }

    private func eventIntersectsWindow(_ event: EKEvent, windowStart: Date, windowEnd: Date) -> Bool {
        guard let s = event.startDate, let e = event.endDate else { return false }
        if e <= s {
            return s >= windowStart && s < windowEnd
        }
        return s < windowEnd && e > windowStart
    }

    private func matchesSearch(_ event: EKEvent, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return (event.title ?? "").localizedCaseInsensitiveContains(query)
            || (event.location ?? "").localizedCaseInsensitiveContains(query)
            || (event.notes ?? "").localizedCaseInsensitiveContains(query)
            || (event.calendar?.title ?? "").localizedCaseInsensitiveContains(query)
    }

    /// Evaluates filtering, search, multi-day expansion across every day in the window,
    /// and per-day deduplication in a single pass per render.
    private func buildGroupedEvents() -> [(date: Date, events: [EKEvent])] {
        let cal = Calendar.autoupdatingCurrent
        let range = filterOption.dateRange
        let windowStartDay = cal.startOfDay(for: range.start)
        let windowLastDay: Date
        if let prevDay = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: range.end)),
           prevDay >= windowStartDay {
            windowLastDay = prevDay
        } else {
            windowLastDay = windowStartDay
        }

        let query = debouncedSearchText
        var buckets: [Date: [EKEvent]] = [:]
        var seenPerDay: [Date: Set<String>] = [:]

        for event in manager.events {
            guard eventIntersectsWindow(event, windowStart: range.start, windowEnd: range.end),
                  matchesSearch(event, query: query),
                  let start = event.startDate,
                  let end = event.endDate else {
                continue
            }

            let key = CalendarManager.eventDedupeKey(for: event)

            if event.isAllDay {
                guard let bounds = CalendarManager.allDayCivilBounds(for: event, displayCalendar: cal) else { continue }
                var d = max(bounds.startDay, windowStartDay)
                let clampedEnd = min(bounds.endDay, windowLastDay)
                while d <= clampedEnd {
                    if seenPerDay[d, default: []].insert(key).inserted {
                        buckets[d, default: []].append(event)
                    }
                    guard let next = cal.date(byAdding: .day, value: 1, to: d) else { break }
                    let normalizedNext = cal.startOfDay(for: next)
                    guard normalizedNext > d else { break }
                    d = normalizedNext
                }
            } else {
                var d = max(cal.startOfDay(for: start), windowStartDay)
                while d <= windowLastDay {
                    guard let rawNext = cal.date(byAdding: .day, value: 1, to: d) else { break }
                    let dayEnd = cal.startOfDay(for: rawNext)
                    guard dayEnd > d else { break }
                    if start < dayEnd && (end > d || start >= d) {
                        if seenPerDay[d, default: []].insert(key).inserted {
                            buckets[d, default: []].append(event)
                        }
                    }
                    guard end > dayEnd else { break }
                    d = dayEnd
                }
            }
        }

        return buckets.sorted { $0.key < $1.key }.map { pair in
            let sorted = pair.value.sorted { lhs, rhs in
                if lhs.isAllDay != rhs.isAllDay {
                    return lhs.isAllDay
                }
                let l = lhs.startDate ?? .distantPast
                let r = rhs.startDate ?? .distantPast
                if l != r { return l < r }
                return (lhs.title ?? "").localizedCaseInsensitiveCompare(rhs.title ?? "") == .orderedAscending
            }
            return (date: pair.key, events: sorted)
        }
    }

    private struct UpcomingListRowModel: Identifiable {
        let id: String
        let event: EKEvent

        init(sectionDay: Date, index: Int, event: EKEvent) {
            self.event = event
            let dayKey = String(sectionDay.timeIntervalSince1970)
            let key = CalendarManager.eventDedupeKey(for: event)
            self.id = "\(dayKey)-\(index)-\(key)"
        }
    }

    private func listRowModels(for group: (date: Date, events: [EKEvent])) -> [UpcomingListRowModel] {
        group.events.enumerated().map { UpcomingListRowModel(sectionDay: group.date, index: $0.offset, event: $0.element) }
    }

    var body: some View {
        let groups = buildGroupedEvents()
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()

                VStack(spacing: 0) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(EventFilterOption.allCases, id: \.self) { option in
                                CalendarFilterPill(
                                    title: option.rawValue,
                                    isSelected: filterOption == option
                                ) {
                                    withAnimation(.spring(response: 0.3)) {
                                        filterOption = option
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                    }

                    HStack(spacing: DesignSystem.Spacing.md) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textTertiary)

                        TextField("Search events, notes, or calendars…", text: $searchText)
                            .textFieldStyle(.plain)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        if !searchText.isEmpty {
                            Button(action: {
                                searchText = ""
                                debouncedSearchText = ""
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                    .padding(.vertical, DesignSystem.Spacing.md + 2)
                    .background(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl, style: .continuous)
                            .fill(DesignSystem.Colors.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl, style: .continuous)
                            .stroke(DesignSystem.Colors.border.opacity(0.45), lineWidth: 1)
                    )
                    .shadow(color: DesignSystem.Shadows.small, radius: 6, x: 0, y: 2)
                    .padding(.horizontal, DesignSystem.Spacing.xl)
                    .padding(.bottom, DesignSystem.Spacing.md)

                    if groups.isEmpty {
                        VStack(spacing: 16) {
                            Spacer()

                            Image(systemName: "calendar.badge.clock")
                                .font(.system(size: 64))
                                .foregroundColor(DesignSystem.Colors.textTertiary)

                            Text(debouncedSearchText.isEmpty ? "No Upcoming Events" : "No Matching Events")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            Text(
                                debouncedSearchText.isEmpty
                                    ? "Events for \(filterOption.rawValue.lowercased()) will appear here"
                                    : "Try a different search term or time range"
                            )
                            .font(.system(size: 15))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .multilineTextAlignment(.center)

                            Button(action: { showingEventEditor = true }) {
                                HStack(spacing: 8) {
                                    Image(systemName: "plus.circle.fill")
                                    Text("Create Event")
                                }
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 14)
                                .background(DesignSystem.Colors.accent)
                                .cornerRadius(12)
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 8)

                            Spacer()
                        }
                        .padding(40)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 24) {
                                ForEach(groups, id: \.date) { group in
                                    VStack(alignment: .leading, spacing: 10) {
                                        DateSectionHeader(date: group.date, eventCount: group.events.count)
                                        ForEach(listRowModels(for: group)) { row in
                                            UpcomingEventRow(event: row.event)
                                                .onTapGesture {
                                                    selectedEvent = IdentifiedCalendarEvent(event: row.event)
                                                }
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.bottom, 100)
                        }
                    }
                }
            }
            .navigationTitle("Upcoming Events")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(action: { showingEventEditor = true }) {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .accessibilityLabel("Create event")
                }
            }
            .inkSlateSheet(item: $selectedEvent) { selection in
                EventDetailView(event: selection.event, manager: manager)
            }
            .inkSlateSheet(isPresented: $showingEventEditor) {
                EventEditorView(event: nil, startTime: Date(), manager: manager)
            }
            .task(id: searchText) {
                let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    debouncedSearchText = ""
                    return
                }
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled else { return }
                debouncedSearchText = trimmed
            }
            .onAppear {
                manager.loadEvents(
                    center: Date(),
                    monthsBefore: 1,
                    monthsAfter: filterOption.requiredMonthsAfter
                )
            }
            .onChange(of: filterOption) { _, newOption in
                manager.loadEvents(
                    center: Date(),
                    monthsBefore: 1,
                    monthsAfter: newOption.requiredMonthsAfter
                )
            }
        }
    }
}

// MARK: - Calendar Filter Pill
struct CalendarFilterPill: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(isSelected ? .white : DesignSystem.Colors.textPrimary)
                .padding(.horizontal, DesignSystem.Spacing.lg)
                .padding(.vertical, DesignSystem.Spacing.md)
                .background(
                    Capsule(style: .continuous)
                        .fill(isSelected ? DesignSystem.Colors.accent : DesignSystem.Colors.surface)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(isSelected ? Color.clear : DesignSystem.Colors.border.opacity(0.45), lineWidth: 1)
                )
                .shadow(color: isSelected ? DesignSystem.Colors.accent.opacity(0.28) : DesignSystem.Shadows.small, radius: isSelected ? 8 : 4, x: 0, y: isSelected ? 3 : 2)
                .scaleEffect(isSelected ? 1.02 : 1)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Date Section Header
struct DateSectionHeader: View {
    let date: Date
    let eventCount: Int

    private var formattedDate: String {
        let cal = Calendar.autoupdatingCurrent
        if cal.isDateInToday(date) {
            return "Today"
        } else if cal.isDateInTomorrow(date) {
            return "Tomorrow"
        } else {
            return date.formatted(.dateTime.weekday(.wide).month(.wide).day())
        }
    }

    private var relativeDate: String? {
        let cal = Calendar.autoupdatingCurrent
        if cal.isDateInToday(date) || cal.isDateInTomorrow(date) {
            return date.formatted(.dateTime.month(.wide).day())
        }
        return nil
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: DesignSystem.Spacing.md) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(DesignSystem.Colors.accent)
                .frame(width: 4, height: 36)

            VStack(alignment: .leading, spacing: 2) {
                Text(formattedDate)
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundColor(DesignSystem.Colors.textPrimary)

                if let relative = relativeDate {
                    Text(relative)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }

            Spacer(minLength: 0)

            Text("\(eventCount) event\(eventCount == 1 ? "" : "s")")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(DesignSystem.Colors.textSecondary)
                .padding(.horizontal, DesignSystem.Spacing.md)
                .padding(.vertical, DesignSystem.Spacing.sm + 2)
                .background(
                    Capsule(style: .continuous)
                        .fill(DesignSystem.Colors.surface)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(DesignSystem.Colors.border.opacity(0.4), lineWidth: 1)
                )
        }
        .padding(.vertical, DesignSystem.Spacing.md)
        .padding(.horizontal, DesignSystem.Spacing.sm)
    }
}

// MARK: - Upcoming Event Row
struct UpcomingEventRow: View {
    let event: EKEvent

    private var eventColor: Color {
        inkEventCalendarColor(for: event)
    }

    private var timeText: String {
        if event.isAllDay {
            return "All Day"
        }
        guard let start = event.startDate else { return "—" }
        return start.formatted(date: .omitted, time: .shortened)
    }

    private var durationText: String? {
        guard !event.isAllDay else { return nil }
        guard let s = event.startDate, let e = event.endDate else { return nil }
        let duration = e.timeIntervalSince(s)
        guard duration > 0 else { return nil }
        let hours = Int(duration) / 3600
        let minutes = (Int(duration) % 3600) / 60

        if hours > 0 && minutes > 0 {
            return "\(hours)h \(minutes)m"
        } else if hours > 0 {
            return "\(hours)h"
        } else {
            return "\(minutes)m"
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 3)
                .fill(eventColor)
                .frame(width: 4)

            VStack(alignment: .leading, spacing: 6) {
                Text(event.title ?? "Untitled Event")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .lineLimit(2)

                HStack(spacing: 12) {
                    HStack(spacing: 4) {
                        Image(systemName: event.isAllDay ? "sun.max.fill" : "clock.fill")
                            .font(.system(size: 11))
                        Text(timeText)
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundColor(eventColor)

                    if let duration = durationText {
                        Text("•")
                            .foregroundColor(DesignSystem.Colors.textTertiary)
                        Text(duration)
                            .font(.system(size: 13))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }

                    if let location = event.location, !location.isEmpty {
                        Text("•")
                            .foregroundColor(DesignSystem.Colors.textTertiary)
                        HStack(spacing: 3) {
                            Image(systemName: "mappin")
                                .font(.system(size: 10))
                            Text(location)
                                .font(.system(size: 13))
                                .lineLimit(1)
                        }
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                }
            }

            Spacer()

            Circle()
                .fill(eventColor.opacity(0.2))
                .frame(width: 32, height: 32)
                .overlay(
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(eventColor)
                )
        }
        .padding(DesignSystem.Spacing.lg)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl + 2, style: .continuous)
                .fill(DesignSystem.Colors.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xl + 2, style: .continuous)
                .stroke(DesignSystem.Colors.border.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: DesignSystem.Shadows.small, radius: 8, x: 0, y: 3)
    }
}

// MARK: - Permission View
struct PermissionView: View {
    let status: EKAuthorizationStatus
    let onRequest: () async -> Void
    var onRecheck: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.xl) {
            Image(systemName: "calendar.badge.exclamationmark")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(DesignSystem.Colors.accent)
                .symbolRenderingMode(.hierarchical)

            Text("Calendar Access Required")
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .multilineTextAlignment(.center)

            Text(message)
                .font(.system(size: 16, weight: .regular))
                .foregroundColor(DesignSystem.Colors.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, DesignSystem.Spacing.xl)

            if status == .notDetermined {
                Button(action: { Task { await onRequest() } }) {
                    Text("Allow Calendar Access")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, DesignSystem.Spacing.lg)
                        .background(
                            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                                .fill(DesignSystem.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .padding(.horizontal, DesignSystem.Spacing.xxl)
            } else {
                VStack(spacing: DesignSystem.Spacing.md) {
                    Button(action: openAppSettings) {
                        Text("Open Settings")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, DesignSystem.Spacing.lg)
                            .background(
                                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                                    .fill(DesignSystem.Colors.accent)
                            )
                    }
                    .buttonStyle(.plain)

                    Button(action: { onRecheck?() }) {
                        Text("Check Again")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.accent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, DesignSystem.Spacing.lg)
                            .background(
                                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                                    .stroke(DesignSystem.Colors.accent, lineWidth: 1.5)
                            )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, DesignSystem.Spacing.xxl)
            }
        }
        .padding(DesignSystem.Spacing.xxl + 8)
        .frame(maxWidth: 420)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xxl + 8, style: .continuous)
                .fill(DesignSystem.Colors.surface)
                .shadow(color: DesignSystem.Shadows.small, radius: 20, x: 0, y: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xxl + 8, style: .continuous)
                .stroke(DesignSystem.Colors.border.opacity(0.4), lineWidth: 1)
        )
        .padding(DesignSystem.Spacing.xl)
    }

    private var message: String {
        if #available(iOS 17, macOS 14, *) {
            if status == .writeOnly {
                return "InkSlate needs Full Access to show your existing events. Write Only can’t display them. Open Settings → InkSlate → Calendars and choose Full Access."
            }
        }

        if status == .denied || status == .restricted {
            #if os(macOS)
            return "Calendar access is turned off. Open System Settings → Privacy & Security → Calendars and enable InkSlate with Full Access."
            #else
            return "Calendar access is turned off. Open Settings → InkSlate → Calendars and enable Full Access to view and manage your events."
            #endif
        }

        return "Please grant full calendar access to view and manage your events."
    }

    private func openAppSettings() {
        #if canImport(UIKit)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        #elseif os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }
}

// MARK: - Event Editor View
struct EventEditorView: View {
    let event: EKEvent?
    let startTime: Date?
    @ObservedObject var manager: CalendarManager
    @Environment(\.dismiss) var dismiss

    @State private var title: String = ""
    @State private var startDate: Date = Date()
    @State private var endDate: Date = Date().addingTimeInterval(3600)
    @State private var isAllDay: Bool = false
    @State private var location: String = ""
    @State private var notes: String = ""
    @State private var selectedCalendar: EKCalendar?
    @State private var showingError = false
    @State private var errorMessage = ""
    @State private var isSaving = false
    @State private var hasInitialized = false
    @State private var showingRecurringSaveDialog = false

    private var dayCalendar: Calendar {
        Calendar.autoupdatingCurrent
    }

    private var writableCalendars: [EKCalendar] {
        manager.allCalendars.filter(\.allowsContentModifications)
    }

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        selectedCalendar?.allowsContentModifications == true &&
        hasValidDateRange &&
        !isSaving
    }

    private var hasValidDateRange: Bool {
        if isAllDay {
            return dayCalendar.startOfDay(for: endDate) >= dayCalendar.startOfDay(for: startDate)
        }
        return endDate > startDate
    }

    private var validationMessage: String? {
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Please enter a title"
        }
        if writableCalendars.isEmpty {
            return "No writable calendars are available on this device"
        }
        if selectedCalendar == nil {
            return "Please select a calendar"
        }
        if isAllDay {
            if dayCalendar.startOfDay(for: endDate) < dayCalendar.startOfDay(for: startDate) {
                return "End date must be on or after the start date"
            }
        } else if endDate <= startDate {
            return "End time must be after start time"
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Event Title", text: $title)
                        #if os(iOS)
                        .textInputAutocapitalization(.words)
                        #endif
                    Toggle("All Day", isOn: $isAllDay)
                } header: {
                    Text("Event Details")
                } footer: {
                    if let message = validationMessage {
                        Text(message)
                            .foregroundColor(DesignSystem.Colors.error)
                            .font(.caption)
                    }
                }

                Section("Time") {
                    if isAllDay {
                        DatePicker("Starts", selection: $startDate, displayedComponents: .date)
                            .environment(\.calendar, .autoupdatingCurrent)
                            .environment(\.timeZone, .autoupdatingCurrent)
                        DatePicker("Ends", selection: $endDate, in: dayCalendar.startOfDay(for: startDate)..., displayedComponents: .date)
                            .environment(\.calendar, .autoupdatingCurrent)
                            .environment(\.timeZone, .autoupdatingCurrent)
                    } else {
                        DatePicker("Starts", selection: $startDate, displayedComponents: [.date, .hourAndMinute])
                            .environment(\.calendar, .autoupdatingCurrent)
                            .environment(\.timeZone, .autoupdatingCurrent)
                        DatePicker("Ends", selection: $endDate, in: startDate..., displayedComponents: [.date, .hourAndMinute])
                            .environment(\.calendar, .autoupdatingCurrent)
                            .environment(\.timeZone, .autoupdatingCurrent)
                    }
                }

                Section("Additional Info") {
                    TextField("Location (optional)", text: $location)
                    TextField("Notes (optional)", text: $notes, axis: .vertical)
                        .lineLimit(3...6)
                }

                Section("Calendar") {
                    if writableCalendars.isEmpty {
                        HStack(alignment: .top, spacing: DesignSystem.Spacing.sm) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(DesignSystem.Colors.warning)
                            Text("No writable calendars available. Add or enable an editable calendar in the Calendar app to create events.")
                                .font(.caption)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                        }
                    } else {
                        Picker("Select Calendar", selection: $selectedCalendar) {
                            ForEach(writableCalendars, id: \.calendarIdentifier) { calendar in
                                HStack {
                                    Circle()
                                        .fill(inkCalendarColor(for: calendar))
                                        .frame(width: 12, height: 12)
                                    Text(calendar.title)
                                }
                                .tag(calendar as EKCalendar?)
                            }
                        }
                    }
                }
            }
            .navigationTitle(event == nil ? "New Event" : "Edit Event")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(action: handleSaveTapped) {
                        if isSaving {
                            ProgressView()
                                .scaleEffect(0.8)
                        } else {
                            Text(event == nil ? "Create" : "Save")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(!canSave)
                }
            }
            .onAppear {
                if !hasInitialized {
                    setupInitialValues()
                    hasInitialized = true
                }
            }
            .onChange(of: isAllDay) { _, newValue in
                guard hasInitialized else { return }
                let cal = dayCalendar
                let startDay = cal.startOfDay(for: startDate)
                let endDay = max(startDay, cal.startOfDay(for: endDate))

                if newValue {
                    // Preserve any multi-day span when toggling All-Day OFF → ON; pin to noon
                    // so DatePicker/timezone boundaries never slip a day.
                    startDate = Self.noon(on: startDay, calendar: cal)
                    endDate = Self.noon(on: endDay, calendar: cal)
                } else {
                    let hour = max(cal.component(.hour, from: Date()), 9)
                    let newStart = cal.date(bySettingHour: hour, minute: 0, second: 0, of: startDay) ?? startDay
                    startDate = newStart
                    if endDay == startDay {
                        endDate = newStart.addingTimeInterval(3600)
                    } else {
                        endDate = cal.date(bySettingHour: min(hour + 1, 23), minute: 0, second: 0, of: endDay)
                            ?? endDay.addingTimeInterval(3600)
                    }
                }
            }
            .onChange(of: startDate) { _, newValue in
                guard hasInitialized else { return }
                let cal = dayCalendar
                if isAllDay {
                    let startDay = cal.startOfDay(for: newValue)
                    if cal.startOfDay(for: endDate) < startDay {
                        endDate = Self.noon(on: startDay, calendar: cal)
                    }
                } else if endDate <= newValue {
                    endDate = newValue.addingTimeInterval(3600)
                }
            }
            .confirmationDialog(
                "Save Recurring Event",
                isPresented: $showingRecurringSaveDialog,
                titleVisibility: .visible
            ) {
                Button("This Event Only") {
                    commitSave(span: .thisEvent)
                }
                Button("All Future Events") {
                    commitSave(span: .futureEvents)
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This is a repeating event. Choose which occurrences to update.")
            }
            .alert("Unable to Save Event", isPresented: $showingError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(errorMessage)
            }
        }
    }

    private func setupInitialValues() {
        if manager.allCalendars.isEmpty {
            manager.loadCalendars()
        }

        if let event = event {
            title = event.title ?? ""
            isAllDay = event.isAllDay
            location = event.location ?? ""
            notes = event.notes ?? ""
            if let eventCal = event.calendar,
               let match = writableCalendars.first(where: { $0.calendarIdentifier == eventCal.calendarIdentifier }) {
                selectedCalendar = match
            } else {
                selectedCalendar = writableCalendars.first
            }

            if event.isAllDay, let bounds = CalendarManager.allDayCivilBounds(for: event, displayCalendar: dayCalendar) {
                startDate = Self.noon(on: bounds.startDay, calendar: dayCalendar)
                endDate = Self.noon(on: bounds.endDay, calendar: dayCalendar)
            } else {
                startDate = event.startDate ?? Date()
                endDate = event.endDate ?? startDate.addingTimeInterval(3600)
            }
        } else {
            let base = startTime ?? Date()
            startDate = base
            endDate = base.addingTimeInterval(3600)
            if let defaultCal = manager.store.defaultCalendarForNewEvents,
               let match = writableCalendars.first(where: { $0.calendarIdentifier == defaultCal.calendarIdentifier }) {
                selectedCalendar = match
            } else {
                selectedCalendar = writableCalendars.first
            }
        }
    }

    /// Noon avoids DatePicker / timezone edge cases around local midnight.
    private static func noon(on date: Date, calendar cal: Calendar) -> Date {
        cal.date(bySettingHour: 12, minute: 0, second: 0, of: date) ?? date
    }

    private func handleSaveTapped() {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = "Please enter a title for the event."
            showingError = true
            return
        }

        guard let calendar = selectedCalendar else {
            errorMessage = "Please select a calendar to save the event to."
            showingError = true
            return
        }

        guard calendar.allowsContentModifications else {
            errorMessage = "The selected calendar does not allow modifications. Please choose a different calendar."
            showingError = true
            return
        }

        guard hasValidDateRange else {
            errorMessage = validationMessage ?? "Invalid date range."
            showingError = true
            return
        }

        if let existing = event, existing.hasRecurrenceRules {
            showingRecurringSaveDialog = true
        } else {
            commitSave(span: .thisEvent)
        }
    }

    private func commitSave(span: EKSpan) {
        guard let calendar = selectedCalendar, calendar.allowsContentModifications else {
            errorMessage = "Please select a writable calendar."
            showingError = true
            return
        }

        isSaving = true

        let eventToSave = event ?? EKEvent(eventStore: manager.store)
        eventToSave.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        eventToSave.location = location.isEmpty ? nil : location
        eventToSave.notes = notes.isEmpty ? nil : notes
        eventToSave.calendar = calendar

        if isAllDay {
            // Per Apple's EKEvent.h: set isAllDay before dates, use local startOfDay,
            // and pass inclusive endDate (EventKit normalizes it to 23:59:59 of that day).
            let startDay = dayCalendar.startOfDay(for: startDate)
            let endInclusive = dayCalendar.startOfDay(for: endDate)
            eventToSave.isAllDay = true
            eventToSave.startDate = startDay
            eventToSave.endDate = max(startDay, endInclusive)
        } else {
            eventToSave.isAllDay = false
            eventToSave.startDate = startDate
            eventToSave.endDate = endDate
        }

        do {
            try manager.saveEvent(eventToSave, span: span)
            manager.selectedDate = isAllDay ? dayCalendar.startOfDay(for: startDate) : startDate
            dismiss()
        } catch let error {
            if event != nil {
                eventToSave.reset()
            }
            isSaving = false
            errorMessage = "Failed to save event: \(error.localizedDescription)"
            showingError = true
        }
    }
}

// MARK: - Extensions
extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
