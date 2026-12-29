import Foundation

enum JournalDailyDefaults {
    static let bookIDUserDefaultsKey = "dailyJournalBookID"
    static let reservedDailyJournalTitle = "Daily Journal"

    static func isReservedDailyTitle(_ title: String) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
            .localizedCaseInsensitiveCompare(reservedDailyJournalTitle) == .orderedSame
    }

    /// Returns a locale-independent local calendar day key (`YYYY-MM-DD`) in the user's current timezone.
    static func localDayKey(for date: Date = Date()) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        let monthString = month < 10 ? "0\(month)" : "\(month)"
        let dayString = day < 10 ? "0\(day)" : "\(day)"
        return "\(year)-\(monthString)-\(dayString)"
    }
}

// MARK: - Lightweight Local Draft Buffer

struct JournalEntryDraft: Codable, Equatable {
    var title: String
    var content: String
    var date: Date?
    var updatedAt: Date
}

enum JournalDraftStore {
    private static let keyPrefix = "inkslate.journal.draft.v1."

    enum Scope {
        case quickEntry(bookKey: String)
        case newEntry(bookKey: String)
        case editEntry(entryKey: String)

        var storageKey: String {
            switch self {
            case .quickEntry(let bookKey):
                return "\(JournalDraftStore.keyPrefix)quick.\(bookKey)"
            case .newEntry(let bookKey):
                return "\(JournalDraftStore.keyPrefix)new.\(bookKey)"
            case .editEntry(let entryKey):
                return "\(JournalDraftStore.keyPrefix)edit.\(entryKey)"
            }
        }
    }

    static func load(for scope: Scope, defaults: UserDefaults = .standard) -> JournalEntryDraft? {
        guard let data = defaults.data(forKey: scope.storageKey) else { return nil }
        return try? JSONDecoder().decode(JournalEntryDraft.self, from: data)
    }

    static func save(_ draft: JournalEntryDraft, for scope: Scope, defaults: UserDefaults = .standard) {
        if case .editEntry = scope {
            // Preserve edits even if content was cleared temporarily while typing.
        } else {
            let trimmedTitle = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedContent = draft.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedTitle.isEmpty && trimmedContent.isEmpty {
                defaults.removeObject(forKey: scope.storageKey)
                return
            }
        }
        guard let data = try? JSONEncoder().encode(draft) else { return }
        defaults.set(data, forKey: scope.storageKey)
    }

    static func clear(for scope: Scope, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: scope.storageKey)
    }
}

// MARK: - Fast Single-Pass Text Metrics

enum JournalTextMetrics {
    /// Counts words in a single pass over Unicode scalars without allocating a `[Substring]` array.
    static func wordCount(in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var count = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                inWord = false
            } else if !inWord {
                inWord = true
                count += 1
            }
        }
        return count
    }

    /// Extracts the first non-empty line and the remaining content after it without calling
    /// `components(separatedBy: .newlines)` (avoids full-string array allocation in list rows).
    static func firstLineAndRemainder(in text: String) -> (firstLine: String, remainder: String) {
        var index = text.startIndex
        while index < text.endIndex {
            let lineEnd = text[index...].firstIndex(of: "\n") ?? text.endIndex
            let candidate = text[index..<lineEnd].trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty {
                let remainder: String
                if lineEnd < text.endIndex {
                    let afterNewline = text.index(after: lineEnd)
                    remainder = text[afterNewline...].trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    remainder = ""
                }
                return (candidate, remainder)
            }
            if lineEnd == text.endIndex { break }
            index = text.index(after: lineEnd)
        }
        return ("", "")
    }
}

// MARK: - Timezone-Safe Streak Calculation

enum JournalStreakCalculator {
    struct Result: Equatable {
        let current: Int32
        let longest: Int32
    }

    /// Computes active and longest daily streaks directly from unique local calendar days.
    /// Entries dated ahead of local `today` (e.g., westbound timezone travel or an eastern synced device)
    /// are treated as active rather than resetting the streak to zero.
    static func compute(
        from entryDates: [Date],
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> Result {
        guard !entryDates.isEmpty else {
            return Result(current: 0, longest: 0)
        }

        let uniqueDays = Array(Set(entryDates.map { calendar.startOfDay(for: $0) })).sorted()
        guard !uniqueDays.isEmpty else {
            return Result(current: 0, longest: 0)
        }

        var longest = 1
        var running = 1
        for i in 1..<uniqueDays.count {
            let prev = uniqueDays[i - 1]
            let cur = uniqueDays[i]
            if let expected = calendar.date(byAdding: .day, value: 1, to: prev),
               calendar.isDate(cur, inSameDayAs: expected) {
                running += 1
                if running > longest {
                    longest = running
                }
            } else {
                running = 1
            }
        }

        let today = calendar.startOfDay(for: referenceDate)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)
            .map { calendar.startOfDay(for: $0) }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)
            .map { calendar.startOfDay(for: $0) }
        let daySet = Set(uniqueDays)

        // Pick the active streak anchor:
        // 1. If the user has written today, include any consecutive future-timezone days (e.g. tomorrow).
        // 2. If the user wrote tomorrow (westbound travel / eastern device sync), treat that run as active.
        // 3. Otherwise, if they wrote yesterday, the streak is still alive today.
        // 4. Finally, if their latest entry is ahead of local today, treat that run as active.
        var anchor: Date?
        if daySet.contains(today) {
            var forward = today
            while let next = calendar.date(byAdding: .day, value: 1, to: forward)
                .map({ calendar.startOfDay(for: $0) }),
                  next > forward,
                  daySet.contains(next) {
                forward = next
            }
            anchor = forward
        } else if let tomorrow, daySet.contains(tomorrow) {
            var forward = tomorrow
            while let next = calendar.date(byAdding: .day, value: 1, to: forward)
                .map({ calendar.startOfDay(for: $0) }),
                  next > forward,
                  daySet.contains(next) {
                forward = next
            }
            anchor = forward
        } else if let yesterday, daySet.contains(yesterday) {
            anchor = yesterday
        } else if let latest = uniqueDays.last, latest > today {
            anchor = latest
        }

        var current = 0
        if var cursor = anchor {
            while daySet.contains(cursor) {
                current += 1
                guard let prev = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
                let normalizedPrev = calendar.startOfDay(for: prev)
                guard normalizedPrev < cursor else { break }
                cursor = normalizedPrev
            }
        }

        return Result(current: Int32(current), longest: Int32(longest))
    }

    /// Evaluates whether a stored streak is still active given the latest entry date,
    /// treating `lastDay >= today` (including westbound timezone travel) as active.
    static func effectiveStreak(
        storedCurrentStreak: Int32,
        lastWrittenDate: Date?,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> Int32 {
        guard storedCurrentStreak > 0, let last = lastWrittenDate else { return 0 }
        let today = calendar.startOfDay(for: referenceDate)
        let lastDay = calendar.startOfDay(for: last)
        if lastDay >= today {
            return storedCurrentStreak
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
           calendar.isDate(lastDay, inSameDayAs: yesterday) {
            return storedCurrentStreak
        }
        return 0
    }
}
