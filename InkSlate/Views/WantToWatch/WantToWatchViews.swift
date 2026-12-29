import SwiftUI
import CoreData
import os

fileprivate let wantToWatchLog = Logger(subsystem: "com.lucas.InkSlateNew", category: "WantToWatch")

// MARK: - Layout & Formatting Helpers

private enum WatchShelfLayout {
    /// Target ~4–5 posters visible per shelf / grid row.
    static let posterMinWidth: CGFloat = 96
    static let posterMaxWidth: CGFloat = 128
    static let posterAspect: CGFloat = 1.5
    static let shelfSpacing: CGFloat = 10
    static let gridSpacing: CGFloat = 12

    static var gridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: posterMinWidth, maximum: posterMaxWidth), spacing: gridSpacing)]
    }

    static func shelfPosterWidth(containerWidth: CGFloat, visibleCount: CGFloat = 4.4) -> CGFloat {
        let available = max(containerWidth - DesignSystem.Spacing.lg * 2, posterMinWidth * 2)
        let width = (available - shelfSpacing * (visibleCount - 1)) / visibleCount
        return min(max(width, posterMinWidth), posterMaxWidth)
    }
}

private func formatWatchRuntime(_ minutes: Int, isMovie: Bool) -> String {
    let hours = minutes / 60
    let mins = minutes % 60
    let formatted: String
    if hours > 0 {
        formatted = mins > 0 ? "\(hours)h \(mins)m" : "\(hours)h"
    } else {
        formatted = "\(mins)m"
    }
    return isMovie ? formatted : "\(formatted) / ep"
}

private func makeLibraryTmdbKey(tmdbId: Int, isMovie: Bool) -> Int64 {
    (Int64(tmdbId) << 1) | (isMovie ? 1 : 0)
}

// MARK: - TMDB Attribution Footer

private struct TMDBAttributionView: View {
    var body: some View {
        VStack(spacing: 4) {
            Text("Movie & TV data provided by TMDB.")
                .font(.caption2)
                .fontWeight(.medium)
                .foregroundColor(DesignSystem.Colors.textTertiary)
            Text("This product uses the TMDB API but is not endorsed or certified by TMDB.")
                .font(.caption2)
                .foregroundColor(DesignSystem.Colors.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.top, DesignSystem.Spacing.md)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Single-Pass Library Snapshot

private struct WatchLibrarySnapshot {
    let totalCount: Int
    let upNextCount: Int
    let watchedCount: Int
    let categoryCounts: [String: Int]
    let filterUpNextCount: Int
    let filterWatchedCount: Int
    let filteredItems: [WantToWatchItem]
    let groupedItems: [String: [WantToWatchItem]]
    let orderedCategories: [String]
    let libraryTmdbIDs: Set<Int64>

    init(
        allItems: FetchedResults<WantToWatchItem>,
        selectedFilter: WantToWatchMainView.WatchFilter?,
        selectedCategory: String?
    ) {
        var total = 0
        var upNext = 0
        var watched = 0
        var catCounts: [String: Int] = [:]
        var fUpNext = 0
        var fWatched = 0
        var filtered: [WantToWatchItem] = []
        var grouped: [String: [WantToWatchItem]] = [:]
        var tmdbIDs = Set<Int64>()
        tmdbIDs.reserveCapacity(allItems.count)

        for item in allItems {
            guard !item.isDeleted, item.managedObjectContext != nil else { continue }
            total += 1
            let isWatched = item.isWatched
            if isWatched {
                watched += 1
            } else {
                upNext += 1
            }

            if item.tmdbId > 0 {
                tmdbIDs.insert(makeLibraryTmdbKey(tmdbId: Int(item.tmdbId), isMovie: item.isMovie))
            }

            let shelfCategory = item.watchShelfCategory

            let matchesFilter: Bool
            switch selectedFilter {
            case .upNext: matchesFilter = !isWatched
            case .watched: matchesFilter = isWatched
            case .all, .none: matchesFilter = true
            }
            if matchesFilter {
                catCounts[shelfCategory, default: 0] += 1
            }

            let matchesCategory = (selectedCategory == nil) || (shelfCategory == selectedCategory)
            if matchesCategory {
                if isWatched {
                    fWatched += 1
                } else {
                    fUpNext += 1
                }
            }

            if matchesFilter && matchesCategory {
                filtered.append(item)
                grouped[shelfCategory, default: []].append(item)
            }
        }

        let standardCategories = ["anime", "tv", "movie"]
        let additionalCategories = Set(grouped.keys)
            .subtracting(standardCategories)
            .filter { $0 != "cartoon" }
            .sorted()

        self.totalCount = total
        self.upNextCount = upNext
        self.watchedCount = watched
        self.categoryCounts = catCounts
        self.filterUpNextCount = fUpNext
        self.filterWatchedCount = fWatched
        self.filteredItems = filtered
        self.groupedItems = grouped
        self.orderedCategories = standardCategories + additionalCategories
        self.libraryTmdbIDs = tmdbIDs
    }
}

// MARK: - Want to Watch Main View

struct WantToWatchMainView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @FetchRequest private var allItems: FetchedResults<WantToWatchItem>

    init() {
        let request = NSFetchRequest<WantToWatchItem>(entityName: "WantToWatchItem")
        request.sortDescriptors = [NSSortDescriptor(keyPath: \WantToWatchItem.createdDate, ascending: false)]
        request.fetchBatchSize = 50
        _allItems = FetchRequest(fetchRequest: request, animation: .default)
    }

    @State private var searchText = ""
    @State private var searchResults: [TMDBItem] = []
    @State private var searchPage = 1
    @State private var searchTotalPages = 1
    @State private var isSearching = false
    @State private var isLoadingMore = false
    @State private var searchTask: Task<Void, Never>?
    @State private var loadMoreTask: Task<Void, Never>?
    @State private var searchErrorMessage: String?
    @State private var selectedFilter: WatchFilter? = nil
    @State private var selectedCategory: String? = nil
    @State private var showingStats = false
    @State private var selectedSearchItem: TMDBItem?
    @State private var selectedLibraryItem: WantToWatchItem?

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum WatchFilter: String, CaseIterable {
        case upNext = "Up Next"
        case watched = "Watched"
        case all = "All"

        var icon: String {
            switch self {
            case .upNext: return "play.circle.fill"
            case .watched: return "checkmark.circle.fill"
            case .all: return "square.grid.2x2"
            }
        }

        var color: Color {
            switch self {
            case .upNext: return DesignSystem.Colors.info
            case .watched: return DesignSystem.Colors.success
            case .all: return DesignSystem.Colors.accent
            }
        }
    }

    private func localSearchMatches(for query: String) -> [WantToWatchItem] {
        guard !query.isEmpty else { return [] }
        return allItems.filter { item in
            guard !item.isDeleted, item.managedObjectContext != nil else { return false }
            return (item.title ?? "").localizedCaseInsensitiveContains(query)
                || (item.overview ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let snapshot = WatchLibrarySnapshot(
            allItems: allItems,
            selectedFilter: selectedFilter,
            selectedCategory: selectedCategory
        )
        let query = trimmedSearchText
        let localMatches = query.isEmpty ? [] : localSearchMatches(for: query)

        ZStack {
            DesignSystem.Colors.background
                .ignoresSafeArea()

            NavigationStack {
                ScrollView {
                    VStack(spacing: DesignSystem.Spacing.lg) {
                        headerSection(snapshot: snapshot)
                        filterSection(snapshot: snapshot)

                        if !query.isEmpty {
                            searchContentSection(
                                query: query,
                                localMatches: localMatches,
                                libraryTmdbIDs: snapshot.libraryTmdbIDs
                            )
                        } else if snapshot.totalCount == 0 {
                            statusBlock(
                                icon: "popcorn",
                                title: "Your shelves are empty",
                                message: "Search above to add movies and shows",
                                showProgress: false
                            )
                        } else if snapshot.filteredItems.isEmpty {
                            statusBlock(
                                icon: "line.3.horizontal.decrease.circle",
                                title: "No matching items",
                                message: "Try changing your category or watch filter",
                                showProgress: false
                            )
                        } else {
                            librarySection(snapshot: snapshot)
                        }

                        TMDBAttributionView()
                    }
                    .padding(.bottom, DesignSystem.Spacing.xxl)
                }
                .navigationBarHiddenIfPossible(true)
                .onChange(of: searchText) { _, newValue in
                    performSearch(newValue)
                }
                .onAppear {
                    if selectedCategory == "cartoon" {
                        selectedCategory = "tv"
                    }
                    deduplicateItems()
                }
                .onDisappear {
                    searchTask?.cancel()
                    searchTask = nil
                    loadMoreTask?.cancel()
                    loadMoreTask = nil
                }
                .onChange(of: allItems.count) { oldCount, newCount in
                    if newCount > oldCount {
                        deduplicateItems()
                    }
                }
                .inkSlateSheet(isPresented: $showingStats) {
                    WatchStatsView(items: allItems)
                }
                .inkSlateSheet(item: $selectedSearchItem) { item in
                    TMDBItemDetailView(
                        item: item,
                        isInLibrary: snapshot.libraryTmdbIDs.contains(
                            makeLibraryTmdbKey(tmdbId: item.id, isMovie: item.isMovie)
                        ),
                        onAdd: {
                            addToWantToWatch(item)
                        }
                    )
                }
                .inkSlateSheet(item: $selectedLibraryItem) { item in
                    ItemDetailView(item: item)
                }
                .keyboardDismissToolbar()
            }
        }
    }

    // MARK: Header

    private func headerSection(snapshot: WatchLibrarySnapshot) -> some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Want to Watch")
                        .font(DesignSystem.Typography.largeTitle)
                        .fontWeight(.bold)
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    Text(subtitleText(snapshot: snapshot))
                        .font(DesignSystem.Typography.callout)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }

                Spacer()

                Button {
                    showingStats = true
                } label: {
                    Image(systemName: "chart.bar.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(DesignSystem.Colors.info)
                        .frame(width: 36, height: 36)
                        .background(DesignSystem.Colors.info.opacity(0.12))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Watch statistics")
            }

            SearchBarEnhanced(text: $searchText, isSearching: isSearching)
        }
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.top, DesignSystem.Spacing.sm)
    }

    private func subtitleText(snapshot: WatchLibrarySnapshot) -> String {
        if snapshot.totalCount == 0 {
            return "Build your watchlist"
        }
        return "\(snapshot.upNextCount) up next · \(snapshot.watchedCount) watched"
    }

    // MARK: Filters

    private func filterSection(snapshot: WatchLibrarySnapshot) -> some View {
        Group {
            if trimmedSearchText.isEmpty {
                VStack(spacing: DesignSystem.Spacing.sm) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DesignSystem.Spacing.sm) {
                            CompactCategoryTab(
                                title: "All",
                                icon: "square.grid.2x2",
                                isSelected: selectedCategory == nil,
                                count: nil,
                                color: DesignSystem.Colors.accent
                            ) {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    selectedCategory = nil
                                }
                            }

                            CompactCategoryTab(
                                title: "TV",
                                icon: "tv.fill",
                                isSelected: selectedCategory == "tv",
                                count: snapshot.categoryCounts["tv"] ?? 0,
                                color: DesignSystem.Colors.success
                            ) {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    selectedCategory = "tv"
                                }
                            }

                            CompactCategoryTab(
                                title: "Movies",
                                icon: "film.fill",
                                isSelected: selectedCategory == "movie",
                                count: snapshot.categoryCounts["movie"] ?? 0,
                                color: DesignSystem.Colors.info
                            ) {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    selectedCategory = "movie"
                                }
                            }

                            CompactCategoryTab(
                                title: "Anime",
                                icon: "sparkles",
                                isSelected: selectedCategory == "anime",
                                count: snapshot.categoryCounts["anime"] ?? 0,
                                color: .purple
                            ) {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    selectedCategory = "anime"
                                }
                            }
                        }
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: DesignSystem.Spacing.sm) {
                            ForEach(WatchFilter.allCases.filter { $0 != .all }, id: \.self) { filter in
                                let count = filter == .upNext ? snapshot.filterUpNextCount : snapshot.filterWatchedCount
                                CompactFilterPill(
                                    filter: filter,
                                    isSelected: selectedFilter == filter,
                                    count: count
                                ) {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        selectedFilter = selectedFilter == filter ? nil : filter
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                    }
                }
            }
        }
    }

    // MARK: Library

    @ViewBuilder
    private func librarySection(snapshot: WatchLibrarySnapshot) -> some View {
        if selectedCategory != nil {
            LazyVGrid(columns: WatchShelfLayout.gridColumns, spacing: WatchShelfLayout.gridSpacing) {
                ForEach(snapshot.filteredItems, id: \.objectID) { item in
                    WatchPosterCard(item: item) { selected in
                        selectedLibraryItem = selected
                    }
                }
            }
            .padding(.horizontal, DesignSystem.Spacing.lg)
        } else {
            LazyVStack(spacing: DesignSystem.Spacing.xl) {
                ForEach(snapshot.orderedCategories, id: \.self) { category in
                    if let items = snapshot.groupedItems[category], !items.isEmpty {
                        WatchShelfSection(category: category, items: items) { selected in
                            selectedLibraryItem = selected
                        }
                    }
                }
            }
        }
    }

    // MARK: Combined Local + Online Search Results

    @ViewBuilder
    private func searchContentSection(
        query: String,
        localMatches: [WantToWatchItem],
        libraryTmdbIDs: Set<Int64>
    ) -> some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.xl) {
            if !localMatches.isEmpty {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                    HStack {
                        Text("In Your Library")
                            .font(DesignSystem.Typography.title2)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                        Spacer()
                        Text("\(localMatches.count)")
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .padding(.horizontal, DesignSystem.Spacing.lg)

                    LazyVGrid(columns: WatchShelfLayout.gridColumns, spacing: WatchShelfLayout.gridSpacing) {
                        ForEach(localMatches, id: \.objectID) { item in
                            WatchPosterCard(item: item) { selected in
                                selectedLibraryItem = selected
                            }
                        }
                    }
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                }
            }

            if !searchResults.isEmpty {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                    HStack {
                        Text("Online Results")
                            .font(DesignSystem.Typography.title2)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                        Spacer()
                        Text("\(searchResults.count)")
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .padding(.horizontal, DesignSystem.Spacing.lg)

                    LazyVGrid(columns: WatchShelfLayout.gridColumns, spacing: WatchShelfLayout.gridSpacing) {
                        ForEach(searchResults, id: \.uniqueKey) { item in
                            SearchPosterCard(
                                item: item,
                                isInLibrary: libraryTmdbIDs.contains(
                                    makeLibraryTmdbKey(tmdbId: item.id, isMovie: item.isMovie)
                                ),
                                onAdd: {
                                    addToWantToWatch(item)
                                },
                                onTitleTap: {
                                    selectedSearchItem = item
                                }
                            )
                        }
                    }
                    .padding(.horizontal, DesignSystem.Spacing.lg)

                    if searchPage < searchTotalPages {
                        HStack {
                            Spacer()
                            Button {
                                loadMoreSearchResults()
                            } label: {
                                HStack(spacing: 8) {
                                    if isLoadingMore {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                    Text(isLoadingMore ? "Loading…" : "Load More")
                                        .font(DesignSystem.Typography.callout)
                                        .fontWeight(.semibold)
                                }
                                .foregroundColor(DesignSystem.Colors.info)
                                .padding(.horizontal, DesignSystem.Spacing.xl)
                                .padding(.vertical, DesignSystem.Spacing.sm)
                                .background(DesignSystem.Colors.info.opacity(0.12))
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isLoadingMore)
                            Spacer()
                        }
                        .padding(.top, DesignSystem.Spacing.sm)
                    }
                }
            } else if isSearching && localMatches.isEmpty {
                statusBlock(icon: nil, title: "Searching…", message: nil, showProgress: true)
            } else if let error = searchErrorMessage {
                VStack(spacing: DesignSystem.Spacing.md) {
                    statusBlock(
                        icon: "wifi.exclamationmark",
                        title: "Online search unavailable",
                        message: error,
                        showProgress: false
                    )
                    Button {
                        performSearch(query, immediate: true)
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.semibold)
                            .foregroundColor(.white)
                            .padding(.horizontal, DesignSystem.Spacing.xl)
                            .padding(.vertical, DesignSystem.Spacing.sm)
                            .background(DesignSystem.Colors.info)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else if !isSearching && localMatches.isEmpty {
                statusBlock(
                    icon: "magnifyingglass",
                    title: "No results",
                    message: "Try a different title or keyword",
                    showProgress: false
                )
            }
        }
    }

    private func statusBlock(icon: String?, title: String, message: String?, showProgress: Bool) -> some View {
        VStack(spacing: DesignSystem.Spacing.md) {
            if showProgress {
                ProgressView()
                    .controlSize(.regular)
            } else if let icon {
                Image(systemName: icon)
                    .font(.system(size: 40, weight: .light))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            }

            Text(title)
                .font(DesignSystem.Typography.title2)
                .fontWeight(.semibold)
                .foregroundColor(DesignSystem.Colors.textPrimary)

            if let message {
                Text(message)
                    .font(DesignSystem.Typography.callout)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, DesignSystem.Spacing.xxl)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    // MARK: Search & Pagination

    private func performSearch(_ query: String, immediate: Bool = false) {
        searchTask?.cancel()
        loadMoreTask?.cancel()
        isLoadingMore = false

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        if TMDBConfig.apiKey == nil {
            searchResults = []
            searchPage = 1
            searchTotalPages = 1
            isSearching = false
            searchErrorMessage = TMDBError.missingAPIKey.localizedDescription
            return
        }

        if trimmed.isEmpty {
            searchResults = []
            searchPage = 1
            searchTotalPages = 1
            isSearching = false
            searchErrorMessage = nil
            return
        }

        isSearching = true
        searchErrorMessage = nil

        searchTask = Task {
            do {
                if !immediate {
                    try await Task.sleep(nanoseconds: 350_000_000)
                }
                try Task.checkCancellation()

                let firstPage = try await TMDBService.shared.searchMulti(query: trimmed, page: 1)
                var combinedItems = firstPage.items
                var currentPage = firstPage.page
                let totalPages = firstPage.totalPages

                // If page 1 filtered out `person` items leaving <6 results while more pages exist, auto-fetch page 2.
                if combinedItems.count < 6 && totalPages > 1 {
                    try Task.checkCancellation()
                    if let secondPage = try? await TMDBService.shared.searchMulti(query: trimmed, page: 2) {
                        var seenKeys = Set(combinedItems.map(\.uniqueKey))
                        for item in secondPage.items where seenKeys.insert(item.uniqueKey).inserted {
                            combinedItems.append(item)
                        }
                        currentPage = secondPage.page
                    }
                }

                try Task.checkCancellation()
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    searchResults = combinedItems
                    searchPage = currentPage
                    searchTotalPages = totalPages
                    isSearching = false
                    searchErrorMessage = nil
                }
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                    return
                }
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    searchResults = []
                    searchPage = 1
                    searchTotalPages = 1
                    isSearching = false
                    searchErrorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    private func loadMoreSearchResults() {
        let trimmed = trimmedSearchText
        guard !trimmed.isEmpty, !isLoadingMore, searchPage < searchTotalPages else { return }
        let nextPage = searchPage + 1
        isLoadingMore = true

        loadMoreTask?.cancel()
        loadMoreTask = Task {
            do {
                let pageResult = try await TMDBService.shared.searchMulti(query: trimmed, page: nextPage)
                try Task.checkCancellation()
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    var seenKeys = Set(searchResults.map(\.uniqueKey))
                    let appended = pageResult.items.filter { seenKeys.insert($0.uniqueKey).inserted }
                    searchResults.append(contentsOf: appended)
                    searchPage = pageResult.page
                    searchTotalPages = pageResult.totalPages
                    isLoadingMore = false
                }
            } catch is CancellationError {
                await MainActor.run { isLoadingMore = false }
            } catch {
                if Task.isCancelled {
                    await MainActor.run { isLoadingMore = false }
                    return
                }
                await MainActor.run {
                    isLoadingMore = false
                }
            }
        }
    }

    // MARK: Core Data Mutations

    @discardableResult
    private func addToWantToWatch(_ item: TMDBItem) -> Bool {
        guard item.id > 0, item.mediaType == "movie" || item.mediaType == "tv" else { return false }

        let isMovie = item.mediaType == "movie"
        let dupReq: NSFetchRequest<WantToWatchItem> = WantToWatchItem.fetchRequest()
        dupReq.fetchLimit = 1
        dupReq.predicate = NSPredicate(format: "tmdbId == %d AND isMovie == %@", item.id, NSNumber(value: isMovie))
        if let existing = try? viewContext.fetch(dupReq), !existing.isEmpty {
            return true
        }

        let newItem = WantToWatchItem(context: viewContext)
        newItem.id = UUID()
        newItem.createdDate = Date()
        newItem.modifiedDate = Date()
        newItem.tmdbId = Int32(item.id)
        newItem.title = item.displayTitle
        newItem.overview = item.overview
        newItem.posterPath = item.posterPath
        newItem.backdropPath = item.backdropPath
        newItem.rating = item.rating
        newItem.isMovie = isMovie
        newItem.releaseDate = TMDBService.shared.parseDate(item.releaseDate ?? item.firstAirDate)
        newItem.isWatched = false
        newItem.mediaCategory = isMovie ? "movie" : "tv"

        if viewContext.inkSlateSave(module: "WantToWatch") {
            let itemObjectID = newItem.objectID
            let tmdbId = Int(newItem.tmdbId)
            let fallbackOverview = newItem.overview
            Task {
                await determineAndSetCategory(
                    objectID: itemObjectID,
                    tmdbId: tmdbId,
                    isMovie: isMovie,
                    fallbackOverview: fallbackOverview
                )
            }
            return true
        } else {
            if !newItem.isDeleted {
                viewContext.delete(newItem)
            }
            return false
        }
    }

    /// Two devices adding the same title before syncing leaves duplicates. Keep one per (tmdbId, isMovie).
    /// The keeper is chosen deterministically (oldest created, then id) so that every device keeps the
    /// same item and none of them deletes "the other" copy; watched state is merged into the keeper.
    private func deduplicateItems() {
        var groups: [Int64: [WantToWatchItem]] = [:]
        for item in allItems where item.tmdbId > 0 && !item.isDeleted && item.managedObjectContext != nil {
            let key = makeLibraryTmdbKey(tmdbId: Int(item.tmdbId), isMovie: item.isMovie)
            groups[key, default: []].append(item)
        }

        var changed = false
        for items in groups.values where items.count > 1 {
            let sorted = items.sorted {
                let a = $0.createdDate ?? .distantFuture
                let b = $1.createdDate ?? .distantFuture
                if a != b { return a < b }
                return ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "")
            }
            guard let keeper = sorted.first else { continue }
            let duplicates = sorted.dropFirst()
            if !keeper.isWatched, let watched = duplicates.filter({ $0.isWatched }).min(by: {
                ($0.watchedDate ?? .distantFuture) < ($1.watchedDate ?? .distantFuture)
            }) {
                keeper.isWatched = true
                keeper.watchedDate = watched.watchedDate ?? Date()
                keeper.modifiedDate = Date()
            }
            for duplicate in duplicates {
                viewContext.delete(duplicate)
            }
            changed = true
        }

        if changed {
            _ = viewContext.inkSlateSave(module: "WantToWatch")
        }
    }

    private func determineAndSetCategory(
        objectID: NSManagedObjectID,
        tmdbId: Int,
        isMovie: Bool,
        fallbackOverview: String?
    ) async {
        guard tmdbId > 0 else { return }
        do {
            let resolvedCategory = try await TMDBService.shared.classifyMediaCategory(
                id: tmdbId,
                isMovie: isMovie,
                fallbackOverview: fallbackOverview
            )
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard let item = try? viewContext.existingObject(with: objectID) as? WantToWatchItem,
                      !item.isDeleted,
                      item.managedObjectContext != nil else { return }
                guard item.mediaCategory != resolvedCategory else { return }
                let previousCategory = item.mediaCategory
                let previousModified = item.modifiedDate
                item.mediaCategory = resolvedCategory
                item.modifiedDate = Date()
                if !viewContext.inkSlateSave(module: "WantToWatch") {
                    item.mediaCategory = previousCategory
                    item.modifiedDate = previousModified
                }
            }
        } catch {
            // Keep default category from media type.
        }
    }
}

// MARK: - Horizontal Shelf Section

struct WatchShelfSection: View {
    let category: String
    let items: [WantToWatchItem]
    let onSelect: (WantToWatchItem) -> Void
    @State private var containerWidth: CGFloat = 390

    var categoryTitle: String {
        switch category {
        case "anime": return "Anime"
        case "cartoon", "tv": return "TV"
        case "movie": return "Movies"
        default: return category.capitalized
        }
    }

    var categoryIcon: String {
        switch category {
        case "anime": return "sparkles"
        case "cartoon", "tv": return "tv.fill"
        case "movie": return "film.fill"
        default: return "play.circle.fill"
        }
    }

    var categoryColor: Color {
        switch category {
        case "anime": return .purple
        case "cartoon", "tv": return DesignSystem.Colors.success
        case "movie": return DesignSystem.Colors.info
        default: return DesignSystem.Colors.accent
        }
    }

    var body: some View {
        let posterWidth = WatchShelfLayout.shelfPosterWidth(containerWidth: containerWidth)

        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            HStack(spacing: 8) {
                Image(systemName: categoryIcon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(categoryColor)

                Text(categoryTitle)
                    .font(DesignSystem.Typography.title2)
                    .fontWeight(.semibold)
                    .foregroundColor(DesignSystem.Colors.textPrimary)

                Text("\(items.count)")
                    .font(DesignSystem.Typography.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(categoryColor.opacity(0.12))
                    .clipShape(Capsule())

                Spacer()
            }
            .padding(.horizontal, DesignSystem.Spacing.lg)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: WatchShelfLayout.shelfSpacing) {
                    ForEach(items, id: \.objectID) { item in
                        WatchPosterCard(item: item, onSelect: onSelect)
                            .frame(width: posterWidth)
                    }
                }
                .padding(.horizontal, DesignSystem.Spacing.lg)
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if newWidth > 0 {
                containerWidth = newWidth
            }
        }
    }
}

// MARK: - Poster Card (library item)

struct WatchPosterCard: View {
    @ObservedObject var item: WantToWatchItem
    let onSelect: (WantToWatchItem) -> Void
    @Environment(\.managedObjectContext) private var viewContext
    @State private var showDeleteConfirmation = false

    private var thumbnailPosterURL: URL? {
        TMDBService.imageURL(path: item.posterPath, size: .posterThumbnail)
    }

    var body: some View {
        if item.isDeleted || item.managedObjectContext == nil {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    Button {
                        onSelect(item)
                    } label: {
                        posterImage
                    }
                    .buttonStyle(.plain)

                    Button {
                        toggleWatchedStatus()
                    } label: {
                        Image(systemName: item.isWatched ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(
                                item.isWatched ? DesignSystem.Colors.success : Color.white.opacity(0.95),
                                item.isWatched ? Color.white : Color.black.opacity(0.35)
                            )
                            .shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 1)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(item.isWatched ? "Mark as unwatched" : "Mark as watched")
                }

                Button {
                    onSelect(item)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title ?? "Unknown")
                            .font(DesignSystem.Typography.caption)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(minHeight: 28, alignment: .top)

                        HStack(spacing: 4) {
                            if item.rating > 0 {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 8))
                                    .foregroundColor(DesignSystem.Colors.warning)
                                Text(String(format: "%.1f", item.rating))
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                            }

                            Spacer(minLength: 0)

                            if item.isWatched {
                                Text("Watched")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundColor(DesignSystem.Colors.success)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .contextMenu {
                Button {
                    toggleWatchedStatus()
                } label: {
                    Label(
                        item.isWatched ? "Mark as Unwatched" : "Mark as Watched",
                        systemImage: item.isWatched ? "circle" : "checkmark.circle"
                    )
                }

                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
            .alert("Delete Item", isPresented: $showDeleteConfirmation) {
                Button("Cancel", role: .cancel) { }
                Button("Delete", role: .destructive) {
                    deleteItem()
                }
            } message: {
                Text("Remove \"\(item.title ?? "this item")\" from your list?")
            }
        }
    }

    private var posterImage: some View {
        let posterURL = thumbnailPosterURL
        return ZStack(alignment: .bottomLeading) {
            Group {
                if let posterURL {
                    AsyncImage(url: posterURL) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        case .failure:
                            posterPlaceholder
                        case .empty:
                            posterPlaceholder
                                .overlay(ProgressView().controlSize(.mini))
                        @unknown default:
                            posterPlaceholder
                        }
                    }
                    .id(posterURL)
                } else {
                    posterPlaceholder
                }
            }
            .aspectRatio(2 / 3, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(
                        item.isWatched ? DesignSystem.Colors.success.opacity(0.7) : DesignSystem.Colors.border,
                        lineWidth: item.isWatched ? 2 : 0.5
                    )
            )
            .overlay {
                if item.isWatched {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.black.opacity(0.18))
                }
            }

            Text(item.isMovie ? "Movie" : "TV")
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.65))
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .padding(6)
        }
    }

    private var posterPlaceholder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(DesignSystem.Colors.backgroundSecondary)
            .aspectRatio(2 / 3, contentMode: .fit)
            .overlay(
                Image(systemName: item.isMovie ? "film" : "tv")
                    .font(.system(size: 20, weight: .light))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            )
    }

    private func toggleWatchedStatus() {
        guard !item.isDeleted, item.managedObjectContext != nil else { return }
        let previousWatched = item.isWatched
        let previousWatchedDate = item.watchedDate
        let previousModified = item.modifiedDate

        withAnimation(.easeInOut(duration: 0.15)) {
            item.isWatched.toggle()
            item.modifiedDate = Date()
            item.watchedDate = item.isWatched ? Date() : nil
        }

        if !viewContext.inkSlateSave(module: "WantToWatch") {
            item.isWatched = previousWatched
            item.watchedDate = previousWatchedDate
            item.modifiedDate = previousModified
            wantToWatchLog.error("Save watched status failed")
        }
    }

    private func deleteItem() {
        guard !item.isDeleted, item.managedObjectContext != nil else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            viewContext.delete(item)
        }
        if !viewContext.inkSlateSave(module: "WantToWatch") {
            viewContext.rollback()
        }
    }
}

// MARK: - Search Poster Card

struct SearchPosterCard: View {
    let item: TMDBItem
    let isInLibrary: Bool
    let onAdd: () -> Bool
    var onTitleTap: (() -> Void)? = nil
    @State private var isAdding = false

    var body: some View {
        let posterURL = item.thumbnailPosterURL
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let posterURL {
                        AsyncImage(url: posterURL) { phase in
                            switch phase {
                            case .success(let image):
                                image
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            default:
                                searchPosterPlaceholder
                            }
                        }
                        .id(posterURL)
                    } else {
                        searchPosterPlaceholder
                    }
                }
                .aspectRatio(2 / 3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    onTitleTap?()
                }

                Button {
                    guard !isInLibrary, !isAdding else { return }
                    isAdding = true
                    _ = onAdd()
                    isAdding = false
                } label: {
                    Group {
                        if isAdding {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                                .frame(width: 24, height: 24)
                                .background(DesignSystem.Colors.info)
                                .clipShape(Circle())
                        } else {
                            Image(systemName: isInLibrary ? "checkmark.circle.fill" : "plus.circle.fill")
                                .font(.system(size: 22, weight: .semibold))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(
                                    isInLibrary ? DesignSystem.Colors.success : Color.white,
                                    isInLibrary ? Color.white : DesignSystem.Colors.info
                                )
                                .shadow(color: .black.opacity(0.3), radius: 2, x: 0, y: 1)
                        }
                    }
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(isInLibrary || isAdding)
                .accessibilityLabel(isInLibrary ? "In Library" : "Add to watchlist")
            }

            Button {
                onTitleTap?()
            } label: {
                Text(item.displayTitle)
                    .font(DesignSystem.Typography.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: 28, alignment: .top)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 4) {
                if item.rating > 0 {
                    Image(systemName: "star.fill")
                        .font(.system(size: 8))
                        .foregroundColor(DesignSystem.Colors.warning)
                    Text(String(format: "%.1f", item.rating))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                Spacer(minLength: 0)
                Text(item.mediaType == "movie" ? "Movie" : "TV")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            }
        }
    }

    private var searchPosterPlaceholder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(DesignSystem.Colors.backgroundSecondary)
            .overlay(
                Image(systemName: item.mediaType == "movie" ? "film" : "tv")
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            )
    }
}

// MARK: - Compact Category Tab

struct CompactCategoryTab: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let count: Int?
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))

                Text(title)
                    .font(DesignSystem.Typography.caption)
                    .fontWeight(.semibold)

                if let count, count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(isSelected ? Color.white.opacity(0.25) : color.opacity(0.2))
                        .cornerRadius(6)
                }
            }
            .foregroundColor(isSelected ? .white : color)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                Capsule()
                    .fill(isSelected ? color : color.opacity(0.1))
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Compact Filter Pill

struct CompactFilterPill: View {
    let filter: WantToWatchMainView.WatchFilter
    let isSelected: Bool
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: filter.icon)
                    .font(.system(size: 11, weight: .semibold))

                Text(filter.rawValue)
                    .font(DesignSystem.Typography.caption)
                    .fontWeight(.semibold)

                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(isSelected ? Color.white.opacity(0.25) : filter.color.opacity(0.2))
                        .cornerRadius(6)
                }
            }
            .foregroundColor(isSelected ? .white : filter.color)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(isSelected ? filter.color : filter.color.opacity(0.1))
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Search Bar

struct SearchBarEnhanced: View {
    @Binding var text: String
    var isSearching: Bool = false
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(DesignSystem.Colors.textTertiary)
                .font(.system(size: 15, weight: .semibold))

            TextField("Search movies, shows…", text: $text)
                .font(DesignSystem.Typography.body)
                #if os(iOS)
                .textInputAutocapitalization(.none)
                #endif
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .focused($isFocused)
                .tint(DesignSystem.Colors.info)

            if isSearching {
                ProgressView()
                    .controlSize(.small)
            }

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                        .font(.system(size: 16))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(12)
        .background(DesignSystem.Colors.backgroundSecondary)
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isFocused ? DesignSystem.Colors.info : DesignSystem.Colors.border, lineWidth: 1)
        )
    }
}

// MARK: - Watch Stats

struct WatchStatsView: View {
    let items: FetchedResults<WantToWatchItem>
    @Environment(\.dismiss) private var dismiss

    private struct StatsSummary {
        var total = 0
        var watched = 0
        var upNext = 0
        var movies = 0
        var tv = 0
        var anime = 0
        var ratingSum = 0.0
        var ratedCount = 0

        var averageTMDBRating: Double {
            ratedCount > 0 ? ratingSum / Double(ratedCount) : 0
        }
    }

    private func computeSummary() -> StatsSummary {
        var summary = StatsSummary()
        for item in items where !item.isDeleted && item.managedObjectContext != nil {
            summary.total += 1
            if item.isWatched {
                summary.watched += 1
            } else {
                summary.upNext += 1
            }
            switch item.watchShelfCategory {
            case "movie": summary.movies += 1
            case "tv": summary.tv += 1
            case "anime": summary.anime += 1
            default: break
            }
            if item.rating > 0 {
                summary.ratingSum += item.rating
                summary.ratedCount += 1
            }
        }
        return summary
    }

    var body: some View {
        let summary = computeSummary()
        let avgText = summary.ratedCount > 0 ? String(format: "%.1f", summary.averageTMDBRating) : "—"

        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.xl) {
                    VStack(spacing: DesignSystem.Spacing.sm) {
                        Text("Watch Statistics")
                            .font(DesignSystem.Typography.largeTitle)
                            .fontWeight(.bold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        Text("Your entertainment journey")
                            .font(DesignSystem.Typography.callout)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .padding(.top, DesignSystem.Spacing.lg)

                    LazyVGrid(columns: [
                        GridItem(.flexible()),
                        GridItem(.flexible())
                    ], spacing: DesignSystem.Spacing.lg) {
                        WatchStatTile(title: "Total", value: "\(summary.total)", icon: "square.stack", color: DesignSystem.Colors.accent)
                        WatchStatTile(title: "Watched", value: "\(summary.watched)", icon: "checkmark.circle", color: DesignSystem.Colors.success)
                        WatchStatTile(title: "Up Next", value: "\(summary.upNext)", icon: "play.circle", color: DesignSystem.Colors.info)
                        WatchStatTile(title: "Movies", value: "\(summary.movies)", icon: "film", color: DesignSystem.Colors.warning)
                        WatchStatTile(title: "TV Shows", value: "\(summary.tv)", icon: "tv", color: DesignSystem.Colors.error)
                        WatchStatTile(title: "Anime", value: "\(summary.anime)", icon: "sparkles", color: .purple)
                        WatchStatTile(title: "Avg TMDB Rating", value: avgText, icon: "star.fill", color: DesignSystem.Colors.warning)
                    }
                    .padding(.horizontal, DesignSystem.Spacing.lg)

                    if summary.total > 0 {
                        VStack(spacing: DesignSystem.Spacing.md) {
                            Text("Watch Progress")
                                .font(DesignSystem.Typography.title2)
                                .fontWeight(.semibold)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            ZStack {
                                Circle()
                                    .stroke(DesignSystem.Colors.border, lineWidth: 8)
                                    .frame(width: 120, height: 120)

                                Circle()
                                    .trim(from: 0, to: CGFloat(summary.watched) / CGFloat(summary.total))
                                    .stroke(
                                        DesignSystem.Colors.success,
                                        style: StrokeStyle(lineWidth: 8, lineCap: .round)
                                    )
                                    .frame(width: 120, height: 120)
                                    .rotationEffect(.degrees(-90))
                                    .animation(.easeInOut(duration: 0.8), value: summary.watched)

                                VStack(spacing: 2) {
                                    Text("\(Int((CGFloat(summary.watched) / CGFloat(summary.total)) * 100))%")
                                        .font(DesignSystem.Typography.title1)
                                        .fontWeight(.bold)
                                        .foregroundColor(DesignSystem.Colors.textPrimary)
                                    Text("Complete")
                                        .font(DesignSystem.Typography.caption)
                                        .foregroundColor(DesignSystem.Colors.textSecondary)
                                }
                            }
                        }
                        .padding(DesignSystem.Spacing.xl)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 16)
                                .fill(DesignSystem.Colors.surface)
                        )
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                    }

                    Spacer(minLength: DesignSystem.Spacing.xl)
                }
            }
            .background(DesignSystem.Colors.background)
            .navigationTitle("Statistics")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") { dismiss() }
                        .foregroundColor(DesignSystem.Colors.info)
                }
            }
            .macAdaptiveSheetFrame(minWidth: 480, idealWidth: 540, minHeight: 460, idealHeight: 580)
        }
    }
}

private struct WatchStatTile: View {
    let title: String
    let value: String
    let icon: String
    let color: Color

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(value)
                    .font(DesignSystem.Typography.headline)
                    .fontWeight(.bold)
            }
            .foregroundColor(color)

            Text(title)
                .font(DesignSystem.Typography.caption)
                .foregroundColor(DesignSystem.Colors.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .padding(.horizontal, 12)
        .background(color.opacity(0.1))
        .cornerRadius(10)
    }
}

// MARK: - Item Detail View (Saved Library Item)

struct ItemDetailView: View {
    @ObservedObject var item: WantToWatchItem
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext
    @State private var fullDetails: TMDBFullDetails?
    @State private var isLoadingDetails = false
    @State private var loadError: String?
    @State private var showingDeleteConfirmation = false

    private let categoryChoices: [(key: String, title: String, icon: String, color: Color)] = [
        ("movie", "Movie", "film.fill", DesignSystem.Colors.info),
        ("tv", "TV", "tv.fill", DesignSystem.Colors.success),
        ("anime", "Anime", "sparkles", .purple)
    ]

    var body: some View {
        NavigationStack {
            Group {
                if item.isDeleted || item.managedObjectContext == nil {
                    ProgressView()
                } else {
                    ScrollView {
                        VStack(spacing: DesignSystem.Spacing.xl) {
                            VStack(spacing: DesignSystem.Spacing.lg) {
                                let heroPosterURL = item.posterURL
                                Group {
                                    if let heroPosterURL {
                                        AsyncImage(url: heroPosterURL) { phase in
                                            switch phase {
                                            case .success(let image):
                                                image
                                                    .resizable()
                                                    .aspectRatio(contentMode: .fill)
                                            default:
                                                detailPosterPlaceholder
                                            }
                                        }
                                        .id(heroPosterURL)
                                    } else {
                                        detailPosterPlaceholder
                                    }
                                }
                                .frame(width: 180, height: 270)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .shadow(color: DesignSystem.Shadows.medium, radius: 8, x: 0, y: 4)

                                VStack(spacing: DesignSystem.Spacing.md) {
                                    Text(item.title ?? "Unknown")
                                        .font(DesignSystem.Typography.largeTitle)
                                        .fontWeight(.bold)
                                        .foregroundColor(DesignSystem.Colors.textPrimary)
                                        .multilineTextAlignment(.center)

                                    if let tagline = fullDetails?.tagline, !tagline.isEmpty {
                                        Text("\"\(tagline)\"")
                                            .font(DesignSystem.Typography.callout)
                                            .italic()
                                            .foregroundColor(DesignSystem.Colors.textSecondary)
                                            .multilineTextAlignment(.center)
                                    }

                                    HStack(spacing: DesignSystem.Spacing.md) {
                                        if item.rating > 0 {
                                            Label(String(format: "%.1f", item.rating), systemImage: "star.fill")
                                                .font(DesignSystem.Typography.callout)
                                                .fontWeight(.semibold)
                                                .foregroundColor(DesignSystem.Colors.warning)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(DesignSystem.Colors.warning.opacity(0.1))
                                                .cornerRadius(8)
                                        }

                                        if let runtime = fullDetails?.runtime, runtime > 0 {
                                            Label(formatWatchRuntime(runtime, isMovie: item.isMovie), systemImage: "clock")
                                                .font(DesignSystem.Typography.callout)
                                                .foregroundColor(DesignSystem.Colors.textSecondary)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(DesignSystem.Colors.backgroundSecondary)
                                                .cornerRadius(8)
                                        }

                                        if let releaseDate = item.releaseDate {
                                            Text(releaseDate.formatted(.dateTime.year()))
                                                .font(DesignSystem.Typography.callout)
                                                .fontWeight(.medium)
                                                .foregroundColor(DesignSystem.Colors.textSecondary)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(DesignSystem.Colors.backgroundSecondary)
                                                .cornerRadius(8)
                                        }
                                    }

                                    if !item.isMovie,
                                       let seasons = fullDetails?.numberOfSeasons,
                                       let episodes = fullDetails?.numberOfEpisodes {
                                        HStack(spacing: DesignSystem.Spacing.md) {
                                            Label("\(seasons) Season\(seasons == 1 ? "" : "s")", systemImage: "tv")
                                            Label("\(episodes) Episode\(episodes == 1 ? "" : "s")", systemImage: "play.rectangle.on.rectangle")
                                        }
                                        .font(DesignSystem.Typography.caption)
                                        .foregroundColor(DesignSystem.Colors.textSecondary)
                                    }

                                    if let genres = fullDetails?.genres, !genres.isEmpty {
                                        ScrollView(.horizontal, showsIndicators: false) {
                                            HStack(spacing: 8) {
                                                ForEach(genres.prefix(4)) { genre in
                                                    Text(genre.name)
                                                        .font(DesignSystem.Typography.caption)
                                                        .fontWeight(.medium)
                                                        .foregroundColor(DesignSystem.Colors.info)
                                                        .padding(.horizontal, 10)
                                                        .padding(.vertical, 5)
                                                        .background(DesignSystem.Colors.info.opacity(0.1))
                                                        .cornerRadius(8)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(DesignSystem.Spacing.lg)
                            .frame(maxWidth: .infinity)
                            .background(
                                RoundedRectangle(cornerRadius: 20)
                                    .fill(DesignSystem.Colors.surface)
                            )
                            .padding(.horizontal, DesignSystem.Spacing.lg)

                            // Shelf category selector so users can reclassify (e.g. Movie / TV / Anime)
                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                                Text("Shelf Category")
                                    .font(DesignSystem.Typography.caption)
                                    .fontWeight(.semibold)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                HStack(spacing: DesignSystem.Spacing.sm) {
                                    ForEach(categoryChoices, id: \.key) { choice in
                                        let isCurrent = item.watchShelfCategory == choice.key
                                        Button {
                                            updateCategory(to: choice.key)
                                        } label: {
                                            HStack(spacing: 5) {
                                                Image(systemName: choice.icon)
                                                    .font(.system(size: 11, weight: .semibold))
                                                Text(choice.title)
                                                    .font(DesignSystem.Typography.caption)
                                                    .fontWeight(.semibold)
                                            }
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 9)
                                            .foregroundColor(isCurrent ? .white : choice.color)
                                            .background(
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .fill(isCurrent ? choice.color : choice.color.opacity(0.12))
                                            )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(.horizontal, DesignSystem.Spacing.lg)

                            Button(action: toggleWatchedStatus) {
                                HStack(spacing: 8) {
                                    Image(systemName: item.isWatched ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 18, weight: .semibold))
                                    Text(item.isWatched ? "Mark as Unwatched" : "Mark as Watched")
                                        .font(DesignSystem.Typography.headline)
                                        .fontWeight(.semibold)
                                }
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(item.isWatched ? DesignSystem.Colors.error : DesignSystem.Colors.success)
                                )
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, DesignSystem.Spacing.lg)

                            if let cast = fullDetails?.cast, !cast.isEmpty {
                                VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                                    Text("Cast")
                                        .font(DesignSystem.Typography.title2)
                                        .fontWeight(.semibold)
                                        .foregroundColor(DesignSystem.Colors.textPrimary)
                                        .padding(.horizontal, DesignSystem.Spacing.lg)

                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: DesignSystem.Spacing.md) {
                                            ForEach(cast, id: \.uniqueKey) { actor in
                                                CastMemberCard(actor: actor)
                                            }
                                        }
                                        .padding(.horizontal, DesignSystem.Spacing.lg)
                                    }
                                }
                            }

                            if let directors = fullDetails?.directors, !directors.isEmpty {
                                VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                                    Text(item.isMovie ? "Director" : "Created By")
                                        .font(DesignSystem.Typography.title2)
                                        .fontWeight(.semibold)
                                        .foregroundColor(DesignSystem.Colors.textPrimary)

                                    VStack(alignment: .leading, spacing: 8) {
                                        ForEach(directors, id: \.uniqueKey) { person in
                                            HStack(spacing: 12) {
                                                let profileURL = person.profileURL
                                                Group {
                                                    if let profileURL {
                                                        AsyncImage(url: profileURL) { image in
                                                            image.resizable().aspectRatio(contentMode: .fill)
                                                        } placeholder: {
                                                            personAvatarPlaceholder
                                                        }
                                                        .id(profileURL)
                                                    } else {
                                                        personAvatarPlaceholder
                                                    }
                                                }
                                                .frame(width: 40, height: 40)
                                                .clipShape(Circle())

                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(person.name)
                                                        .font(DesignSystem.Typography.body)
                                                        .fontWeight(.medium)
                                                        .foregroundColor(DesignSystem.Colors.textPrimary)
                                                    Text(person.job)
                                                        .font(DesignSystem.Typography.caption)
                                                        .foregroundColor(DesignSystem.Colors.textSecondary)
                                                }
                                            }
                                        }
                                    }
                                }
                                .padding(DesignSystem.Spacing.lg)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 16)
                                        .fill(DesignSystem.Colors.surface)
                                )
                                .padding(.horizontal, DesignSystem.Spacing.lg)
                            }

                            if let overview = item.overview, !overview.isEmpty {
                                VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                                    Text("Overview")
                                        .font(DesignSystem.Typography.title2)
                                        .fontWeight(.semibold)
                                        .foregroundColor(DesignSystem.Colors.textPrimary)

                                    Text(overview)
                                        .font(DesignSystem.Typography.body)
                                        .foregroundColor(DesignSystem.Colors.textSecondary)
                                        .lineSpacing(4)
                                }
                                .padding(DesignSystem.Spacing.lg)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 16)
                                        .fill(DesignSystem.Colors.surface)
                                )
                                .padding(.horizontal, DesignSystem.Spacing.lg)
                            }

                            if isLoadingDetails {
                                ProgressView("Loading details…")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                                    .padding()
                            }

                            if let loadError, !isLoadingDetails {
                                VStack(spacing: DesignSystem.Spacing.sm) {
                                    Text(loadError)
                                        .font(DesignSystem.Typography.callout)
                                        .foregroundColor(DesignSystem.Colors.error)
                                        .multilineTextAlignment(.center)

                                    Button {
                                        Task {
                                            await loadFullDetails(force: true)
                                        }
                                    } label: {
                                        Label("Retry", systemImage: "arrow.clockwise")
                                            .font(DesignSystem.Typography.caption)
                                            .fontWeight(.semibold)
                                            .foregroundColor(DesignSystem.Colors.info)
                                            .padding(.horizontal, DesignSystem.Spacing.lg)
                                            .padding(.vertical, DesignSystem.Spacing.xs)
                                            .background(DesignSystem.Colors.info.opacity(0.12))
                                            .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, DesignSystem.Spacing.lg)
                            }

                            Button(role: .destructive) {
                                showingDeleteConfirmation = true
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "trash")
                                    Text("Remove from Watchlist")
                                        .fontWeight(.semibold)
                                }
                                .font(DesignSystem.Typography.body)
                                .foregroundColor(DesignSystem.Colors.error)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(DesignSystem.Colors.error.opacity(0.1))
                                .cornerRadius(12)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .stroke(DesignSystem.Colors.error.opacity(0.3), lineWidth: 0.5)
                                )
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, DesignSystem.Spacing.lg)

                            TMDBAttributionView()

                            Spacer(minLength: DesignSystem.Spacing.xl)
                        }
                        .padding(.top, DesignSystem.Spacing.md)
                    }
                }
            }
            .background(DesignSystem.Colors.background)
            .navigationTitle("Details")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") { dismiss() }
                        .foregroundColor(DesignSystem.Colors.info)
                }
            }
            .alert("Remove from Watchlist?", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) {
                    deleteItem()
                }
            } message: {
                Text("Remove \"\(item.title ?? "this item")\" from your watchlist?")
            }
            .macAdaptiveSheetFrame(minWidth: 520, idealWidth: 640, minHeight: 600, idealHeight: 760)
            .task(id: item.objectID) {
                await loadFullDetails()
            }
        }
    }

    private var detailPosterPlaceholder: some View {
        RoundedRectangle(cornerRadius: 16)
            .fill(DesignSystem.Colors.backgroundSecondary)
            .overlay(
                Image(systemName: item.isMovie ? "film" : "tv")
                    .font(.system(size: 32, weight: .light))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            )
    }

    private var personAvatarPlaceholder: some View {
        Circle()
            .fill(DesignSystem.Colors.backgroundSecondary)
            .overlay(
                Image(systemName: "person.fill")
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            )
    }

    private func loadFullDetails(force: Bool = false) async {
        guard !item.isDeleted, item.managedObjectContext != nil, item.tmdbId > 0 else { return }
        if !force && fullDetails != nil { return }
        isLoadingDetails = true
        loadError = nil

        do {
            let details = try await TMDBService.shared.fetchFullDetails(
                id: Int(item.tmdbId),
                isMovie: item.isMovie
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                fullDetails = details
                isLoadingDetails = false
                loadError = nil
            }
        } catch is CancellationError {
            await MainActor.run { isLoadingDetails = false }
        } catch {
            if Task.isCancelled {
                await MainActor.run { isLoadingDetails = false }
                return
            }
            await MainActor.run {
                loadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                isLoadingDetails = false
            }
        }
    }

    private func updateCategory(to newCategory: String) {
        guard !item.isDeleted, item.managedObjectContext != nil else { return }
        guard item.watchShelfCategory != newCategory else { return }
        let previousCategory = item.mediaCategory
        let previousModified = item.modifiedDate

        withAnimation(.easeInOut(duration: 0.15)) {
            item.mediaCategory = newCategory
            item.modifiedDate = Date()
        }

        if !viewContext.inkSlateSave(module: "WantToWatch") {
            item.mediaCategory = previousCategory
            item.modifiedDate = previousModified
            wantToWatchLog.error("Save media category failed")
        }
    }

    private func toggleWatchedStatus() {
        guard !item.isDeleted, item.managedObjectContext != nil else { return }
        let previousWatched = item.isWatched
        let previousWatchedDate = item.watchedDate
        let previousModified = item.modifiedDate

        withAnimation(.easeInOut(duration: 0.15)) {
            item.isWatched.toggle()
            item.modifiedDate = Date()
            item.watchedDate = item.isWatched ? Date() : nil
        }

        if !viewContext.inkSlateSave(module: "WantToWatch") {
            item.isWatched = previousWatched
            item.watchedDate = previousWatchedDate
            item.modifiedDate = previousModified
            wantToWatchLog.error("Save watched status failed")
        }
    }

    private func deleteItem() {
        guard !item.isDeleted, item.managedObjectContext != nil else {
            dismiss()
            return
        }
        viewContext.delete(item)
        if viewContext.inkSlateSave(module: "WantToWatch") {
            dismiss()
        } else {
            viewContext.rollback()
        }
    }
}

// MARK: - Cast Member Card

struct CastMemberCard: View {
    let actor: TMDBCastMember

    var body: some View {
        let profileURL = actor.profileURL
        VStack(spacing: 8) {
            Group {
                if let profileURL {
                    AsyncImage(url: profileURL) { image in
                        image.resizable().aspectRatio(contentMode: .fill)
                    } placeholder: {
                        castPlaceholder
                    }
                    .id(profileURL)
                } else {
                    castPlaceholder
                }
            }
            .frame(width: 80, height: 100)
            .cornerRadius(10)
            .clipped()

            VStack(spacing: 2) {
                Text(actor.name)
                    .font(DesignSystem.Typography.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)

                if let character = actor.character, !character.isEmpty {
                    Text(character)
                        .font(.system(size: 10))
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(width: 80)
        }
    }

    private var castPlaceholder: some View {
        Rectangle()
            .fill(DesignSystem.Colors.backgroundSecondary)
            .overlay(
                Image(systemName: "person.fill")
                    .font(.system(size: 24))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            )
    }
}

#Preview {
    WantToWatchMainView()
        .environment(\.managedObjectContext, PersistenceController.shared.container.viewContext)
}

// MARK: - TMDB Search Result Detail View

struct TMDBItemDetailView: View {
    let item: TMDBItem
    let isInLibrary: Bool
    let onAdd: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var isAdding = false
    @State private var fullDetails: TMDBFullDetails?
    @State private var isLoadingDetails = false
    @State private var loadError: String?

    var body: some View {
        let heroPosterURL = item.posterURL
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.xl) {
                    VStack(spacing: DesignSystem.Spacing.lg) {
                        Group {
                            if let heroPosterURL {
                                AsyncImage(url: heroPosterURL) { phase in
                                    switch phase {
                                    case .success(let image):
                                        image
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                    default:
                                        tmdbPosterPlaceholder
                                    }
                                }
                                .id(heroPosterURL)
                            } else {
                                tmdbPosterPlaceholder
                            }
                        }
                        .frame(width: 180, height: 270)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .shadow(color: DesignSystem.Shadows.medium, radius: 8, x: 0, y: 4)

                        VStack(spacing: DesignSystem.Spacing.md) {
                            Text(item.displayTitle)
                                .font(DesignSystem.Typography.largeTitle)
                                .fontWeight(.bold)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                                .multilineTextAlignment(.center)

                            if let tagline = fullDetails?.tagline, !tagline.isEmpty {
                                Text("\"\(tagline)\"")
                                    .font(DesignSystem.Typography.callout)
                                    .italic()
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                                    .multilineTextAlignment(.center)
                            }

                            HStack(spacing: DesignSystem.Spacing.md) {
                                if item.rating > 0 {
                                    Label(String(format: "%.1f", item.rating), systemImage: "star.fill")
                                        .font(DesignSystem.Typography.callout)
                                        .fontWeight(.semibold)
                                        .foregroundColor(DesignSystem.Colors.warning)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(DesignSystem.Colors.warning.opacity(0.1))
                                        .cornerRadius(8)
                                }

                                if let runtime = fullDetails?.runtime, runtime > 0 {
                                    Label(formatWatchRuntime(runtime, isMovie: item.isMovie), systemImage: "clock")
                                        .font(DesignSystem.Typography.callout)
                                        .foregroundColor(DesignSystem.Colors.textSecondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(DesignSystem.Colors.backgroundSecondary)
                                        .cornerRadius(8)
                                }

                                if let displayDate = item.displayDate?.trimmingCharacters(in: .whitespacesAndNewlines), !displayDate.isEmpty {
                                    Text(String(displayDate.prefix(4)))
                                        .font(DesignSystem.Typography.callout)
                                        .fontWeight(.medium)
                                        .foregroundColor(DesignSystem.Colors.textSecondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(DesignSystem.Colors.backgroundSecondary)
                                        .cornerRadius(8)
                                }
                            }

                            if !item.isMovie,
                               let seasons = fullDetails?.numberOfSeasons,
                               let episodes = fullDetails?.numberOfEpisodes {
                                HStack(spacing: DesignSystem.Spacing.md) {
                                    Label("\(seasons) Season\(seasons == 1 ? "" : "s")", systemImage: "tv")
                                    Label("\(episodes) Episode\(episodes == 1 ? "" : "s")", systemImage: "play.rectangle.on.rectangle")
                                }
                                .font(DesignSystem.Typography.caption)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                            }

                            if let genres = fullDetails?.genres, !genres.isEmpty {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(genres.prefix(4)) { genre in
                                            Text(genre.name)
                                                .font(DesignSystem.Typography.caption)
                                                .fontWeight(.medium)
                                                .foregroundColor(DesignSystem.Colors.info)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(DesignSystem.Colors.info.opacity(0.1))
                                                .cornerRadius(8)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 20)
                            .fill(DesignSystem.Colors.surface)
                    )
                    .padding(.horizontal, DesignSystem.Spacing.lg)

                    Button(action: {
                        guard !isInLibrary, !isAdding else { return }
                        isAdding = true
                        _ = onAdd()
                        isAdding = false
                    }) {
                        HStack(spacing: 8) {
                            if isAdding {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            } else {
                                Image(systemName: isInLibrary ? "checkmark.circle.fill" : "plus.circle.fill")
                                    .font(.system(size: 18, weight: .semibold))
                            }
                            Text(isInLibrary ? "In Library" : "Add to Watchlist")
                                .font(DesignSystem.Typography.headline)
                                .fontWeight(.semibold)
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(isInLibrary ? DesignSystem.Colors.success : DesignSystem.Colors.info)
                        )
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                    .disabled(isInLibrary || isAdding)

                    if let cast = fullDetails?.cast, !cast.isEmpty {
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                            Text("Cast")
                                .font(DesignSystem.Typography.title2)
                                .fontWeight(.semibold)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                                .padding(.horizontal, DesignSystem.Spacing.lg)

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: DesignSystem.Spacing.md) {
                                    ForEach(cast, id: \.uniqueKey) { actor in
                                        CastMemberCard(actor: actor)
                                    }
                                }
                                .padding(.horizontal, DesignSystem.Spacing.lg)
                            }
                        }
                    }

                    if let directors = fullDetails?.directors, !directors.isEmpty {
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                            Text(item.isMovie ? "Director" : "Created By")
                                .font(DesignSystem.Typography.title2)
                                .fontWeight(.semibold)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(directors, id: \.uniqueKey) { person in
                                    HStack(spacing: 12) {
                                        let profileURL = person.profileURL
                                        Group {
                                            if let profileURL {
                                                AsyncImage(url: profileURL) { image in
                                                    image.resizable().aspectRatio(contentMode: .fill)
                                                } placeholder: {
                                                    tmdbPersonPlaceholder
                                                }
                                                .id(profileURL)
                                            } else {
                                                tmdbPersonPlaceholder
                                            }
                                        }
                                        .frame(width: 40, height: 40)
                                        .clipShape(Circle())

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(person.name)
                                                .font(DesignSystem.Typography.body)
                                                .fontWeight(.medium)
                                                .foregroundColor(DesignSystem.Colors.textPrimary)
                                            Text(person.job)
                                                .font(DesignSystem.Typography.caption)
                                                .foregroundColor(DesignSystem.Colors.textSecondary)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(DesignSystem.Spacing.lg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 16)
                                .fill(DesignSystem.Colors.surface)
                        )
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                    }

                    if let overview = item.overview, !overview.isEmpty {
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                            Text("Overview")
                                .font(DesignSystem.Typography.title2)
                                .fontWeight(.semibold)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            Text(overview)
                                .font(DesignSystem.Typography.body)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                                .lineSpacing(4)
                        }
                        .padding(DesignSystem.Spacing.lg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 16)
                                .fill(DesignSystem.Colors.surface)
                        )
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                    }

                    if isLoadingDetails {
                        ProgressView("Loading details…")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .padding()
                    }

                    if let loadError, !isLoadingDetails {
                        VStack(spacing: DesignSystem.Spacing.sm) {
                            Text(loadError)
                                .font(DesignSystem.Typography.callout)
                                .foregroundColor(DesignSystem.Colors.error)
                                .multilineTextAlignment(.center)

                            Button {
                                Task {
                                    await loadFullDetails(force: true)
                                }
                            } label: {
                                Label("Retry", systemImage: "arrow.clockwise")
                                    .font(DesignSystem.Typography.caption)
                                    .fontWeight(.semibold)
                                    .foregroundColor(DesignSystem.Colors.info)
                                    .padding(.horizontal, DesignSystem.Spacing.lg)
                                    .padding(.vertical, DesignSystem.Spacing.xs)
                                    .background(DesignSystem.Colors.info.opacity(0.12))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                    }

                    TMDBAttributionView()

                    Spacer(minLength: DesignSystem.Spacing.xl)
                }
                .padding(.top, DesignSystem.Spacing.md)
            }
            .background(DesignSystem.Colors.background)
            .navigationTitle("Details")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") { dismiss() }
                        .foregroundColor(DesignSystem.Colors.info)
                }
            }
            .macAdaptiveSheetFrame(minWidth: 520, idealWidth: 640, minHeight: 600, idealHeight: 760)
            .task(id: item.uniqueKey) {
                await loadFullDetails()
            }
        }
    }

    private var tmdbPosterPlaceholder: some View {
        RoundedRectangle(cornerRadius: 16)
            .fill(DesignSystem.Colors.backgroundSecondary)
            .overlay(
                Image(systemName: item.isMovie ? "film" : "tv")
                    .font(.system(size: 32, weight: .light))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            )
    }

    private var tmdbPersonPlaceholder: some View {
        Circle()
            .fill(DesignSystem.Colors.backgroundSecondary)
            .overlay(
                Image(systemName: "person.fill")
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            )
    }

    private func loadFullDetails(force: Bool = false) async {
        guard item.id > 0 else { return }
        if !force && fullDetails != nil { return }
        isLoadingDetails = true
        loadError = nil

        do {
            let details = try await TMDBService.shared.fetchFullDetails(
                id: item.id,
                isMovie: item.isMovie
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                fullDetails = details
                isLoadingDetails = false
                loadError = nil
            }
        } catch is CancellationError {
            await MainActor.run { isLoadingDetails = false }
        } catch {
            if Task.isCancelled {
                await MainActor.run { isLoadingDetails = false }
                return
            }
            await MainActor.run {
                loadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                isLoadingDetails = false
            }
        }
    }
}
