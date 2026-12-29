import SwiftUI
import CoreData
import os

fileprivate let quotesLog = Logger(subsystem: "com.lucas.InkSlateNew", category: "Quotes")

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

// MARK: - Ultra-Modern Quotes Views

// MARK: - Modern Quotes Main View
struct ModernQuotesMainView: View {
    @Environment(\.managedObjectContext) private var viewContext
    
    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \Quote.createdDate, ascending: false)]
    ) private var allQuotes: FetchedResults<Quote>
    
    @State private var selectedCategory: QuoteCategory? = nil
    @State private var searchText = ""
    @State private var showingAddQuote = false
    
    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredQuotes: [Quote] {
        let categoryQuotes: [Quote]
        
        if let category = selectedCategory {
            categoryQuotes = allQuotes.filter { $0.category == category.rawValue }
        } else {
            categoryQuotes = Array(allQuotes)
        }
        
        let query = trimmedSearchText
        if query.isEmpty {
            return categoryQuotes
        } else {
            return categoryQuotes.filter { quote in
                (quote.text?.localizedCaseInsensitiveContains(query) ?? false) ||
                (quote.author?.localizedCaseInsensitiveContains(query) ?? false)
            }
        }
    }
    
    var body: some View {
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
                }
                
                HStack {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                    
                    TextField("Search quotes or authors...", text: $searchText)
                        .font(DesignSystem.Typography.body)
                        .textFieldStyle(.plain)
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
                    ModernQuoteCategoryTab(
                        category: nil,
                        isSelected: selectedCategory == nil,
                        quoteCount: allQuotes.count,
                        action: { selectedCategory = nil }
                    )
                    
                    ForEach(QuoteCategory.allCases, id: \.self) { category in
                        ModernQuoteCategoryTab(
                            category: category,
                            isSelected: selectedCategory == category,
                            quoteCount: allQuotes.filter { $0.category == category.rawValue }.count,
                            action: { selectedCategory = category }
                        )
                    }
                }
                .padding(.horizontal, DesignSystem.Spacing.lg)
            }
            .padding(.vertical, DesignSystem.Spacing.md)
            
            if filteredQuotes.isEmpty {
                ModernEmptyQuotesView(category: selectedCategory, searchQuery: trimmedSearchText)
            } else {
                ScrollView {
                    LazyVStack(spacing: DesignSystem.Spacing.md) {
                        ForEach(filteredQuotes, id: \.objectID) { quote in
                            ModernQuoteCard(quote: quote)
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
    }
}

// MARK: - Modern Quote Category Tab
struct ModernQuoteCategoryTab: View {
    let category: QuoteCategory?
    let isSelected: Bool
    let quoteCount: Int
    let action: () -> Void
    @State private var isHovered = false
    
    var body: some View {
        Button(action: action) {
            HStack(spacing: DesignSystem.Spacing.sm) {
                Image(systemName: category?.icon ?? "list.bullet")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(isSelected ? .white : (category?.color ?? DesignSystem.Colors.accent))
                
                Text(category?.rawValue ?? "All")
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
                    .fill(isSelected ? (category?.color ?? DesignSystem.Colors.accent) : DesignSystem.Colors.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                            .stroke(isSelected ? (category?.color ?? DesignSystem.Colors.accent).opacity(0.3) : DesignSystem.Colors.textTertiary, lineWidth: 1)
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

private struct QuoteSharePayload: Identifiable {
    let id = UUID()
    let items: [Any]
}

// MARK: - Modern Quote Card
struct ModernQuoteCard: View {
    @Environment(\.managedObjectContext) private var viewContext
    
    @ObservedObject var quote: Quote
    @State private var isHovered = false
    @State private var showingEditSheet = false
    @State private var showingDetailView = false
    @State private var showingDeleteAlert = false
    @State private var sharePayload: QuoteSharePayload?
    
    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            Text("\"\(quote.text ?? "")\"")
                .font(DesignSystem.Typography.title3)
                .fontWeight(.medium)
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .multilineTextAlignment(.leading)
                .lineLimit(nil)
            
            HStack {
                Text("— \(quote.author ?? "")")
                    .font(DesignSystem.Typography.callout)
                    .fontWeight(.medium)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                    .italic()
                
                Spacer()
                
                HStack(spacing: DesignSystem.Spacing.sm) {
                    Button(action: toggleFavorite) {
                        Image(systemName: quote.isFavorite ? "star.fill" : "star")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(quote.isFavorite ? .yellow : DesignSystem.Colors.textSecondary)
                    }
                    .buttonStyle(PlainButtonStyle())
                    
                    Button(action: shareQuote) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .buttonStyle(PlainButtonStyle())
                    
                    Button(action: { showingEditSheet = true }) {
                        Image(systemName: "pencil")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .buttonStyle(PlainButtonStyle())
                    
                    Button(action: { showingDeleteAlert = true }) {
                        Image(systemName: "trash")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.red)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }
            
            HStack {
                if let category = QuoteCategory(rawValue: quote.category ?? "") {
                    HStack(spacing: DesignSystem.Spacing.xs) {
                        Image(systemName: category.icon)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(category.color)
                        
                        Text(category.rawValue)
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
                }
                
                Spacer()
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
            showingDetailView = true
        }
        .contextMenu {
            Button(action: shareQuote) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            
            Button(action: toggleFavorite) {
                Label(quote.isFavorite ? "Remove from Favorites" : "Add to Favorites", 
                      systemImage: quote.isFavorite ? "star.slash" : "star")
            }
            
            Button(action: { showingEditSheet = true }) {
                Label("Edit", systemImage: "pencil")
            }
            
            Divider()
            
            Button(role: .destructive, action: { showingDeleteAlert = true }) {
                Label("Delete", systemImage: "trash")
            }
        }
        .inkSlateSheet(isPresented: $showingEditSheet) {
            ModernEditQuoteView(quote: quote)
        }
        .inkSlateSheet(isPresented: $showingDetailView) {
            EnhancedModernQuoteDetailView(quote: quote)
        }
        .inkSlateSheet(item: $sharePayload) { payload in
            PlatformShareSheet(items: payload.items)
        }
        .alert("Delete Quote", isPresented: $showingDeleteAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                deleteQuote()
            }
        } message: {
            Text("Are you sure you want to delete this quote? This action cannot be undone.")
        }
    }
    
    private func toggleFavorite() {
        withAnimation(.easeInOut(duration: 0.2)) {
            quote.isFavorite.toggle()
            quote.modifiedDate = Date()
        }
        if !viewContext.inkSlateSave(module: "Quotes") {
            viewContext.rollback()
        }
    }
    
    private func deleteQuote() {
        withAnimation(.easeInOut(duration: 0.2)) {
            viewContext.delete(quote)
        }
        if !viewContext.inkSlateSave(module: "Quotes") {
            viewContext.rollback()
        }
    }
    
    private func shareQuote() {
        let text = quote.text ?? ""
        let author = quote.author ?? ""
        let payload = author.isEmpty ? "“\(text)”" : "“\(text)” — \(author)"
        sharePayload = QuoteSharePayload(items: [payload])
    }
}

// MARK: - Modern Empty Quotes View
struct ModernEmptyQuotesView: View {
    let category: QuoteCategory?
    var searchQuery: String = ""
    
    var body: some View {
        VStack(spacing: DesignSystem.Spacing.lg) {
            ZStack {
                Circle()
                    .fill((searchQuery.isEmpty ? (category?.color ?? DesignSystem.Colors.accent) : DesignSystem.Colors.accent).opacity(0.1))
                    .frame(width: 80, height: 80)
                
                Image(systemName: searchQuery.isEmpty ? (category?.icon ?? "list.bullet") : "magnifyingglass")
                    .font(.system(size: 32, weight: .light))
                    .foregroundColor(searchQuery.isEmpty ? (category?.color ?? DesignSystem.Colors.accent) : DesignSystem.Colors.accent)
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
                } else if let category = category {
                    Text("No \(category.rawValue.lowercased()) quotes yet")
                        .font(DesignSystem.Typography.title2)
                        .fontWeight(.semibold)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                    
                    Text("Add your first \(category.rawValue.lowercased()) quote to get started")
                        .font(DesignSystem.Typography.body)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                } else {
                    Text("No quotes yet")
                        .font(DesignSystem.Typography.title2)
                        .fontWeight(.semibold)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                    
                    Text("Add your first quote to get started")
                        .font(DesignSystem.Typography.body)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .multilineTextAlignment(.center)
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
                            
                            ModernTaskTextField(
                                text: $quoteText,
                                placeholder: "Enter your quote here...",
                                isFocused: .constant(false),
                                isMultiline: true
                            )
                            .frame(minHeight: 120)
                        }
                        
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            Text("Author")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                            
                            ModernTaskTextField(
                                text: $author,
                                placeholder: "Enter author name",
                                isFocused: .constant(false),
                                isMultiline: false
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
                                        Text(category.rawValue)
                                    }.tag(category)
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
                    .disabled(trimmedQuoteText.isEmpty || trimmedAuthor.isEmpty)
                }
            }
        }
    }
    
    private func saveQuote() {
        guard !trimmedQuoteText.isEmpty && !trimmedAuthor.isEmpty else { return }

        let newQuote = Quote(context: viewContext)
        newQuote.id = UUID()
        newQuote.text = trimmedQuoteText
        newQuote.author = trimmedAuthor
        newQuote.category = selectedCategory.rawValue
        newQuote.createdDate = Date()
        newQuote.modifiedDate = Date()
        newQuote.isFavorite = false
        
        if viewContext.inkSlateSave(module: "Quotes", retry: { saveQuote() }) {
            dismiss()
        } else {
            viewContext.rollback()
        }
    }
}

// MARK: - Modern Edit Quote View
struct ModernEditQuoteView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext
    
    let quote: Quote
    @State private var quoteText: String
    @State private var author: String
    @State private var selectedCategory: QuoteCategory

    private var trimmedQuoteText: String {
        quoteText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedAuthor: String {
        author.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    init(quote: Quote) {
        self.quote = quote
        self._quoteText = State(initialValue: quote.text ?? "")
        self._author = State(initialValue: quote.author ?? "")
        self._selectedCategory = State(initialValue: QuoteCategory(rawValue: quote.category ?? "") ?? .motivation)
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
                            
                            ModernTaskTextField(
                                text: $quoteText,
                                placeholder: "Enter your quote here...",
                                isFocused: .constant(false),
                                isMultiline: true
                            )
                            .frame(minHeight: 120)
                        }
                        
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            Text("Author")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                            
                            ModernTaskTextField(
                                text: $author,
                                placeholder: "Enter author name",
                                isFocused: .constant(false),
                                isMultiline: false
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
                                        Text(category.rawValue)
                                    }.tag(category)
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
                    .disabled(trimmedQuoteText.isEmpty || trimmedAuthor.isEmpty)
                }
            }
        }
    }
    
    private func saveChanges() {
        guard !trimmedQuoteText.isEmpty && !trimmedAuthor.isEmpty else { return }

        quote.text = trimmedQuoteText
        quote.author = trimmedAuthor
        quote.category = selectedCategory.rawValue
        quote.modifiedDate = Date()
        
        if viewContext.inkSlateSave(module: "Quotes", retry: { saveChanges() }) {
            dismiss()
        } else {
            viewContext.rollback()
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
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.xl) {
                    let resolvedCategory = QuoteCategory(rawValue: quote.category ?? "")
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
                                Text(category.rawValue)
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
                                Text((quote.category ?? "").isEmpty ? "Uncategorized" : (quote.category ?? "Uncategorized"))
                                    .font(DesignSystem.Typography.title3)
                                    .fontWeight(.semibold)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                                
                                Text("Quote Category")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                            }
                        }
                        
                        Spacer()
                        
                        Button(action: toggleFavorite) {
                            Image(systemName: quote.isFavorite ? "star.fill" : "star")
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundColor(quote.isFavorite ? .yellow : DesignSystem.Colors.textSecondary)
                        }
                        .buttonStyle(PlainButtonStyle())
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
                    .padding(DesignSystem.Spacing.lg)
                    .minimalistCard(.outlined)
                    
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        Text("Author")
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                        
                        HStack {
                            Image(systemName: "person.circle.fill")
                                .font(.system(size: 24))
                                .foregroundColor(DesignSystem.Colors.accent)
                            
                            Text(quote.author ?? "")
                                .font(DesignSystem.Typography.body)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .minimalistCard(.outlined)
                    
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
    }
    
    private func toggleFavorite() {
        withAnimation(.easeInOut(duration: 0.2)) {
            quote.isFavorite.toggle()
            quote.modifiedDate = Date()
        }
        if !viewContext.inkSlateSave(module: "Quotes") {
            viewContext.rollback()
        }
    }
    
    private func deleteQuote() {
        viewContext.delete(quote)
        if viewContext.inkSlateSave(module: "Quotes") {
            dismiss()
        } else {
            viewContext.rollback()
        }
    }
}