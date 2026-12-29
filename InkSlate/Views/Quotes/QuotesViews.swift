import SwiftUI
import CoreData
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Quote Category Enum

enum QuoteCategory: String, CaseIterable {
    case motivation = "motivation"
    case inspiration = "inspiration"
    case wisdom = "wisdom"
    case success = "success"
    case happiness = "happiness"
    case love = "love"
    case life = "life"
    case work = "work"
    case creativity = "creativity"
    case mindfulness = "mindfulness"

    /// Case-insensitive, whitespace-trimmed lookup so synced or legacy values resolve reliably.
    init?(normalized rawValue: String?) {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        self.init(rawValue: trimmed.lowercased())
    }

    var displayName: String {
        switch self {
        case .motivation: return "Motivation"
        case .inspiration: return "Inspiration"
        case .wisdom: return "Wisdom"
        case .success: return "Success"
        case .happiness: return "Happiness"
        case .love: return "Love"
        case .life: return "Life"
        case .work: return "Work"
        case .creativity: return "Creativity"
        case .mindfulness: return "Mindfulness"
        }
    }

    var icon: String {
        switch self {
        case .motivation: return "flame.fill"
        case .inspiration: return "lightbulb.fill"
        case .wisdom: return "brain.head.profile"
        case .success: return "trophy.fill"
        case .happiness: return "face.smiling.fill"
        case .love: return "heart.fill"
        case .life: return "leaf.fill"
        case .work: return "briefcase.fill"
        case .creativity: return "paintbrush.fill"
        case .mindfulness: return "leaf.arrow.circlepath"
        }
    }

    var color: Color {
        switch self {
        case .motivation: return .orange
        case .inspiration: return .yellow
        case .wisdom: return .purple
        case .success: return .green
        case .happiness: return .pink
        case .love: return .red
        case .life: return .mint
        case .work: return .blue
        case .creativity: return .indigo
        case .mindfulness: return .teal
        }
    }
}

// MARK: - Quote Filter & Helpers

enum QuoteFilter: Hashable {
    case all
    case favorites
    case category(QuoteCategory)

    var title: String {
        switch self {
        case .all: return "All"
        case .favorites: return "Favorites"
        case .category(let category): return category.displayName
        }
    }

    var icon: String {
        switch self {
        case .all: return "list.bullet"
        case .favorites: return "star.fill"
        case .category(let category): return category.icon
        }
    }

    var color: Color {
        switch self {
        case .all: return DesignSystem.Colors.accent
        case .favorites: return .orange
        case .category(let category): return category.color
        }
    }
}

private struct QuoteSharePayload: Identifiable {
    let id = UUID()
    let items: [Any]
}

private struct QuoteListSnapshot {
    let totalCount: Int
    let favoritesCount: Int
    let categoryCounts: [QuoteCategory: Int]
    let filteredQuotes: [Quote]
}

private func formattedQuoteText(for quote: Quote) -> String {
    let text = (quote.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let author = (quote.author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return author.isEmpty ? "“\(text)”" : "“\(text)” — \(author)"
}

private func copyTextToClipboard(_ string: String) {
    #if canImport(UIKit)
    UIPasteboard.general.string = string
    #elseif canImport(AppKit)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(string, forType: .string)
    #endif
}

@MainActor
private func deleteQuoteSafely(_ quote: Quote, in viewContext: NSManagedObjectContext) -> Bool {
    guard !quote.isDeleted, quote.managedObjectContext === viewContext else { return false }

    let previousUndoManager = viewContext.undoManager
    let scopedUndoManager = previousUndoManager ?? UndoManager()
    if previousUndoManager == nil {
        viewContext.undoManager = scopedUndoManager
    }

    scopedUndoManager.beginUndoGrouping()
    viewContext.delete(quote)
    scopedUndoManager.endUndoGrouping()

    let saved = viewContext.inkSlateSave(module: "Quotes")
    if !saved {
        scopedUndoManager.undoNestedGroup()
    }
    if previousUndoManager == nil {
        viewContext.undoManager = nil
    }
    return saved
}

@MainActor
private func toggleFavoriteSafely(_ quote: Quote, in viewContext: NSManagedObjectContext) {
    guard !quote.isDeleted, quote.managedObjectContext === viewContext else { return }

    let oldFavorite = quote.isFavorite
    let oldModifiedDate = quote.modifiedDate

    withAnimation(.easeInOut(duration: 0.2)) {
        quote.isFavorite.toggle()
        quote.modifiedDate = Date()
    }

    if viewContext.inkSlateSave(module: "Quotes") {
        lightHaptic()
    } else {
        quote.isFavorite = oldFavorite
        quote.modifiedDate = oldModifiedDate
    }
}

// MARK: - Modern Quotes Main View

struct ModernQuotesMainView: View {
    @Environment(\.managedObjectContext) private var viewContext

    @FetchRequest private var allQuotes: FetchedResults<Quote>

    @StateObject private var searchDebouncer = SearchDebouncer(delay: 0.25)
    @State private var selectedFilter: QuoteFilter = .all
    @State private var showingAddQuote = false

    // Hoisted sheet & alert presentation state (avoids attaching 4 modals per card row).
    @State private var editingQuote: Quote?
    @State private var detailQuote: Quote?
    @State private var sharePayload: QuoteSharePayload?
    @State private var quotePendingDelete: Quote?

    init() {
        let request = NSFetchRequest<Quote>(entityName: "Quote")
        request.sortDescriptors = [NSSortDescriptor(keyPath: \Quote.createdDate, ascending: false)]
        request.fetchBatchSize = 50
        _allQuotes = FetchRequest(fetchRequest: request, animation: .default)
    }

    /// Computes total count, favorites count, category counts, and filtered results in a single O(N) pass.
    private func buildSnapshot() -> QuoteListSnapshot {
        let query = searchDebouncer.debouncedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasQuery = !query.isEmpty

        var totalCount = 0
        var favoritesCount = 0
        var categoryCounts: [QuoteCategory: Int] = [:]
        categoryCounts.reserveCapacity(QuoteCategory.allCases.count)
        var filtered: [Quote] = []

        for quote in allQuotes where !quote.isDeleted {
            totalCount += 1
            if quote.isFavorite {
                favoritesCount += 1
            }

            let resolvedCategory = QuoteCategory(normalized: quote.category)
            if let resolvedCategory {
                categoryCounts[resolvedCategory, default: 0] += 1
            }

            let matchesFilter: Bool
            switch selectedFilter {
            case .all:
                matchesFilter = true
            case .favorites:
                matchesFilter = quote.isFavorite
            case .category(let target):
                matchesFilter = resolvedCategory == target
            }

            guard matchesFilter else { continue }

            if hasQuery {
                let matchesText = quote.text?.localizedCaseInsensitiveContains(query) ?? false
                let matchesAuthor = quote.author?.localizedCaseInsensitiveContains(query) ?? false
                guard matchesText || matchesAuthor else { continue }
            }

            filtered.append(quote)
        }

        return QuoteListSnapshot(
            totalCount: totalCount,
            favoritesCount: favoritesCount,
            categoryCounts: categoryCounts,
            filteredQuotes: filtered
        )
    }

    var body: some View {
        let snapshot = buildSnapshot()
        let trimmedQuery = searchDebouncer.debouncedText.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(spacing: 0) {
            VStack(spacing: DesignSystem.Spacing.md) {
                HStack {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                        Text("Quotes")
                            .font(DesignSystem.Typography.largeTitle)
                            .fontWeight(.bold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        Text("Inspire yourself with meaningful words")
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }

                    Spacer()

                    Button(action: { showingAddQuote = true }) {
                        ZStack {
                            Circle()
                                .fill(DesignSystem.Colors.accent)
                                .frame(width: 44, height: 44)

                            Image(systemName: "plus")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(.white)
                        }
                    }
                    .buttonStyle(PlainButtonStyle())
                    .accessibilityLabel("Add quote")
                }

                HStack(spacing: DesignSystem.Spacing.sm) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(DesignSystem.Colors.textSecondary)

                    TextField("Search quotes or authors...", text: $searchDebouncer.searchText)
                        .font(DesignSystem.Typography.body)
                        .textFieldStyle(.plain)

                    if !searchDebouncer.searchText.isEmpty {
                        Button {
                            searchDebouncer.reset()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(DesignSystem.Spacing.md)
                .background(
                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                        .fill(DesignSystem.Colors.backgroundTertiary)
                )
            }
            .padding(.horizontal, DesignSystem.Spacing.lg)
            .padding(.top, DesignSystem.Spacing.lg)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignSystem.Spacing.sm) {
                    ModernQuoteFilterTab(
                        filter: .all,
                        isSelected: selectedFilter == .all,
                        quoteCount: snapshot.totalCount,
                        action: { selectedFilter = .all }
                    )

                    ModernQuoteFilterTab(
                        filter: .favorites,
                        isSelected: selectedFilter == .favorites,
                        quoteCount: snapshot.favoritesCount,
                        action: { selectedFilter = .favorites }
                    )

                    ForEach(QuoteCategory.allCases, id: \.self) { category in
                        ModernQuoteFilterTab(
                            filter: .category(category),
                            isSelected: selectedFilter == .category(category),
                            quoteCount: snapshot.categoryCounts[category] ?? 0,
                            action: { selectedFilter = .category(category) }
                        )
                    }
                }
                .padding(.horizontal, DesignSystem.Spacing.lg)
            }
            .padding(.vertical, DesignSystem.Spacing.md)

            if snapshot.filteredQuotes.isEmpty {
                ModernEmptyQuotesView(filter: selectedFilter, searchQuery: trimmedQuery)
            } else {
                ScrollView {
                    LazyVStack(spacing: DesignSystem.Spacing.md) {
                        ForEach(snapshot.filteredQuotes, id: \.objectID) { quote in
                            ModernQuoteCard(
                                quote: quote,
                                onOpenDetail: { detailQuote = quote },
                                onToggleFavorite: { toggleFavoriteSafely(quote, in: viewContext) },
                                onShare: { sharePayload = QuoteSharePayload(items: [formattedQuoteText(for: quote)]) },
                                onEdit: { editingQuote = quote },
                                onRequestDelete: { quotePendingDelete = quote }
                            )
                        }
                    }
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                    .padding(.bottom, DesignSystem.Spacing.xl)
                }
            }
        }
        .background(DesignSystem.Colors.background)
        .inkSlateSheet(isPresented: $showingAddQuote) {
            ModernAddQuoteView()
        }
        .inkSlateSheet(item: $editingQuote) { quote in
            ModernEditQuoteView(quote: quote)
        }
        .inkSlateSheet(item: $detailQuote) { quote in
            EnhancedModernQuoteDetailView(quote: quote)
        }
        .sheet(item: $sharePayload) { payload in
            PlatformShareSheet(items: payload.items)
        }
        .alert(
            "Delete Quote",
            isPresented: Binding(
                get: { quotePendingDelete != nil },
                set: { isPresented in
                    if !isPresented { quotePendingDelete = nil }
                }
            )
        ) {
            Button("Cancel", role: .cancel) {
                quotePendingDelete = nil
            }
            Button("Delete", role: .destructive) {
                if let quote = quotePendingDelete {
                    quotePendingDelete = nil
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if deleteQuoteSafely(quote, in: viewContext) {
                            lightHaptic()
                        }
                    }
                }
            }
        } message: {
            Text("Are you sure you want to delete this quote? This action cannot be undone.")
        }
    }
}

// MARK: - Modern Quote Filter Tab

struct ModernQuoteFilterTab: View {
    let filter: QuoteFilter
    let isSelected: Bool
    let quoteCount: Int
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: DesignSystem.Spacing.sm) {
                Image(systemName: filter.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(isSelected ? .white : filter.color)

                Text(filter.title)
                    .font(DesignSystem.Typography.callout)
                    .fontWeight(isSelected ? .semibold : .medium)
                    .foregroundColor(isSelected ? .white : DesignSystem.Colors.textPrimary)

                if quoteCount > 0 {
                    Text("\(quoteCount)")
                        .font(DesignSystem.Typography.caption)
                        .fontWeight(.medium)
                        .foregroundColor(isSelected ? .white : DesignSystem.Colors.textSecondary)
                        .padding(.horizontal, DesignSystem.Spacing.xs)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.xs)
                                .fill(isSelected ? Color.white.opacity(0.2) : DesignSystem.Colors.backgroundTertiary)
                        )
                }
            }
            .padding(.horizontal, DesignSystem.Spacing.md)
            .padding(.vertical, DesignSystem.Spacing.sm)
            .background(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                    .fill(isSelected ? filter.color : DesignSystem.Colors.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                            .stroke(isSelected ? filter.color.opacity(0.3) : DesignSystem.Colors.textTertiary, lineWidth: 1)
                    )
            )
            .scaleEffect(isHovered ? 1.02 : 1.0)
        }
        .buttonStyle(PlainButtonStyle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.2)) {
                isHovered = hovering
            }
        }
    }
}

// MARK: - Modern Quote Card

struct ModernQuoteCard: View {
    @ObservedObject var quote: Quote
    let onOpenDetail: () -> Void
    let onToggleFavorite: () -> Void
    let onShare: () -> Void
    let onEdit: () -> Void
    let onRequestDelete: () -> Void

    @State private var isHovered = false

    private var trimmedAuthor: String {
        (quote.author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var resolvedCategory: QuoteCategory? {
        QuoteCategory(normalized: quote.category)
    }

    private var customCategoryLabel: String? {
        guard resolvedCategory == nil else { return nil }
        let trimmed = (quote.category ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            Text("\"\(quote.text ?? "")\"")
                .font(DesignSystem.Typography.title3)
                .fontWeight(.medium)
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .multilineTextAlignment(.leading)
                .lineLimit(nil)

            HStack {
                if !trimmedAuthor.isEmpty {
                    Text("— \(trimmedAuthor)")
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.medium)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .italic()
                }

                Spacer()

                HStack(spacing: DesignSystem.Spacing.sm) {
                    Button(action: onToggleFavorite) {
                        Image(systemName: quote.isFavorite ? "star.fill" : "star")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(quote.isFavorite ? .yellow : DesignSystem.Colors.textSecondary)
                    }
                    .buttonStyle(PlainButtonStyle())
                    .accessibilityLabel(quote.isFavorite ? "Remove from favorites" : "Add to favorites")

                    Button(action: onShare) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .buttonStyle(PlainButtonStyle())
                    .accessibilityLabel("Share quote")

                    Button(action: onEdit) {
                        Image(systemName: "pencil")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .buttonStyle(PlainButtonStyle())
                    .accessibilityLabel("Edit quote")

                    Button(action: onRequestDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.red)
                    }
                    .buttonStyle(PlainButtonStyle())
                    .accessibilityLabel("Delete quote")
                }
            }

            if let category = resolvedCategory {
                HStack {
                    HStack(spacing: DesignSystem.Spacing.xs) {
                        Image(systemName: category.icon)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(category.color)

                        Text(category.displayName)
                            .font(DesignSystem.Typography.caption)
                            .fontWeight(.medium)
                            .foregroundColor(category.color)
                    }
                    .padding(.horizontal, DesignSystem.Spacing.sm)
                    .padding(.vertical, DesignSystem.Spacing.xs)
                    .background(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.sm)
                            .fill(category.color.opacity(0.1))
                    )

                    Spacer()
                }
            } else if let customCategory = customCategoryLabel {
                HStack {
                    HStack(spacing: DesignSystem.Spacing.xs) {
                        Image(systemName: "tag.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.accent)

                        Text(customCategory)
                            .font(DesignSystem.Typography.caption)
                            .fontWeight(.medium)
                            .foregroundColor(DesignSystem.Colors.accent)
                    }
                    .padding(.horizontal, DesignSystem.Spacing.sm)
                    .padding(.vertical, DesignSystem.Spacing.xs)
                    .background(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.sm)
                            .fill(DesignSystem.Colors.accent.opacity(0.1))
                    )

                    Spacer()
                }
            }
        }
        .padding(DesignSystem.Spacing.lg)
        .minimalistCard(.outlined)
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.2)) {
                isHovered = hovering
            }
        }
        .onTapGesture {
            onOpenDetail()
        }
        .contextMenu {
            Button(action: onShare) {
                Label("Share", systemImage: "square.and.arrow.up")
            }

            Button {
                copyTextToClipboard(formattedQuoteText(for: quote))
                lightHaptic()
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }

            Button(action: onToggleFavorite) {
                Label(
                    quote.isFavorite ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: quote.isFavorite ? "star.slash" : "star"
                )
            }

            Button(action: onEdit) {
                Label("Edit", systemImage: "pencil")
            }

            Divider()

            Button(role: .destructive, action: onRequestDelete) {
                Label("Delete", systemImage: "trash")
            }
        }
    }
}

// MARK: - Modern Empty Quotes View

struct ModernEmptyQuotesView: View {
    let filter: QuoteFilter
    var searchQuery: String = ""

    private var iconName: String {
        if !searchQuery.isEmpty { return "magnifyingglass" }
        return filter.icon
    }

    private var iconTint: Color {
        if !searchQuery.isEmpty { return DesignSystem.Colors.accent }
        return filter.color
    }

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.lg) {
            ZStack {
                Circle()
                    .fill(iconTint.opacity(0.1))
                    .frame(width: 80, height: 80)

                Image(systemName: iconName)
                    .font(.system(size: 32, weight: .light))
                    .foregroundColor(iconTint)
            }

            VStack(spacing: DesignSystem.Spacing.sm) {
                if !searchQuery.isEmpty {
                    Text("No matching quotes")
                        .font(DesignSystem.Typography.title2)
                        .fontWeight(.semibold)
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    Text("No quotes match \"\(searchQuery)\".")
                        .font(DesignSystem.Typography.body)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                } else {
                    switch filter {
                    case .all:
                        Text("No quotes yet")
                            .font(DesignSystem.Typography.title2)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        Text("Add your first quote to get started")
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .multilineTextAlignment(.center)
                    case .favorites:
                        Text("No favorite quotes yet")
                            .font(DesignSystem.Typography.title2)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        Text("Tap the star on any quote to save it to your favorites")
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .multilineTextAlignment(.center)
                    case .category(let category):
                        Text("No \(category.displayName.lowercased()) quotes yet")
                            .font(DesignSystem.Typography.title2)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        Text("Add your first \(category.displayName.lowercased()) quote to get started")
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(DesignSystem.Spacing.xl)
    }
}

// MARK: - Modern Add Quote View

struct ModernAddQuoteView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    @State private var quoteText = ""
    @State private var author = ""
    @State private var selectedCategory: QuoteCategory = .motivation
    @State private var isSaving = false
    @FocusState private var focusedField: Field?

    enum Field: Hashable {
        case quote
        case author
    }

    private var trimmedQuoteText: String {
        quoteText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedAuthor: String {
        author.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.xl) {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                        Text("Add New Quote")
                            .font(DesignSystem.Typography.title1)
                            .fontWeight(.bold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        Text("Share a meaningful quote that inspires you")
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(spacing: DesignSystem.Spacing.lg) {
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            Text("Quote")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            FocusableModernTaskTextField(
                                text: $quoteText,
                                placeholder: "Enter your quote here...",
                                isMultiline: true,
                                focusTag: Field.quote,
                                focusedField: $focusedField
                            )
                            .frame(minHeight: 120)
                        }

                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            Text("Author (optional)")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            FocusableModernTaskTextField(
                                text: $author,
                                placeholder: "Enter author name (optional)",
                                isMultiline: false,
                                focusTag: Field.author,
                                focusedField: $focusedField
                            )
                        }

                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            Text("Category")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            Picker("Category", selection: $selectedCategory) {
                                ForEach(QuoteCategory.allCases, id: \.self) { category in
                                    HStack {
                                        Image(systemName: category.icon)
                                        Text(category.displayName)
                                    }
                                    .tag(category)
                                }
                            }
                            .pickerStyle(.menu)
                            .padding(DesignSystem.Spacing.md)
                            .minimalistCard(.outlined)
                        }
                    }
                }
                .padding(DesignSystem.Spacing.xl)
            }
            .background(DesignSystem.Colors.background)
            .inkSlateFormContainer()
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                }

                ToolbarItem(placement: .primaryAction) {
                    Button("Save") {
                        saveQuote()
                    }
                    .fontWeight(.semibold)
                    .foregroundColor(DesignSystem.Colors.accent)
                    .disabled(trimmedQuoteText.isEmpty || isSaving)
                }
            }
            .onAppear {
                focusedField = .quote
            }
        }
    }

    private func saveQuote() {
        guard !isSaving, !trimmedQuoteText.isEmpty else { return }
        isSaving = true

        let newQuote = Quote(context: viewContext)
        newQuote.id = UUID()
        newQuote.text = trimmedQuoteText
        newQuote.author = trimmedAuthor.isEmpty ? nil : trimmedAuthor
        newQuote.category = selectedCategory.rawValue
        newQuote.createdDate = Date()
        newQuote.modifiedDate = Date()
        newQuote.isFavorite = false

        if viewContext.inkSlateSave(module: "Quotes") {
            lightHaptic()
            dismiss()
        } else {
            viewContext.delete(newQuote)
            isSaving = false
        }
    }
}

// MARK: - Modern Edit Quote View

struct ModernEditQuoteView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    @ObservedObject var quote: Quote
    @State private var quoteText: String
    @State private var author: String
    @State private var selectedCategory: EditableCategory
    @State private var isSaving = false
    @FocusState private var focusedField: Field?

    private let preservedCustomCategory: String?

    enum Field: Hashable {
        case quote
        case author
    }

    private enum EditableCategory: Hashable {
        case preset(QuoteCategory)
        case custom(String)

        var storedValue: String {
            switch self {
            case .preset(let category): return category.rawValue
            case .custom(let value): return value
            }
        }
    }

    private var trimmedQuoteText: String {
        quoteText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedAuthor: String {
        author.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isQuoteValid: Bool {
        !quote.isDeleted && quote.managedObjectContext != nil
    }

    init(quote: Quote) {
        self.quote = quote
        self._quoteText = State(initialValue: quote.text ?? "")
        self._author = State(initialValue: quote.author ?? "")

        if let normalized = QuoteCategory(normalized: quote.category) {
            self.preservedCustomCategory = nil
            self._selectedCategory = State(initialValue: .preset(normalized))
        } else if let raw = quote.category?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty {
            self.preservedCustomCategory = raw
            self._selectedCategory = State(initialValue: .custom(raw))
        } else {
            self.preservedCustomCategory = nil
            self._selectedCategory = State(initialValue: .preset(.motivation))
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.xl) {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                        Text("Edit Quote")
                            .font(DesignSystem.Typography.title1)
                            .fontWeight(.bold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        Text("Update your quote details")
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(spacing: DesignSystem.Spacing.lg) {
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            Text("Quote")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            FocusableModernTaskTextField(
                                text: $quoteText,
                                placeholder: "Enter your quote here...",
                                isMultiline: true,
                                focusTag: Field.quote,
                                focusedField: $focusedField
                            )
                            .frame(minHeight: 120)
                        }

                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            Text("Author (optional)")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            FocusableModernTaskTextField(
                                text: $author,
                                placeholder: "Enter author name (optional)",
                                isMultiline: false,
                                focusTag: Field.author,
                                focusedField: $focusedField
                            )
                        }

                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            Text("Category")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            Picker("Category", selection: $selectedCategory) {
                                if let custom = preservedCustomCategory {
                                    HStack {
                                        Image(systemName: "tag.fill")
                                        Text(custom)
                                    }
                                    .tag(EditableCategory.custom(custom))
                                }

                                ForEach(QuoteCategory.allCases, id: \.self) { category in
                                    HStack {
                                        Image(systemName: category.icon)
                                        Text(category.displayName)
                                    }
                                    .tag(EditableCategory.preset(category))
                                }
                            }
                            .pickerStyle(.menu)
                            .padding(DesignSystem.Spacing.md)
                            .minimalistCard(.outlined)
                        }
                    }
                }
                .padding(DesignSystem.Spacing.xl)
            }
            .background(DesignSystem.Colors.background)
            .inkSlateFormContainer()
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                }

                ToolbarItem(placement: .primaryAction) {
                    Button("Save") {
                        saveChanges()
                    }
                    .fontWeight(.semibold)
                    .foregroundColor(DesignSystem.Colors.accent)
                    .disabled(!isQuoteValid || trimmedQuoteText.isEmpty || isSaving)
                }
            }
            .onAppear {
                if !isQuoteValid {
                    dismiss()
                } else {
                    focusedField = .quote
                }
            }
            .onChange(of: quote.isDeleted) { _, deleted in
                if deleted {
                    dismiss()
                }
            }
        }
    }

    private func saveChanges() {
        guard !isSaving, isQuoteValid, !trimmedQuoteText.isEmpty else { return }
        isSaving = true

        let oldText = quote.text
        let oldAuthor = quote.author
        let oldCategory = quote.category
        let oldModifiedDate = quote.modifiedDate

        quote.text = trimmedQuoteText
        quote.author = trimmedAuthor.isEmpty ? nil : trimmedAuthor
        quote.category = selectedCategory.storedValue
        quote.modifiedDate = Date()

        if viewContext.inkSlateSave(module: "Quotes") {
            lightHaptic()
            dismiss()
        } else {
            quote.text = oldText
            quote.author = oldAuthor
            quote.category = oldCategory
            quote.modifiedDate = oldModifiedDate
            isSaving = false
        }
    }
}

// MARK: - Enhanced Modern Quote Detail View

struct EnhancedModernQuoteDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    @ObservedObject var quote: Quote
    @State private var showingEditSheet = false
    @State private var showingDeleteAlert = false
    @State private var didCopy = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    private var trimmedAuthor: String {
        (quote.author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var shareText: String {
        formattedQuoteText(for: quote)
    }

    private var isQuoteValid: Bool {
        !quote.isDeleted && quote.managedObjectContext != nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.xl) {
                    let resolvedCategory = QuoteCategory(normalized: quote.category)
                    let trimmedRawCategory = (quote.category ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                    HStack {
                        if let category = resolvedCategory {
                            ZStack {
                                Circle()
                                    .fill(category.color.opacity(0.1))
                                    .frame(width: 60, height: 60)

                                Image(systemName: category.icon)
                                    .font(.system(size: 28, weight: .semibold))
                                    .foregroundColor(category.color)
                            }

                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                                Text(category.displayName)
                                    .font(DesignSystem.Typography.title3)
                                    .fontWeight(.semibold)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)

                                Text("Quote Category")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                            }
                        } else {
                            ZStack {
                                Circle()
                                    .fill(DesignSystem.Colors.accent.opacity(0.1))
                                    .frame(width: 60, height: 60)

                                Image(systemName: "quote.bubble")
                                    .font(.system(size: 28, weight: .semibold))
                                    .foregroundColor(DesignSystem.Colors.accent)
                            }

                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                                Text(trimmedRawCategory.isEmpty ? "Uncategorized" : trimmedRawCategory)
                                    .font(DesignSystem.Typography.title3)
                                    .fontWeight(.semibold)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)

                                Text("Quote Category")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                            }
                        }

                        Spacer()

                        Button {
                            toggleFavoriteSafely(quote, in: viewContext)
                        } label: {
                            Image(systemName: quote.isFavorite ? "star.fill" : "star")
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundColor(quote.isFavorite ? .yellow : DesignSystem.Colors.textSecondary)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .disabled(!isQuoteValid)
                        .accessibilityLabel(quote.isFavorite ? "Remove from favorites" : "Add to favorites")
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .minimalistCard(.outlined)

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        Text("Quote")
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textSecondary)

                        Text("\"\(quote.text ?? "")\"")
                            .font(DesignSystem.Typography.title2)
                            .fontWeight(.medium)
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                            .multilineTextAlignment(.leading)
                            .lineLimit(nil)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DesignSystem.Spacing.lg)
                    .minimalistCard(.outlined)

                    if !trimmedAuthor.isEmpty {
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                            Text("Author")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.semibold)
                                .foregroundColor(DesignSystem.Colors.textSecondary)

                            HStack {
                                Image(systemName: "person.circle.fill")
                                    .font(.system(size: 24))
                                    .foregroundColor(DesignSystem.Colors.accent)

                                Text(trimmedAuthor)
                                    .font(DesignSystem.Typography.body)
                                    .fontWeight(.medium)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(DesignSystem.Spacing.lg)
                        .minimalistCard(.outlined)
                    }

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        Text("Information")
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textSecondary)

                        VStack(spacing: DesignSystem.Spacing.sm) {
                            HStack {
                                Image(systemName: "calendar")
                                    .font(.system(size: 16))
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                                    .frame(width: 24)

                                Text("Added on")
                                    .font(DesignSystem.Typography.body)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                Spacer()

                                Text(quote.createdDate ?? Date(), style: .date)
                                    .font(DesignSystem.Typography.body)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                            }

                            Divider()

                            HStack {
                                Image(systemName: "clock")
                                    .font(.system(size: 16))
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                                    .frame(width: 24)

                                Text("Time")
                                    .font(DesignSystem.Typography.body)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                Spacer()

                                Text(quote.createdDate ?? Date(), style: .time)
                                    .font(DesignSystem.Typography.body)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                            }
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .minimalistCard(.outlined)

                    VStack(spacing: DesignSystem.Spacing.sm) {
                        HStack(spacing: DesignSystem.Spacing.sm) {
                            Button {
                                copyQuote()
                            } label: {
                                HStack {
                                    Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 16, weight: .semibold))
                                    Text(didCopy ? "Copied" : "Copy")
                                        .font(DesignSystem.Typography.callout)
                                        .fontWeight(.semibold)
                                }
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, DesignSystem.Spacing.md)
                                .background(DesignSystem.Colors.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                                        .stroke(DesignSystem.Colors.border, lineWidth: 1)
                                )
                                .cornerRadius(DesignSystem.CornerRadius.md)
                            }
                            .buttonStyle(PlainButtonStyle())

                            ShareLink(item: shareText) {
                                HStack {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.system(size: 16, weight: .semibold))
                                    Text("Share")
                                        .font(DesignSystem.Typography.callout)
                                        .fontWeight(.semibold)
                                }
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, DesignSystem.Spacing.md)
                                .background(DesignSystem.Colors.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                                        .stroke(DesignSystem.Colors.border, lineWidth: 1)
                                )
                                .cornerRadius(DesignSystem.CornerRadius.md)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }

                        Button(action: { showingEditSheet = true }) {
                            HStack {
                                Image(systemName: "pencil")
                                    .font(.system(size: 16, weight: .semibold))
                                Text("Edit Quote")
                                    .font(DesignSystem.Typography.callout)
                                    .fontWeight(.semibold)
                            }
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, DesignSystem.Spacing.md)
                            .background(
                                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                                    .fill(DesignSystem.Colors.accent)
                            )
                        }
                        .buttonStyle(PlainButtonStyle())
                        .disabled(!isQuoteValid)

                        Button(action: { showingDeleteAlert = true }) {
                            HStack {
                                Image(systemName: "trash")
                                    .font(.system(size: 16, weight: .semibold))
                                Text("Delete Quote")
                                    .font(DesignSystem.Typography.callout)
                                    .fontWeight(.semibold)
                            }
                            .foregroundColor(.red)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, DesignSystem.Spacing.md)
                            .background(
                                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                                    .fill(Color.red.opacity(0.1))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                                            .stroke(Color.red.opacity(0.3), lineWidth: 1)
                                    )
                            )
                        }
                        .buttonStyle(PlainButtonStyle())
                        .disabled(!isQuoteValid)
                    }
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                }
                .padding(.horizontal, DesignSystem.Spacing.lg)
                .padding(.vertical, DesignSystem.Spacing.xl)
            }
            .background(DesignSystem.Colors.background)
            .navigationTitle("Quote Details")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .foregroundColor(DesignSystem.Colors.accent)
                }
            }
        }
        .inkSlateSheet(isPresented: $showingEditSheet) {
            ModernEditQuoteView(quote: quote)
        }
        .alert("Delete Quote", isPresented: $showingDeleteAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                deleteQuote()
            }
        } message: {
            Text("Are you sure you want to delete this quote? This action cannot be undone.")
        }
        .onChange(of: quote.isDeleted) { _, deleted in
            if deleted {
                dismiss()
            }
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }

    private func copyQuote() {
        copyTextToClipboard(shareText)
        lightHaptic()
        withAnimation(.easeInOut(duration: 0.15)) {
            didCopy = true
        }
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                didCopy = false
            }
        }
    }

    private func deleteQuote() {
        if deleteQuoteSafely(quote, in: viewContext) {
            lightHaptic()
            dismiss()
        }
    }
}
