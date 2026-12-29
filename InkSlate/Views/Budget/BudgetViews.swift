import SwiftUI
import CoreData
import Foundation

// MARK: - Slim Budget Progress Bar

struct BudgetProgressBar: View {
    let spentCents: Int64
    let budgetCents: Int64
    var height: CGFloat = 4

    private var status: BalanceStatus {
        BalanceStatus.evaluate(spentCents: spentCents, budgetCents: budgetCents)
    }

    private var ratio: Double {
        if budgetCents <= 0 {
            return spentCents > 0 ? 1.0 : 0.0
        }
        return min(max(Double(spentCents) / Double(budgetCents), 0.0), 1.0)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(DesignSystem.Colors.border.opacity(0.45))

                if ratio > 0 {
                    Capsule()
                        .fill(status.color)
                        .frame(width: max(height, proxy.size.width * ratio))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: ratio)
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - Budget Main View

struct BudgetMainView: View {
    @Environment(\.managedObjectContext) private var viewContext

    @FetchRequest private var categories: FetchedResults<BudgetCategory>
    @FetchRequest private var incomeItems: FetchedResults<BudgetItem>

    private let budgetManager = BudgetManager.shared

    @State private var selectedPeriod: BudgetPeriod = .current
    @State private var lastKnownCurrentPeriod: BudgetPeriod = .current

    @State private var selectedItem: BudgetItem?
    @State private var addItemSubcategory: BudgetSubcategory?
    @State private var showingCreateCategory = false
    @State private var showingCategoryManagement = false
    @State private var showingIncomeInput = false
    @State private var showingCircleGraph = false
    @State private var showingRemindersSheet = false
    @State private var hasActiveBudgetReminders = false
    @State private var showingResetAlert = false
    @State private var showingErrorAlert = false
    @State private var errorMessage = ""

    @State private var collapsedCategoryObjectIDs: Set<NSManagedObjectID> = []
    @State private var sortedSubcategoriesByCategoryObjectID: [NSManagedObjectID: [BudgetSubcategory]] = [:]
    @State private var cloudKitRebuildTask: Task<Void, Never>?

    @State private var subcategoryManagementCategory: BudgetCategory?
    @State private var addSubcategoryCategory: BudgetCategory?
    @State private var editCategorySheet: BudgetCategory?

    @State private var categoryToDelete: BudgetCategory?
    @State private var deleteCategorySubCount: Int = 0
    @State private var deleteCategoryExpenseCount: Int = 0
    @State private var deleteCategoryCanReassign: Bool = false
    @State private var showingDeleteCategoryConfirmation = false
    @State private var reassignDeleteTarget: BudgetDeleteReassignTarget?

    init() {
        let categoryRequest: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        categoryRequest.sortDescriptors = [
            NSSortDescriptor(keyPath: \BudgetCategory.sortOrder, ascending: true),
            NSSortDescriptor(keyPath: \BudgetCategory.name, ascending: true)
        ]
        categoryRequest.fetchBatchSize = 50
        _categories = FetchRequest(fetchRequest: categoryRequest)

        let incomeRequest: NSFetchRequest<BudgetItem> = BudgetItem.fetchRequest()
        incomeRequest.sortDescriptors = [
            NSSortDescriptor(keyPath: \BudgetItem.modifiedDate, ascending: false),
            NSSortDescriptor(keyPath: \BudgetItem.date, ascending: false)
        ]
        incomeRequest.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
            NSPredicate(format: "isIncome == YES"),
            NSPredicate(format: "name == %@ AND subcategory == nil", "Monthly Income")
        ])
        incomeRequest.fetchBatchSize = 50
        _incomeItems = FetchRequest(fetchRequest: incomeRequest)
    }

    private var monthlyIncomeCents: Int64 {
        BudgetMoney.nonNegativeCents(from: incomeItems.first?.amount ?? 0.0)
    }

    private var allVisibleSubcategories: [BudgetSubcategory] {
        categories.flatMap { sortedSubcategoriesByCategoryObjectID[$0.objectID] ?? [] }
    }

    var body: some View {
        ZStack {
            DesignSystem.Colors.background.ignoresSafeArea()

            VStack(spacing: 0) {
                budgetHeader
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                    .padding(.top, DesignSystem.Spacing.sm)
                    .padding(.bottom, DesignSystem.Spacing.md)

                if categories.isEmpty {
                    emptyStateView
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                    Spacer(minLength: 0)
                } else if showingCircleGraph {
                    BudgetCircleGraphView(
                        categories: Array(categories),
                        subcategoriesByCategoryID: sortedSubcategoriesByCategoryObjectID,
                        monthlyIncomeCents: monthlyIncomeCents,
                        period: selectedPeriod,
                        budgetManager: budgetManager,
                        liveBudgetStore: BudgetLiveBudgetStore.shared,
                        onTapIncome: { showingIncomeInput = true },
                        onAddItem: { addItemSubcategory = $0 }
                    )
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.94).combined(with: .opacity),
                        removal: .scale(scale: 0.96).combined(with: .opacity)
                    ))
                } else {
                    budgetContent
                        .transition(.opacity)
                }
            }
        }
        .onAppear {
            if categories.isEmpty {
                _ = budgetManager.seedDefaultBudgetIfEmpty(with: viewContext)
            }
            rebuildSubcategoryCache()
            hasActiveBudgetReminders = !InkSlateNotificationService.shared.loadBudgetReminders().isEmpty
            budgetManager.runSessionMaintenanceIfNeeded {
                rebuildSubcategoryCache()
            }
        }
        .onDisappear {
            cloudKitRebuildTask?.cancel()
            cloudKitRebuildTask = nil
        }
        .onChange(of: categories.count) { _, _ in
            rebuildSubcategoryCache()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave, object: viewContext)) { notification in
            if BudgetManager.saveNotificationAffectsBudgetStructure(notification) {
                rebuildSubcategoryCache()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cloudKitDataRefreshed)) { _ in
            scheduleCloudKitCacheRebuild()
        }
        .onReceive(budgetManager.$dayOrTimeZoneRevision) { _ in
            let nowPeriod = BudgetPeriod.current
            if selectedPeriod == lastKnownCurrentPeriod && nowPeriod != lastKnownCurrentPeriod {
                selectedPeriod = nowPeriod
            }
            lastKnownCurrentPeriod = nowPeriod
        }
        .navigationBarHiddenIfPossible(true)
        .keyboardDismissToolbar()
        .inkSlateSheet(item: $addItemSubcategory) { subcategory in
            BudgetItemDetailView(
                subcategory: subcategory,
                defaultDate: selectedPeriod.defaultExpenseDate(),
                budgetManager: budgetManager
            )
        }
        .inkSlateSheet(item: $selectedItem) { item in
            BudgetItemDetailView(item: item, budgetManager: budgetManager)
        }
        .inkSlateSheet(isPresented: $showingCreateCategory) {
            CreateCategoryView(budgetManager: budgetManager, viewContext: viewContext)
                .inkSlateSheetDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .inkSlateSheet(isPresented: $showingCategoryManagement) {
            CategoryManagementView(budgetManager: budgetManager, viewContext: viewContext)
                .inkSlateSheetDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .inkSlateSheet(isPresented: $showingIncomeInput) {
            MonthlyIncomeInputView(
                initialIncomeCents: monthlyIncomeCents,
                onSave: { saveMonthlyIncome(cents: $0) }
            )
        }
        .inkSlateSheet(isPresented: $showingRemindersSheet) {
            BudgetRemindersSheetView {
                hasActiveBudgetReminders = !InkSlateNotificationService.shared.loadBudgetReminders().isEmpty
            }
            .inkSlateSheetDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .inkSlateSheet(item: $subcategoryManagementCategory) { category in
            SubcategoryManagementView(category: category)
                .inkSlateSheetDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .inkSlateSheet(item: $addSubcategoryCategory) { category in
            AddSubcategoryView(category: category)
                .inkSlateSheetDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .inkSlateSheet(item: $editCategorySheet) { category in
            EditCategoryView(category: category, budgetManager: budgetManager)
                .inkSlateSheetDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .inkSlateSheet(item: $reassignDeleteTarget) { target in
            BudgetReassignAndDeleteSheet(target: target, budgetManager: budgetManager)
                .inkSlateSheetDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .alert("Delete Category", isPresented: $showingDeleteCategoryConfirmation) {
            Button("Cancel", role: .cancel) {
                categoryToDelete = nil
            }
            if deleteCategoryExpenseCount > 0 && deleteCategoryCanReassign,
               let category = categoryToDelete {
                Button("Move Expenses & Delete...") {
                    reassignDeleteTarget = .category(category)
                    categoryToDelete = nil
                }
            }
            Button("Delete All", role: .destructive) {
                if let category = categoryToDelete {
                    if !budgetManager.deleteCategory(category, with: viewContext) {
                        showError("Failed to delete category.")
                    }
                }
                categoryToDelete = nil
            }
        } message: {
            if let category = categoryToDelete {
                Text(deleteCategoryAlertMessage(for: category))
            }
        }
        .alert("Reset Budget Data", isPresented: $showingResetAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Reset", role: .destructive) {
                if budgetManager.clearAllBudgetData(with: viewContext) {
                    _ = budgetManager.seedDefaultBudgetIfEmpty(with: viewContext, force: true)
                    rebuildSubcategoryCache()
                } else {
                    showError("Failed to reset budget data.")
                }
            }
        } message: {
            Text("This will permanently delete all budget categories, subcategories, and items, then restore the default categories. This action cannot be undone.")
        }
        .alert("Error", isPresented: $showingErrorAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(errorMessage)
        }
    }

    // MARK: - Header & Month Switcher

    private var budgetHeader: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            HStack(alignment: .center) {
                Text("Budget")
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .foregroundStyle(DesignSystem.Colors.textPrimary)

                Spacer()

                HStack(spacing: DesignSystem.Spacing.xs) {
                    Button {
                        lightHaptic()
                        showingRemindersSheet = true
                    } label: {
                        Image(systemName: hasActiveBudgetReminders ? "bell.badge.fill" : "bell")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(hasActiveBudgetReminders ? DesignSystem.Colors.accent : DesignSystem.Colors.textPrimary)
                            .frame(width: 36, height: 36)
                            .background(DesignSystem.Colors.surface)
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(DesignSystem.Colors.border.opacity(0.8), lineWidth: 0.5))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Budget Reminders")

                    Button {
                        lightHaptic()
                        BudgetLiveBudgetStore.shared.flushAllDrafts(in: viewContext)
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                            showingCircleGraph.toggle()
                        }
                    } label: {
                        Image(systemName: showingCircleGraph ? "list.bullet.rectangle.portrait" : "chart.pie.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(showingCircleGraph ? DesignSystem.Colors.textInverse : DesignSystem.Colors.accent)
                            .frame(width: 36, height: 36)
                            .background(showingCircleGraph ? DesignSystem.Colors.accent : DesignSystem.Colors.surface)
                            .clipShape(Circle())
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        showingCircleGraph ? DesignSystem.Colors.accent : DesignSystem.Colors.border.opacity(0.8),
                                        lineWidth: 0.5
                                    )
                            )
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showingCircleGraph ? "Show Budget List" : "Show Circle Graph")

                    Button {
                        lightHaptic()
                        showingCreateCategory = true
                    } label: {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(DesignSystem.Colors.textPrimary)
                            .frame(width: 36, height: 36)
                            .background(DesignSystem.Colors.surface)
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(DesignSystem.Colors.border.opacity(0.8), lineWidth: 0.5))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New Category")

                    Button {
                        lightHaptic()
                        showingCategoryManagement = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(DesignSystem.Colors.textPrimary)
                            .frame(width: 36, height: 36)
                            .background(DesignSystem.Colors.surface)
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(DesignSystem.Colors.border.opacity(0.8), lineWidth: 0.5))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Manage Categories and Subcategories")

                    Menu {
                        Button(role: .destructive) {
                            showingResetAlert = true
                        } label: {
                            Label("Reset Budget Data", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(DesignSystem.Colors.textPrimary)
                            .frame(width: 36, height: 36)
                            .background(DesignSystem.Colors.surface)
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(DesignSystem.Colors.border.opacity(0.8), lineWidth: 0.5))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("More Budget Options")
                }
            }

            monthSwitcherBar
        }
    }

    private var monthSwitcherBar: some View {
        HStack(spacing: DesignSystem.Spacing.sm) {
            Button {
                lightHaptic()
                selectedPeriod = selectedPeriod.addingMonths(-1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(DesignSystem.Colors.textPrimary)
                    .frame(width: 34, height: 34)
                    .background(DesignSystem.Colors.surface)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(DesignSystem.Colors.border.opacity(0.8), lineWidth: 0.5))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Previous month")

            Text(BudgetDateFormatting.monthYearString(for: selectedPeriod))
                .font(DesignSystem.Typography.callout)
                .fontWeight(.semibold)
                .foregroundStyle(DesignSystem.Colors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(minWidth: 120, alignment: .center)

            Button {
                lightHaptic()
                selectedPeriod = selectedPeriod.addingMonths(1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(DesignSystem.Colors.textPrimary)
                    .frame(width: 34, height: 34)
                    .background(DesignSystem.Colors.surface)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(DesignSystem.Colors.border.opacity(0.8), lineWidth: 0.5))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next month")

            Spacer()

            if !selectedPeriod.isCurrentMonth {
                Button {
                    lightHaptic()
                    selectedPeriod = .current
                } label: {
                    Text("Today")
                        .font(DesignSystem.Typography.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(DesignSystem.Colors.accent)
                        .padding(.horizontal, DesignSystem.Spacing.md)
                        .padding(.vertical, DesignSystem.Spacing.xs)
                        .background(DesignSystem.Colors.accent.opacity(0.12))
                        .clipShape(Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Jump to current month")
            }
        }
    }

    // MARK: - Main Content

    private var budgetContent: some View {
        ScrollView {
            LazyVStack(spacing: DesignSystem.Spacing.lg) {
                BudgetHeroSummaryContainer(
                    monthlyIncomeCents: monthlyIncomeCents,
                    subcategories: allVisibleSubcategories,
                    period: selectedPeriod,
                    budgetManager: budgetManager,
                    liveBudgetStore: BudgetLiveBudgetStore.shared,
                    onTapIncome: { showingIncomeInput = true }
                )

                HStack {
                    Text("Categories")
                        .font(DesignSystem.Typography.title3)
                        .fontWeight(.semibold)
                        .foregroundStyle(DesignSystem.Colors.textPrimary)

                    Spacer()

                    Button {
                        showingCategoryManagement = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "slider.horizontal.3")
                            Text("Manage")
                        }
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.semibold)
                        .foregroundStyle(DesignSystem.Colors.accent)
                        .padding(.horizontal, DesignSystem.Spacing.md)
                        .padding(.vertical, DesignSystem.Spacing.sm)
                        .background(DesignSystem.Colors.surface)
                        .cornerRadius(DesignSystem.CornerRadius.md)
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
                        )
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Manage Categories")
                }

                ForEach(categories, id: \.objectID) { category in
                    BudgetCategoryAccordionCard(
                        category: category,
                        period: selectedPeriod,
                        budgetManager: budgetManager,
                        liveBudgetStore: BudgetLiveBudgetStore.shared,
                        isCollapsed: collapsedCategoryObjectIDs.contains(category.objectID),
                        subcategories: subcategoriesForCategory(category),
                        onToggleCollapsed: {
                            if collapsedCategoryObjectIDs.contains(category.objectID) {
                                collapsedCategoryObjectIDs.remove(category.objectID)
                            } else {
                                collapsedCategoryObjectIDs.insert(category.objectID)
                            }
                        },
                        onAddItem: { sub in
                            addItemSubcategory = sub
                        },
                        onSelectItem: { item in
                            selectedItem = item
                        },
                        onDeleteItem: { item in
                            if !budgetManager.deleteBudgetItem(item, with: viewContext) {
                                showError("Failed to delete expense.")
                            }
                        },
                        onAddSubcategory: {
                            addSubcategoryCategory = category
                        },
                        onManageSubcategories: {
                            subcategoryManagementCategory = category
                        },
                        onEditCategory: {
                            editCategorySheet = category
                        },
                        onDeleteCategory: {
                            prepareDeleteCategory(category)
                        }
                    )
                }
            }
            .padding(.horizontal, DesignSystem.Spacing.lg)
            .padding(.bottom, DesignSystem.Spacing.xxl)
        }
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
    }

    private var emptyStateView: some View {
        VStack(spacing: DesignSystem.Spacing.xl) {
            Image(systemName: "chart.pie.fill")
                .font(.system(size: 60))
                .foregroundColor(DesignSystem.Colors.textTertiary)

            Text("No Budget Categories")
                .font(DesignSystem.Typography.title2)
                .fontWeight(.medium)
                .foregroundColor(DesignSystem.Colors.textSecondary)

            Text("Create a category to start tracking your monthly budget, or restore the default categories.")
                .font(DesignSystem.Typography.body)
                .foregroundColor(DesignSystem.Colors.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, DesignSystem.Spacing.xl)

            HStack(spacing: DesignSystem.Spacing.md) {
                Button {
                    lightHaptic()
                    showingCreateCategory = true
                } label: {
                    Text("New Category")
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.semibold)
                        .foregroundStyle(DesignSystem.Colors.textInverse)
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                        .padding(.vertical, DesignSystem.Spacing.md)
                        .background(DesignSystem.Colors.accent)
                        .cornerRadius(DesignSystem.CornerRadius.md)
                }
                .buttonStyle(.plain)

                Button {
                    lightHaptic()
                    if budgetManager.seedDefaultBudgetIfEmpty(with: viewContext, force: true) {
                        rebuildSubcategoryCache()
                    }
                } label: {
                    Text("Restore Defaults")
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.semibold)
                        .foregroundStyle(DesignSystem.Colors.accent)
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                        .padding(.vertical, DesignSystem.Spacing.md)
                        .background(DesignSystem.Colors.surface)
                        .cornerRadius(DesignSystem.CornerRadius.md)
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(DesignSystem.Spacing.xxl)
    }

    // MARK: - Actions & Cache Helpers

    private func prepareDeleteCategory(_ category: BudgetCategory) {
        categoryToDelete = category
        deleteCategorySubCount = budgetManager.subcategoryCount(for: category, in: viewContext)
        deleteCategoryExpenseCount = budgetManager.expenseItemCount(for: category, in: viewContext)
        deleteCategoryCanReassign = deleteCategoryExpenseCount > 0 &&
            budgetManager.hasAlternativeSubcategory(excluding: .category(category), in: viewContext)
        showingDeleteCategoryConfirmation = true
    }

    private func deleteCategoryAlertMessage(for category: BudgetCategory) -> String {
        let name = category.displayName
        if deleteCategorySubCount > 0 || deleteCategoryExpenseCount > 0 {
            let subLabel = deleteCategorySubCount == 1 ? "subcategory" : "subcategories"
            let expLabel = deleteCategoryExpenseCount == 1 ? "expense" : "expenses"
            return "Deleting '\(name)' will permanently delete \(deleteCategorySubCount) \(subLabel) and \(deleteCategoryExpenseCount) \(expLabel). This action cannot be undone."
        }
        return "Are you sure you want to delete '\(name)'? This action cannot be undone."
    }

    private func saveMonthlyIncome(cents: Int64) {
        guard cents >= 0 && cents <= BudgetMoney.maxCents else {
            showError("Please enter a valid non-negative income amount.")
            return
        }
        if !budgetManager.saveMonthlyIncome(
            amountCents: cents,
            existingIncomeItems: Array(incomeItems),
            with: viewContext
        ) {
            showError("Failed to save monthly income.")
        }
    }

    private func showError(_ message: String) {
        errorMessage = message
        showingErrorAlert = true
    }

    private func subcategoriesForCategory(_ category: BudgetCategory) -> [BudgetSubcategory] {
        sortedSubcategoriesByCategoryObjectID[category.objectID] ?? []
    }

    /// Debounces CloudKit import bursts so live edits aren't interrupted by repeated full cache rebuilds.
    private func scheduleCloudKitCacheRebuild() {
        cloudKitRebuildTask?.cancel()
        cloudKitRebuildTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            budgetManager.deduplicateBudgetCategories(with: viewContext)
            rebuildSubcategoryCache()
        }
    }

    /// Fetches subcategories directly with `fetchBatchSize = 50` so first-launch seeding never races
    /// against stale `FetchedResults`.
    private func rebuildSubcategoryCache() {
        let request: NSFetchRequest<BudgetSubcategory> = BudgetSubcategory.fetchRequest()
        request.predicate = NSPredicate(format: "category != nil")
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \BudgetSubcategory.sortOrder, ascending: true),
            NSSortDescriptor(keyPath: \BudgetSubcategory.name, ascending: true)
        ]
        request.fetchBatchSize = 50

        let fetched = (try? viewContext.fetch(request)) ?? []
        var next: [NSManagedObjectID: [BudgetSubcategory]] = [:]
        for sub in fetched where !sub.isDeleted {
            guard let catID = sub.category?.objectID else { continue }
            next[catID, default: []].append(sub)
        }
        sortedSubcategoriesByCategoryObjectID = next
    }
}

// MARK: - Hero Summary Container (Isolates Live Budget & Spent Observation)

private struct BudgetHeroSummaryContainer: View {
    let monthlyIncomeCents: Int64
    let subcategories: [BudgetSubcategory]
    let period: BudgetPeriod
    @ObservedObject var budgetManager: BudgetManager
    @ObservedObject var liveBudgetStore: BudgetLiveBudgetStore
    let onTapIncome: () -> Void

    private var totalBudgetCents: Int64 {
        liveBudgetStore.totalBudgetCents(for: subcategories)
    }

    private var totalSpentCents: Int64 {
        _ = budgetManager.cacheRevision
        return budgetManager.totalSpentCents(for: subcategories, in: period)
    }

    var body: some View {
        BudgetHeroSummaryView(
            period: period,
            monthlyIncomeCents: monthlyIncomeCents,
            totalBudgetCents: totalBudgetCents,
            totalSpentCents: totalSpentCents,
            onTapIncome: onTapIncome
        )
    }
}

// MARK: - Hero Summary View

struct BudgetHeroSummaryView: View {
    let period: BudgetPeriod
    let monthlyIncomeCents: Int64
    let totalBudgetCents: Int64
    let totalSpentCents: Int64
    let onTapIncome: () -> Void

    private var budgetRemainingCents: Int64 {
        monthlyIncomeCents - totalBudgetCents
    }

    private var budgetAllocationStatus: BalanceStatus {
        BalanceStatus.evaluate(spentCents: totalBudgetCents, budgetCents: monthlyIncomeCents)
    }

    private var budgetRemainingPercent: Int {
        guard monthlyIncomeCents > 0 else { return 0 }
        let raw = (Double(budgetRemainingCents) / Double(monthlyIncomeCents)) * 100.0
        return Int(min(max(raw, 0.0), 100.0).rounded())
    }

    private var budgetUsedPercent: Int {
        guard monthlyIncomeCents > 0 else { return totalBudgetCents > 0 ? 100 : 0 }
        let raw = (Double(totalBudgetCents) / Double(monthlyIncomeCents)) * 100.0
        return Int(max(raw, 0.0).rounded())
    }

    private var budgetBarLeftLabel: String {
        if monthlyIncomeCents <= 0 {
            return "\(BudgetMoney.formatCurrency(cents: totalBudgetCents)) budgeted"
        }
        if budgetRemainingCents < 0 {
            return "\(BudgetMoney.formatCurrency(cents: budgetRemainingCents)) left of \(BudgetMoney.formatCurrency(cents: monthlyIncomeCents))"
        }
        return "\(budgetRemainingPercent)% left · \(BudgetMoney.formatCurrency(cents: budgetRemainingCents)) remaining"
    }

    private var budgetBarRightLabel: String {
        if monthlyIncomeCents <= 0 {
            return "Set income"
        }
        if budgetRemainingCents < 0 {
            return "Over budget"
        }
        return "\(budgetUsedPercent)% budgeted"
    }

    private var budgetBarRightColor: Color {
        if monthlyIncomeCents <= 0 {
            return DesignSystem.Colors.textSecondary
        }
        return budgetAllocationStatus.color
    }

    private var heroStatusColor: Color {
        if monthlyIncomeCents <= 0 {
            return totalBudgetCents > 0 ? DesignSystem.Colors.warning : DesignSystem.Colors.textSecondary
        }
        if budgetRemainingCents > 0 {
            return DesignSystem.Colors.success
        } else if budgetRemainingCents == 0 {
            return DesignSystem.Colors.accent
        } else {
            return DesignSystem.Colors.error
        }
    }

    private var heroStatusIcon: String {
        if monthlyIncomeCents <= 0 {
            return "banknote"
        }
        if budgetRemainingCents > 0 {
            return "checkmark.circle.fill"
        } else if budgetRemainingCents == 0 {
            return "equal.circle.fill"
        } else {
            return "exclamationmark.triangle.fill"
        }
    }

    private var heroSubtitle: String {
        if monthlyIncomeCents <= 0 {
            return "Set monthly income to track budget"
        }
        if budgetRemainingCents > 0 {
            return "Budget left"
        } else if budgetRemainingCents == 0 {
            return "Fully budgeted"
        } else {
            return "Over budget"
        }
    }

    private var budgetedTint: Color {
        if monthlyIncomeCents > 0 && totalBudgetCents > monthlyIncomeCents {
            return DesignSystem.Colors.error
        }
        return DesignSystem.Colors.accent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            HStack(alignment: .top, spacing: DesignSystem.Spacing.md) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(period.isCurrentMonth ? "This month" : BudgetDateFormatting.monthYearString(for: period))
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)

                    Text(BudgetMoney.formatCurrency(cents: budgetRemainingCents))
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .foregroundStyle(budgetRemainingCents < 0 ? DesignSystem.Colors.error : DesignSystem.Colors.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .contentTransition(.numericText())

                    HStack(spacing: 6) {
                        Image(systemName: heroStatusIcon)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(heroStatusColor)
                        Text(heroSubtitle)
                            .font(DesignSystem.Typography.callout)
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }

                Spacer(minLength: DesignSystem.Spacing.sm)

                Button {
                    lightHaptic()
                    onTapIncome()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "pencil")
                        Text("Income")
                    }
                    .font(DesignSystem.Typography.callout)
                    .fontWeight(.semibold)
                    .foregroundStyle(DesignSystem.Colors.accent)
                    .padding(.horizontal, DesignSystem.Spacing.md)
                    .padding(.vertical, DesignSystem.Spacing.sm)
                    .background(DesignSystem.Colors.backgroundSecondary)
                    .cornerRadius(DesignSystem.CornerRadius.md)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit monthly income")
            }

            if monthlyIncomeCents > 0 || totalBudgetCents > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    BudgetProgressBar(
                        spentCents: totalBudgetCents,
                        budgetCents: monthlyIncomeCents,
                        height: 6
                    )

                    HStack {
                        Text(budgetBarLeftLabel)
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)

                        Spacer()

                        Text(budgetBarRightLabel)
                            .font(DesignSystem.Typography.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(budgetBarRightColor)
                    }
                }
            }

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: DesignSystem.Spacing.md),
                    GridItem(.flexible(), spacing: DesignSystem.Spacing.md)
                ],
                spacing: DesignSystem.Spacing.md
            ) {
                BudgetHeroMetric(
                    title: "Income",
                    value: BudgetMoney.formatCurrency(cents: monthlyIncomeCents),
                    icon: "arrow.up.circle.fill",
                    tint: DesignSystem.Colors.success
                )

                BudgetHeroMetric(
                    title: "Budgeted",
                    value: BudgetMoney.formatCurrency(cents: totalBudgetCents),
                    icon: "target",
                    tint: budgetedTint
                )
            }
        }
        .padding(DesignSystem.Spacing.lg)
        .background(DesignSystem.Colors.surface)
        .cornerRadius(DesignSystem.CornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
        )
    }
}

struct BudgetHeroMetric: View {
    let title: String
    let value: String
    let icon: String
    let tint: Color
    var valueColor: Color = DesignSystem.Colors.textPrimary

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                Spacer()
            }

            Text(title)
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(DesignSystem.Colors.textSecondary)

            Text(value)
                .font(DesignSystem.Typography.headline)
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(DesignSystem.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignSystem.Colors.backgroundSecondary.opacity(0.6))
        .cornerRadius(DesignSystem.CornerRadius.md)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Category Accordion Card

struct BudgetCategoryAccordionCard: View {
    @ObservedObject var category: BudgetCategory
    let period: BudgetPeriod
    let budgetManager: BudgetManager
    let liveBudgetStore: BudgetLiveBudgetStore
    let isCollapsed: Bool
    let subcategories: [BudgetSubcategory]

    let onToggleCollapsed: () -> Void
    let onAddItem: (BudgetSubcategory) -> Void
    let onSelectItem: (BudgetItem) -> Void
    let onDeleteItem: (BudgetItem) -> Void
    let onAddSubcategory: () -> Void
    let onManageSubcategories: () -> Void
    let onEditCategory: () -> Void
    let onDeleteCategory: () -> Void

    private var categoryTint: Color {
        Color(hex: category.color ?? "") ?? DesignSystem.Colors.accent
    }

    var body: some View {
        VStack(spacing: 0) {
            BudgetCategoryCardHeader(
                category: category,
                categoryTint: categoryTint,
                period: period,
                subcategories: subcategories,
                isCollapsed: isCollapsed,
                budgetManager: budgetManager,
                liveBudgetStore: liveBudgetStore,
                onToggleCollapsed: onToggleCollapsed,
                onAddSubcategory: onAddSubcategory,
                onManageSubcategories: onManageSubcategories,
                onEditCategory: onEditCategory,
                onDeleteCategory: onDeleteCategory
            )
            .padding(DesignSystem.Spacing.lg)

            if !isCollapsed {
                Divider()
                    .background(DesignSystem.Colors.border.opacity(0.7))

                VStack(spacing: 0) {
                    ForEach(subcategories, id: \.objectID) { sub in
                        BudgetSubcategoryInlineCardRow(
                            subcategory: sub,
                            categoryTint: categoryTint,
                            period: period,
                            budgetManager: budgetManager,
                            liveBudgetStore: liveBudgetStore,
                            onAddItem: { onAddItem(sub) },
                            onSelectItem: onSelectItem,
                            onDeleteItem: onDeleteItem
                        )
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                        .padding(.vertical, DesignSystem.Spacing.md)

                        if sub.objectID != subcategories.last?.objectID {
                            Divider()
                                .padding(.leading, 62)
                                .background(DesignSystem.Colors.border.opacity(0.6))
                        }
                    }

                    HStack(spacing: DesignSystem.Spacing.md) {
                        Button {
                            lightHaptic()
                            onAddSubcategory()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "plus.circle.fill")
                                Text("Add subcategory")
                            }
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.semibold)
                            .foregroundStyle(DesignSystem.Colors.accent)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add subcategory to \(category.displayName)")

                        Spacer()

                        Button {
                            lightHaptic()
                            onManageSubcategories()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "slider.horizontal.3")
                                Text("Manage")
                            }
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.semibold)
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Manage subcategories for \(category.displayName)")
                    }
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                    .padding(.vertical, DesignSystem.Spacing.xs)
                }
            }
        }
        .background(DesignSystem.Colors.surface)
        .cornerRadius(DesignSystem.CornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
        )
    }
}

private struct BudgetCategoryCardHeader: View {
    @ObservedObject var category: BudgetCategory
    let categoryTint: Color
    let period: BudgetPeriod
    let subcategories: [BudgetSubcategory]
    let isCollapsed: Bool
    @ObservedObject var budgetManager: BudgetManager
    @ObservedObject var liveBudgetStore: BudgetLiveBudgetStore

    let onToggleCollapsed: () -> Void
    let onAddSubcategory: () -> Void
    let onManageSubcategories: () -> Void
    let onEditCategory: () -> Void
    let onDeleteCategory: () -> Void

    private var totalBudgetCents: Int64 {
        liveBudgetStore.totalBudgetCents(for: subcategories)
    }

    private var totalSpentCents: Int64 {
        _ = budgetManager.cacheRevision
        return budgetManager.totalSpentCents(for: subcategories, in: period)
    }

    private var status: BalanceStatus {
        BalanceStatus.evaluate(spentCents: totalSpentCents, budgetCents: totalBudgetCents)
    }

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.sm) {
            HStack(spacing: DesignSystem.Spacing.md) {
                HStack(spacing: DesignSystem.Spacing.md) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(categoryTint.opacity(0.16))
                            .frame(width: 44, height: 44)

                        Image(systemName: category.icon ?? "tag")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(categoryTint)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(category.displayName)
                            .font(DesignSystem.Typography.headline)
                            .foregroundStyle(DesignSystem.Colors.textPrimary)
                            .lineLimit(1)

                        Text("\(subcategories.count) \(subcategories.count == 1 ? "subcategory" : "subcategories")")
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }

                Spacer(minLength: DesignSystem.Spacing.xs)

                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(BudgetMoney.formatCurrency(cents: totalBudgetCents))
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.semibold)
                            .foregroundStyle(DesignSystem.Colors.textPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }

                    HStack(spacing: 4) {
                        Menu {
                            Button {
                                onAddSubcategory()
                            } label: {
                                Label("Add Subcategory", systemImage: "plus")
                            }

                            Button {
                                onManageSubcategories()
                            } label: {
                                Label("Manage Subcategories", systemImage: "list.bullet")
                            }

                            Divider()

                            Button {
                                onEditCategory()
                            } label: {
                                Label("Edit Category", systemImage: "pencil")
                            }

                            Button(role: .destructive) {
                                onDeleteCategory()
                            } label: {
                                Label("Delete Category", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(DesignSystem.Colors.textTertiary)
                                .frame(width: 28, height: 28)
                                .background(DesignSystem.Colors.backgroundSecondary.opacity(0.7))
                                .clipShape(Circle())
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Options for \(category.displayName)")

                        Button {
                            onToggleCollapsed()
                            lightHaptic()
                        } label: {
                            Image(systemName: isCollapsed ? "chevron.down" : "chevron.up")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(DesignSystem.Colors.textTertiary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isCollapsed ? "Expand \(category.displayName)" : "Collapse \(category.displayName)")
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            onToggleCollapsed()
            lightHaptic()
        }
    }
}

// MARK: - Subcategory Inline Row

struct BudgetSubcategoryInlineCardRow: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.scenePhase) private var scenePhase

    @ObservedObject var subcategory: BudgetSubcategory
    let categoryTint: Color
    let period: BudgetPeriod
    @ObservedObject var budgetManager: BudgetManager
    let liveBudgetStore: BudgetLiveBudgetStore
    let onAddItem: () -> Void
    let onSelectItem: (BudgetItem) -> Void
    let onDeleteItem: (BudgetItem) -> Void

    @State private var budgetText: String
    @State private var isSyncingFromModel = false
    @FocusState private var isFocused: Bool
    @State private var budgetDebounceTask: Task<Void, Never>?
    @State private var showingExpenses = false

    init(
        subcategory: BudgetSubcategory,
        categoryTint: Color,
        period: BudgetPeriod,
        budgetManager: BudgetManager,
        liveBudgetStore: BudgetLiveBudgetStore,
        onAddItem: @escaping () -> Void,
        onSelectItem: @escaping (BudgetItem) -> Void,
        onDeleteItem: @escaping (BudgetItem) -> Void
    ) {
        self._subcategory = ObservedObject(wrappedValue: subcategory)
        self.categoryTint = categoryTint
        self.period = period
        self._budgetManager = ObservedObject(wrappedValue: budgetManager)
        self.liveBudgetStore = liveBudgetStore
        self.onAddItem = onAddItem
        self.onSelectItem = onSelectItem
        self.onDeleteItem = onDeleteItem
        self._budgetText = State(initialValue: BudgetFieldParsing.formatForField(subcategory.budgetAmount))
    }

    private var displayBudgetCents: Int64 {
        BudgetFieldParsing.displayAmountCents(text: budgetText, committed: subcategory.budgetAmount)
    }

    private var spentCents: Int64 {
        _ = budgetManager.cacheRevision
        return budgetManager.calculateTotalSpentCents(for: subcategory, in: period)
    }

    private var expenseCount: Int {
        _ = budgetManager.cacheRevision
        return budgetManager.expenseCount(for: subcategory, in: period)
    }

    private var monthlyExpenses: [BudgetItem] {
        guard showingExpenses, expenseCount > 0 else { return [] }
        return budgetManager.expenses(for: subcategory, in: period)
    }

    private var status: BalanceStatus {
        BalanceStatus.evaluate(spentCents: spentCents, budgetCents: displayBudgetCents)
    }

    private var subcategoryIconName: String {
        if let icon = subcategory.icon, !icon.isEmpty {
            return icon
        }
        return "tag"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            HStack(spacing: DesignSystem.Spacing.sm) {
                ZStack(alignment: .bottomTrailing) {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(categoryTint.opacity(0.14))
                        .frame(width: 32, height: 32)
                        .overlay {
                            Image(systemName: subcategoryIconName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(categoryTint)
                        }

                    Circle()
                        .fill(status.color)
                        .frame(width: 9, height: 9)
                        .overlay(
                            Circle()
                                .stroke(DesignSystem.Colors.surface, lineWidth: 1.5)
                        )
                        .offset(x: 2, y: 2)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(subcategory.displayName)
                        .font(DesignSystem.Typography.body)
                        .foregroundStyle(DesignSystem.Colors.textPrimary)
                        .lineLimit(1)

                    if expenseCount > 0 {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showingExpenses.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text("\(expenseCount) \(expenseCount == 1 ? "item" : "items")")
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                Image(systemName: showingExpenses ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(DesignSystem.Colors.accent)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            showingExpenses
                                ? "Hide \(expenseCount) items for \(subcategory.displayName)"
                                : "Show \(expenseCount) items for \(subcategory.displayName)"
                        )
                    }
                }

                Spacer(minLength: DesignSystem.Spacing.xs)

                HStack(spacing: 4) {
                    Text(BudgetMoney.currencySymbol)
                        .font(DesignSystem.Typography.callout)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)

                    TextField(BudgetFieldParsing.zeroPlaceholder, text: $budgetText)
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.semibold)
                        .foregroundStyle(DesignSystem.Colors.textPrimary)
                        .multilineTextAlignment(.trailing)
                        .frame(minWidth: 96, idealWidth: 108, maxWidth: 132)
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #endif
                        .submitLabel(.done)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(DesignSystem.Colors.backgroundSecondary)
                        .cornerRadius(10)
                        .accessibilityLabel("Monthly budget for \(subcategory.displayName)")
                        .onChange(of: budgetText) { _, newValue in
                            if isSyncingFromModel {
                                isSyncingFromModel = false
                                return
                            }
                            let filtered = BudgetFieldParsing.sanitizeDecimalInput(newValue)
                            if filtered != newValue {
                                budgetText = filtered
                                return
                            }
                            let draftCents = BudgetFieldParsing.displayAmountCents(
                                text: filtered,
                                committed: subcategory.budgetAmount
                            )
                            liveBudgetStore.setDraftCents(draftCents, for: subcategory.objectID)
                            scheduleDebouncedBudgetCommit()
                        }
                        .focused($isFocused)
                        .onSubmit {
                            budgetDebounceTask?.cancel()
                            commitBudget(resetFieldOnInvalid: true)
                        }
                        .onChange(of: isFocused) { _, focused in
                            if !focused {
                                budgetDebounceTask?.cancel()
                                commitBudget(resetFieldOnInvalid: true)
                            }
                        }
                }

                Button {
                    lightHaptic()
                    onAddItem()
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(DesignSystem.Colors.accent)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add expense to \(subcategory.displayName)")
            }

            if showingExpenses && !monthlyExpenses.isEmpty {
                VStack(spacing: DesignSystem.Spacing.xs) {
                    ForEach(monthlyExpenses, id: \.objectID) { item in
                        SwipeableBudgetItemRow(
                            item: item,
                            onTap: onSelectItem,
                            onDelete: onDeleteItem
                        )
                    }
                }
                .padding(.top, DesignSystem.Spacing.xs)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .onAppear {
            guard !isFocused else { return }
            let formatted = BudgetFieldParsing.formatForField(subcategory.budgetAmount)
            if budgetText != formatted {
                isSyncingFromModel = true
                budgetText = formatted
            }
        }
        .onChange(of: subcategory.budgetAmount) { _, newAmount in
            guard !isFocused else { return }
            let formatted = BudgetFieldParsing.formatForField(newAmount)
            if budgetText != formatted {
                isSyncingFromModel = true
                budgetText = formatted
            }
            liveBudgetStore.clearDraft(for: subcategory.objectID)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                budgetDebounceTask?.cancel()
                budgetDebounceTask = nil
                commitBudget(resetFieldOnInvalid: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.willResignActive)) { _ in
            budgetDebounceTask?.cancel()
            budgetDebounceTask = nil
            commitBudget(resetFieldOnInvalid: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.willTerminate)) { _ in
            budgetDebounceTask?.cancel()
            budgetDebounceTask = nil
            commitBudget(resetFieldOnInvalid: false)
        }
        .onDisappear {
            budgetDebounceTask?.cancel()
            budgetDebounceTask = nil
            commitBudget(resetFieldOnInvalid: true)
            liveBudgetStore.clearDraft(for: subcategory.objectID)
        }
    }

    private func scheduleDebouncedBudgetCommit() {
        budgetDebounceTask?.cancel()
        budgetDebounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 240_000_000)
            guard !Task.isCancelled else { return }
            commitBudget(resetFieldOnInvalid: false)
        }
    }

    private func commitBudget(resetFieldOnInvalid: Bool = false) {
        guard !subcategory.isDeleted, subcategory.managedObjectContext != nil else { return }

        let sanitized = BudgetFieldParsing.sanitizeDecimalInput(budgetText)
        let newCents: Int64
        if sanitized.isEmpty {
            newCents = 0
        } else if let parsedCents = BudgetFieldParsing.parseCents(sanitized) {
            newCents = parsedCents
        } else {
            if resetFieldOnInvalid {
                let fallback = BudgetFieldParsing.formatForField(subcategory.budgetAmount)
                if budgetText != fallback {
                    isSyncingFromModel = true
                    budgetText = fallback
                }
                liveBudgetStore.clearDraft(for: subcategory.objectID)
            }
            return
        }

        if resetFieldOnInvalid {
            let formatted = BudgetFieldParsing.formatForField(cents: newCents)
            if budgetText != formatted {
                isSyncingFromModel = true
                budgetText = formatted
            }
        }

        let currentCents = BudgetMoney.nonNegativeCents(from: subcategory.budgetAmount)
        if newCents == currentCents {
            liveBudgetStore.clearDraft(for: subcategory.objectID)
            return
        }

        let previousAmount = subcategory.budgetAmount
        let previousModified = subcategory.modifiedDate
        subcategory.budgetAmount = BudgetMoney.double(fromCents: newCents)
        subcategory.modifiedDate = Date()

        if viewContext.inkSlateSave(module: "Budget") {
            liveBudgetStore.clearDraft(for: subcategory.objectID)
        } else {
            subcategory.budgetAmount = previousAmount
            subcategory.modifiedDate = previousModified
            let fallback = BudgetFieldParsing.formatForField(previousAmount)
            if budgetText != fallback {
                isSyncingFromModel = true
                budgetText = fallback
            }
            liveBudgetStore.clearDraft(for: subcategory.objectID)
        }
    }
}

// MARK: - Expense Item Row (With Swipe-to-Delete & Context Menu)

private struct SwipeableBudgetItemRow: View {
    let item: BudgetItem
    let onTap: (BudgetItem) -> Void
    let onDelete: (BudgetItem) -> Void

    @State private var horizontalOffset: CGFloat = 0
    @State private var isRevealed = false

    private let revealWidth: CGFloat = 76

    var body: some View {
        ZStack(alignment: .trailing) {
            if horizontalOffset < 0 || isRevealed {
                Button(role: .destructive) {
                    lightHaptic()
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        horizontalOffset = 0
                        isRevealed = false
                    }
                    onDelete(item)
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Delete")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(DesignSystem.Colors.textInverse)
                    .frame(width: revealWidth)
                    .frame(maxHeight: .infinity)
                    .background(DesignSystem.Colors.error)
                    .cornerRadius(DesignSystem.CornerRadius.sm)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete \(item.displayName)")
            }

            BudgetItemRowView(item: item) { tappedItem in
                if isRevealed {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        horizontalOffset = 0
                        isRevealed = false
                    }
                } else {
                    onTap(tappedItem)
                }
            }
            .offset(x: horizontalOffset)
            .gesture(
                DragGesture(minimumDistance: 20, coordinateSpace: .local)
                    .onChanged { value in
                        guard abs(value.translation.width) > abs(value.translation.height) else { return }
                        let base: CGFloat = isRevealed ? -revealWidth : 0
                        let proposed = base + value.translation.width
                        horizontalOffset = min(0, max(-revealWidth - 16, proposed))
                    }
                    .onEnded { value in
                        guard abs(value.translation.width) > abs(value.translation.height) || isRevealed else {
                            return
                        }
                        let shouldReveal = horizontalOffset < -revealWidth * 0.45
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            isRevealed = shouldReveal
                            horizontalOffset = shouldReveal ? -revealWidth : 0
                        }
                    }
            )
            .contextMenu {
                Button {
                    onTap(item)
                } label: {
                    Label("Edit Expense", systemImage: "pencil")
                }

                Button(role: .destructive) {
                    onDelete(item)
                } label: {
                    Label("Delete Expense", systemImage: "trash")
                }
            }
            .accessibilityAction(named: "Delete") {
                onDelete(item)
            }
        }
        .clipped()
    }
}

struct BudgetItemRowView: View {
    @ObservedObject var item: BudgetItem
    let onTap: (BudgetItem) -> Void

    var body: some View {
        HStack(spacing: DesignSystem.Spacing.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName)
                    .font(DesignSystem.Typography.body)
                    .fontWeight(.medium)
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .lineLimit(1)

                if let notes = item.notes, !notes.isEmpty {
                    Text(notes)
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(BudgetMoney.formatCurrency(cents: BudgetMoney.nonNegativeCents(from: item.amount)))
                    .font(DesignSystem.Typography.body)
                    .fontWeight(.medium)
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .lineLimit(1)

                if let date = item.date {
                    Text(BudgetDateFormatting.shortDateString(for: date))
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                }
            }
        }
        .padding(.vertical, DesignSystem.Spacing.sm)
        .padding(.horizontal, DesignSystem.Spacing.md)
        .frame(minHeight: 44)
        .background(DesignSystem.Colors.backgroundSecondary)
        .cornerRadius(DesignSystem.CornerRadius.sm)
        .contentShape(Rectangle())
        .onTapGesture {
            onTap(item)
        }
    }
}

// MARK: - Monthly Income Input View

struct MonthlyIncomeInputView: View {
    @Environment(\.dismiss) private var dismiss
    let onSave: (Int64) -> Void

    @State private var incomeText: String
    @State private var showingErrorAlert = false
    @State private var errorMessage = ""
    @FocusState private var isFieldFocused: Bool

    init(initialIncomeCents: Int64, onSave: @escaping (Int64) -> Void) {
        self.onSave = onSave
        self._incomeText = State(initialValue: BudgetFieldParsing.formatForField(cents: initialIncomeCents))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    InkSlateFormCard(
                        title: "Amount",
                        subtitle: "Enter your total monthly income"
                    ) {
                        HStack(spacing: DesignSystem.Spacing.sm) {
                            Text(BudgetMoney.currencySymbol)
                                .font(DesignSystem.Typography.title2)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            TextField(BudgetFieldParsing.zeroPlaceholder, text: $incomeText)
                                .font(DesignSystem.Typography.title2)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                                #if os(iOS)
                                .keyboardType(.decimalPad)
                                #endif
                                .textFieldStyle(.plain)
                                .submitLabel(.done)
                                .focused($isFieldFocused)
                                .onSubmit {
                                    saveIncome()
                                }
                                .onChange(of: incomeText) { _, newValue in
                                    let filtered = BudgetFieldParsing.sanitizeDecimalInput(newValue)
                                    if filtered != newValue {
                                        incomeText = filtered
                                    }
                                }
                                .accessibilityLabel("Monthly income amount")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.bottom, DesignSystem.Spacing.lg)
            }
            .inkSlateEditorSheetChrome()
            .navigationTitle("Monthly Income")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveIncome()
                    }
                    .fontWeight(.semibold)
                    .foregroundColor(DesignSystem.Colors.accent)
                }
            }
            .onAppear {
                isFieldFocused = true
            }
            .alert("Invalid Input", isPresented: $showingErrorAlert) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(errorMessage)
            }
            .keyboardDismissToolbar()
        }
    }

    private func saveIncome() {
        let cleaned = BudgetFieldParsing.sanitizeDecimalInput(incomeText)
        if cleaned.isEmpty {
            onSave(0)
            dismiss()
        } else if let cents = BudgetFieldParsing.parseCents(cleaned) {
            onSave(cents)
            dismiss()
        } else {
            errorMessage = "Please enter a valid non-negative amount."
            showingErrorAlert = true
        }
    }
}

// MARK: - Budget Item Detail View (No Ghost Drafts, String Currency Input, Reassign Subcategory)

struct BudgetItemDetailView: View {
    private let existingItem: BudgetItem?
    private let budgetManager: BudgetManager
    private let isIncome: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    @FetchRequest private var categories: FetchedResults<BudgetCategory>

    @State private var name: String
    @State private var amountText: String
    @State private var date: Date
    @State private var notes: String
    @State private var selectedSubcategory: BudgetSubcategory?
    @State private var showingDeleteConfirmation = false
    @State private var showingErrorAlert = false
    @State private var errorMessage = ""
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case name
        case amount
        case notes
    }

    /// Create a brand-new expense (does NOT insert a Core Data object until Save).
    init(subcategory: BudgetSubcategory, defaultDate: Date, budgetManager: BudgetManager) {
        self.existingItem = nil
        self.budgetManager = budgetManager
        self.isIncome = false
        self._name = State(initialValue: subcategory.name ?? "")
        self._amountText = State(initialValue: "")
        self._date = State(initialValue: BudgetDateNormalization.localNoon(for: defaultDate))
        self._notes = State(initialValue: "")
        self._selectedSubcategory = State(initialValue: subcategory)

        let categoryRequest: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        categoryRequest.sortDescriptors = [
            NSSortDescriptor(keyPath: \BudgetCategory.sortOrder, ascending: true),
            NSSortDescriptor(keyPath: \BudgetCategory.name, ascending: true)
        ]
        categoryRequest.fetchBatchSize = 50
        _categories = FetchRequest(fetchRequest: categoryRequest)
    }

    /// Edit an existing saved `BudgetItem`.
    init(item: BudgetItem, budgetManager: BudgetManager) {
        self.existingItem = item
        self.budgetManager = budgetManager
        self.isIncome = item.isIncome
        self._name = State(initialValue: item.name ?? "")
        self._amountText = State(initialValue: BudgetFieldParsing.formatForField(item.amount))
        self._date = State(initialValue: item.date ?? Date())
        self._notes = State(initialValue: item.notes ?? "")
        self._selectedSubcategory = State(initialValue: item.subcategory)

        let categoryRequest: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        categoryRequest.sortDescriptors = [
            NSSortDescriptor(keyPath: \BudgetCategory.sortOrder, ascending: true),
            NSSortDescriptor(keyPath: \BudgetCategory.name, ascending: true)
        ]
        categoryRequest.fetchBatchSize = 50
        _categories = FetchRequest(fetchRequest: categoryRequest)
    }

    private var isNewItem: Bool {
        existingItem == nil
    }

    private var selectedSubcategoryLabel: String {
        guard let sub = selectedSubcategory else { return "Select Subcategory" }
        if let catName = sub.category?.displayName {
            return "\(catName) · \(sub.displayName)"
        }
        return sub.displayName
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    InkSlateFormCard(title: "Details") {
                        VStack(spacing: DesignSystem.Spacing.md) {
                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                                Text("Item Name")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                TextField("Enter item name", text: $name)
                                    .font(DesignSystem.Typography.body)
                                    .textFieldStyle(.plain)
                                    .disabled(isIncome)
                                    .focused($focusedField, equals: .name)
                                    .submitLabel(.next)
                                    .onSubmit {
                                        focusedField = .amount
                                    }
                            }

                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                                Text("Amount")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                HStack(spacing: DesignSystem.Spacing.xs) {
                                    Text(BudgetMoney.currencySymbol)
                                        .font(DesignSystem.Typography.body)
                                        .foregroundColor(DesignSystem.Colors.textSecondary)

                                    TextField(BudgetFieldParsing.zeroPlaceholder, text: $amountText)
                                        .font(DesignSystem.Typography.body)
                                        #if os(iOS)
                                        .keyboardType(.decimalPad)
                                        #endif
                                        .textFieldStyle(.plain)
                                        .focused($focusedField, equals: .amount)
                                        .submitLabel(.done)
                                        .onSubmit {
                                            if saveItem() {
                                                dismiss()
                                            }
                                        }
                                        .onChange(of: amountText) { _, newValue in
                                            let filtered = BudgetFieldParsing.sanitizeDecimalInput(newValue)
                                            if filtered != newValue {
                                                amountText = filtered
                                            }
                                        }
                                        .accessibilityLabel("Expense amount")
                                }
                            }

                            if !isIncome {
                                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                                    Text("Subcategory")
                                        .font(DesignSystem.Typography.caption)
                                        .foregroundColor(DesignSystem.Colors.textSecondary)

                                    Menu {
                                        ForEach(categories, id: \.objectID) { category in
                                            let sortedSubs = sortedSubcategories(for: category)
                                            if !sortedSubs.isEmpty {
                                                Section(category.displayName) {
                                                    ForEach(sortedSubs, id: \.objectID) { sub in
                                                        Button {
                                                            selectedSubcategory = sub
                                                        } label: {
                                                            HStack {
                                                                Text(sub.displayName)
                                                                if selectedSubcategory?.objectID == sub.objectID {
                                                                    Image(systemName: "checkmark")
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    } label: {
                                        HStack {
                                            Text(selectedSubcategoryLabel)
                                                .font(DesignSystem.Typography.body)
                                                .foregroundStyle(DesignSystem.Colors.textPrimary)
                                                .lineLimit(1)
                                            Spacer()
                                            Image(systemName: "chevron.up.chevron.down")
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(DesignSystem.Colors.textTertiary)
                                        }
                                        .padding(.vertical, DesignSystem.Spacing.xs)
                                        .frame(minHeight: 36)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Subcategory: \(selectedSubcategoryLabel)")
                                }
                            }

                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                                Text("Date")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                DatePicker("", selection: $date, displayedComponents: .date)
                                    .labelsHidden()
                            }
                        }
                    }

                    InkSlateFormCard(title: "Notes") {
                        TextField("Add notes (optional)", text: $notes, axis: .vertical)
                            .font(DesignSystem.Typography.body)
                            .lineLimit(3...8)
                            .textFieldStyle(.plain)
                            .focused($focusedField, equals: .notes)
                    }

                    Button {
                        if saveItem() {
                            dismiss()
                        }
                    } label: {
                        Text("Save")
                            .font(DesignSystem.Typography.headline)
                            .foregroundColor(DesignSystem.Colors.textInverse)
                            .frame(maxWidth: .infinity)
                            .padding(DesignSystem.Spacing.lg)
                            .background(DesignSystem.Colors.accent)
                            .cornerRadius(DesignSystem.CornerRadius.md)
                    }
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                    .padding(.top, DesignSystem.Spacing.lg)

                    if let item = existingItem, !item.isIncome {
                        Button(role: .destructive) {
                            showingDeleteConfirmation = true
                        } label: {
                            Text("Delete Expense")
                                .font(DesignSystem.Typography.headline)
                                .foregroundColor(DesignSystem.Colors.error)
                                .frame(maxWidth: .infinity)
                                .padding(DesignSystem.Spacing.lg)
                                .background(DesignSystem.Colors.error.opacity(0.12))
                                .cornerRadius(DesignSystem.CornerRadius.md)
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                        .padding(.top, DesignSystem.Spacing.sm)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.bottom, DesignSystem.Spacing.lg)
            }
            .inkSlateEditorSheetChrome()
            .navigationTitle(isIncome ? "Monthly Income" : (isNewItem ? "New Expense" : "Edit Expense"))
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if saveItem() {
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                    .foregroundColor(DesignSystem.Colors.accent)
                }
            }
            .keyboardDismissToolbar()
            .onAppear {
                if isNewItem {
                    focusedField = .amount
                }
            }
            .alert("Delete Expense", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) { }
                Button("Delete", role: .destructive) {
                    if let item = existingItem {
                        if budgetManager.deleteBudgetItem(item, with: viewContext) {
                            dismiss()
                        } else {
                            errorMessage = "Failed to delete expense."
                            showingErrorAlert = true
                        }
                    }
                }
            } message: {
                Text("Are you sure you want to delete '\(existingItem?.displayName ?? "Untitled Item")'? This action cannot be undone.")
            }
            .alert("Error", isPresented: $showingErrorAlert) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(errorMessage)
            }
        }
    }

    private func sortedSubcategories(for category: BudgetCategory) -> [BudgetSubcategory] {
        let subs = (category.subcategories as? Set<BudgetSubcategory>) ?? []
        return subs
            .filter { !$0.isDeleted }
            .sorted { lhs, rhs in
                if lhs.sortOrder == rhs.sortOrder {
                    return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
                }
                return lhs.sortOrder < rhs.sortOrder
            }
    }

    private func saveItem() -> Bool {
        let sanitized = BudgetFieldParsing.sanitizeDecimalInput(amountText)
        let parsedCents: Int64
        if sanitized.isEmpty {
            parsedCents = 0
        } else if let cents = BudgetFieldParsing.parseCents(sanitized) {
            parsedCents = cents
        } else {
            errorMessage = "Please enter a valid non-negative amount."
            showingErrorAlert = true
            return false
        }

        if let existingItem {
            if budgetManager.updateExpense(
                existingItem,
                name: name,
                amountCents: parsedCents,
                date: date,
                notes: notes,
                subcategory: isIncome ? nil : selectedSubcategory,
                with: viewContext
            ) {
                lightHaptic()
                return true
            } else {
                errorMessage = "Failed to save changes."
                showingErrorAlert = true
                return false
            }
        } else {
            guard let targetSubcategory = selectedSubcategory else {
                errorMessage = "Please choose a subcategory for this expense."
                showingErrorAlert = true
                return false
            }
            if budgetManager.createExpense(
                name: name,
                amountCents: parsedCents,
                date: date,
                notes: notes,
                subcategory: targetSubcategory,
                with: viewContext
            ) != nil {
                lightHaptic()
                return true
            } else {
                errorMessage = "Failed to save expense."
                showingErrorAlert = true
                return false
            }
        }
    }
}

// MARK: - Edit Subcategory View (With Icon Picker + Case-Insensitive Duplicate Check)

struct EditSubcategoryView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    let subcategory: BudgetSubcategory
    @State private var name: String
    @State private var selectedIcon: String
    @State private var showingError = false
    @State private var errorMessage = ""

    private let availableIcons = BudgetDefaultSubcategories.availableSubcategoryIcons

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(subcategory: BudgetSubcategory) {
        self.subcategory = subcategory
        self._name = State(initialValue: subcategory.name ?? "")
        let initialIcon = (subcategory.icon?.isEmpty == false)
            ? subcategory.icon!
            : (subcategory.category?.icon ?? "tag")
        self._selectedIcon = State(initialValue: initialIcon)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.lg) {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                        Text("Subcategory Name")
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.medium)
                            .foregroundStyle(DesignSystem.Colors.textPrimary)

                        TextField("Enter name", text: $name)
                            #if os(iOS)
                            .textInputAutocapitalization(.words)
                            #endif
                            .font(DesignSystem.Typography.body)
                            .padding(DesignSystem.Spacing.md)
                            .background(DesignSystem.Colors.backgroundSecondary)
                            .cornerRadius(DesignSystem.CornerRadius.sm)
                            .submitLabel(.done)
                            .onSubmit {
                                saveChanges()
                            }
                    }

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                        HStack {
                            Text("Icon")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundStyle(DesignSystem.Colors.textPrimary)
                            Spacer()
                            Image(systemName: selectedIcon)
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(DesignSystem.Colors.accent)
                                .frame(width: 34, height: 34)
                                .background(DesignSystem.Colors.backgroundSecondary)
                                .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.sm))
                                .overlay(
                                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.sm)
                                        .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
                                )
                        }

                        let columns = Array(repeating: GridItem(.flexible(), spacing: DesignSystem.Spacing.sm), count: 6)
                        LazyVGrid(columns: columns, spacing: DesignSystem.Spacing.sm) {
                            ForEach(availableIcons, id: \.self) { icon in
                                Button {
                                    selectedIcon = icon
                                    lightHaptic()
                                } label: {
                                    Image(systemName: icon)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(selectedIcon == icon ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textPrimary)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .background(selectedIcon == icon ? DesignSystem.Colors.accent : DesignSystem.Colors.backgroundSecondary)
                                        .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.sm))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.sm)
                                                .stroke(DesignSystem.Colors.border.opacity(selectedIcon == icon ? 0.0 : 1.0), lineWidth: 0.5)
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(icon)
                            }
                        }
                    }

                    Button {
                        saveChanges()
                    } label: {
                        Text("Save Changes")
                            .font(DesignSystem.Typography.headline)
                            .foregroundStyle(DesignSystem.Colors.textInverse)
                            .frame(maxWidth: .infinity)
                            .padding(DesignSystem.Spacing.lg)
                            .background(trimmedName.isEmpty ? DesignSystem.Colors.textTertiary : DesignSystem.Colors.accent)
                            .cornerRadius(DesignSystem.CornerRadius.md)
                    }
                    .disabled(trimmedName.isEmpty)
                    .padding(.top, DesignSystem.Spacing.sm)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(DesignSystem.Spacing.lg)
            }
            .inkSlateEditorSheetChrome()
            .navigationTitle("Edit Subcategory")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                }
            }
            .keyboardDismissToolbar()
            .alert("Error", isPresented: $showingError) {
                Button("OK") { }
            } message: {
                Text(errorMessage)
            }
        }
    }

    private func saveChanges() {
        let trimmed = trimmedName
        guard !trimmed.isEmpty else { return }

        if let category = subcategory.category,
           BudgetManager.shared.isDuplicateSubcategoryName(
               trimmed,
               in: category,
               excluding: subcategory.objectID,
               context: viewContext
           ) {
            errorMessage = "A subcategory with this name already exists."
            showingError = true
            return
        }

        let previousName = subcategory.name
        let previousIcon = subcategory.icon
        let previousModifiedDate = subcategory.modifiedDate
        subcategory.name = trimmed
        subcategory.icon = selectedIcon
        subcategory.modifiedDate = Date()

        if viewContext.inkSlateSave(module: "Budget") {
            lightHaptic()
            dismiss()
        } else {
            subcategory.name = previousName
            subcategory.icon = previousIcon
            subcategory.modifiedDate = previousModifiedDate
            errorMessage = "Failed to save changes."
            showingError = true
        }
    }
}

// MARK: - Create Category View (String-Backed Currency Input, count(for:) Dedupe, No Silent Failure)

struct CreateCategoryView: View {
    let budgetManager: BudgetManager
    let viewContext: NSManagedObjectContext
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var budgetText = ""
    @State private var selectedIcon = "dollarsign.circle"
    @State private var selectedColor = "#8B4513"
    @State private var showingErrorAlert = false
    @State private var errorMessage = ""
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case name
        case budget
    }

    private let icons = BudgetDefaultSubcategories.availableCategoryIcons
    private let colors = BudgetDefaultSubcategories.availableCategoryColors

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.xl) {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        Text("Category Details")
                            .font(DesignSystem.Typography.headline)
                            .fontWeight(.medium)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        VStack(spacing: DesignSystem.Spacing.md) {
                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                                Text("Name")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                TextField("Category name", text: $name)
                                    #if os(iOS)
                                    .textInputAutocapitalization(.words)
                                    #endif
                                    .font(DesignSystem.Typography.body)
                                    .padding(DesignSystem.Spacing.md)
                                    .background(DesignSystem.Colors.backgroundSecondary)
                                    .cornerRadius(DesignSystem.CornerRadius.sm)
                                    .focused($focusedField, equals: .name)
                                    .submitLabel(.next)
                                    .onSubmit {
                                        focusedField = .budget
                                    }
                            }

                            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                                Text("Monthly Budget (Optional)")
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                HStack(spacing: DesignSystem.Spacing.xs) {
                                    Text(BudgetMoney.currencySymbol)
                                        .font(DesignSystem.Typography.body)
                                        .foregroundColor(DesignSystem.Colors.textSecondary)

                                    TextField(BudgetFieldParsing.zeroPlaceholder, text: $budgetText)
                                        .font(DesignSystem.Typography.body)
                                        #if os(iOS)
                                        .keyboardType(.decimalPad)
                                        #endif
                                        .focused($focusedField, equals: .budget)
                                        .submitLabel(.done)
                                        .onSubmit {
                                            createCategory()
                                        }
                                        .onChange(of: budgetText) { _, newValue in
                                            let filtered = BudgetFieldParsing.sanitizeDecimalInput(newValue)
                                            if filtered != newValue {
                                                budgetText = filtered
                                            }
                                        }
                                        .accessibilityLabel("Monthly budget")
                                }
                                .padding(DesignSystem.Spacing.md)
                                .background(DesignSystem.Colors.backgroundSecondary)
                                .cornerRadius(DesignSystem.CornerRadius.sm)
                            }
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        Text("Icon")
                            .font(DesignSystem.Typography.headline)
                            .fontWeight(.medium)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: DesignSystem.Spacing.md) {
                            ForEach(icons, id: \.self) { icon in
                                Button {
                                    selectedIcon = icon
                                    lightHaptic()
                                } label: {
                                    Image(systemName: icon)
                                        .font(.system(size: 20))
                                        .foregroundColor(selectedIcon == icon ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textPrimary)
                                        .frame(width: 48, height: 48)
                                        .background(selectedIcon == icon ? (Color(hex: selectedColor) ?? DesignSystem.Colors.accent) : DesignSystem.Colors.backgroundSecondary)
                                        .cornerRadius(DesignSystem.CornerRadius.sm)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(icon)
                            }
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        Text("Color")
                            .font(DesignSystem.Typography.headline)
                            .fontWeight(.medium)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: DesignSystem.Spacing.md) {
                            ForEach(colors, id: \.self) { color in
                                Button {
                                    selectedColor = color
                                    lightHaptic()
                                } label: {
                                    Circle()
                                        .fill(Color(hex: color) ?? .gray)
                                        .frame(width: 44, height: 44)
                                        .overlay(
                                            Circle()
                                                .stroke(selectedColor == color ? DesignSystem.Colors.textPrimary : DesignSystem.Colors.border, lineWidth: selectedColor == color ? 3 : 1)
                                        )
                                        .scaleEffect(selectedColor == color ? 1.08 : 1.0)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Color \(color)")
                            }
                        }
                    }
                    .padding(DesignSystem.Spacing.lg)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(DesignSystem.CornerRadius.md)

                    Button {
                        createCategory()
                    } label: {
                        Text("Create Category")
                            .font(DesignSystem.Typography.headline)
                            .foregroundColor(DesignSystem.Colors.textInverse)
                            .frame(maxWidth: .infinity)
                            .padding(DesignSystem.Spacing.lg)
                            .background(trimmedName.isEmpty ? DesignSystem.Colors.textTertiary : DesignSystem.Colors.accent)
                            .cornerRadius(DesignSystem.CornerRadius.md)
                    }
                    .disabled(trimmedName.isEmpty)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(DesignSystem.Spacing.lg)
            }
            .inkSlateEditorSheetChrome()
            .navigationTitle("New Category")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }
            .keyboardDismissToolbar()
            .alert("Error", isPresented: $showingErrorAlert) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(errorMessage)
            }
        }
    }

    private func createCategory() {
        let trimmed = trimmedName
        guard !trimmed.isEmpty else { return }

        let sanitized = BudgetFieldParsing.sanitizeDecimalInput(budgetText)
        let budgetCents: Int64
        if sanitized.isEmpty {
            budgetCents = 0
        } else if let parsed = BudgetFieldParsing.parseCents(sanitized) {
            budgetCents = parsed
        } else {
            errorMessage = "Please enter a valid non-negative budget amount."
            showingErrorAlert = true
            return
        }

        if budgetManager.isDuplicateCategoryName(trimmed, in: viewContext) {
            errorMessage = "A category with this name already exists. Please choose a different name."
            showingErrorAlert = true
            return
        }

        if budgetManager.createCategory(
            name: trimmed,
            icon: selectedIcon,
            color: selectedColor,
            initialBudgetCents: budgetCents,
            with: viewContext
        ) != nil {
            lightHaptic()
            dismiss()
        } else {
            errorMessage = "Failed to create category. Please try again."
            showingErrorAlert = true
        }
    }
}

// MARK: - Category Management View

struct CategoryManagementView: View {
    let budgetManager: BudgetManager
    let viewContext: NSManagedObjectContext
    @Environment(\.dismiss) private var dismiss

    @FetchRequest private var categories: FetchedResults<BudgetCategory>

    @State private var categoryToDelete: BudgetCategory?
    @State private var deleteSubCount: Int = 0
    @State private var deleteExpenseCount: Int = 0
    @State private var deleteCanReassign: Bool = false
    @State private var showingDeleteConfirmation = false
    @State private var reassignDeleteTarget: BudgetDeleteReassignTarget?
    @State private var editCategorySheet: BudgetCategory?
    @State private var showingErrorAlert = false
    @State private var errorMessage = ""

    init(budgetManager: BudgetManager, viewContext: NSManagedObjectContext) {
        self.budgetManager = budgetManager
        self.viewContext = viewContext
        let request: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \BudgetCategory.sortOrder, ascending: true),
            NSSortDescriptor(keyPath: \BudgetCategory.name, ascending: true)
        ]
        request.fetchBatchSize = 50
        _categories = FetchRequest(fetchRequest: request)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: DesignSystem.Spacing.md) {
                    ForEach(categories, id: \.objectID) { category in
                        CategoryManagementRow(
                            category: category,
                            budgetManager: budgetManager,
                            onEdit: {
                                editCategorySheet = category
                            },
                            onDelete: {
                                prepareDeleteCategory(category)
                            }
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(DesignSystem.Spacing.lg)
            }
            .inkSlateEditorSheetChrome()
            .navigationTitle("Manage Categories")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .foregroundColor(DesignSystem.Colors.accent)
                }
            }
            .alert("Delete Category", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) {
                    categoryToDelete = nil
                }
                if deleteExpenseCount > 0 && deleteCanReassign,
                   let category = categoryToDelete {
                    Button("Move Expenses & Delete...") {
                        reassignDeleteTarget = .category(category)
                        categoryToDelete = nil
                    }
                }
                Button("Delete All", role: .destructive) {
                    confirmDeleteCategory()
                }
            } message: {
                if let category = categoryToDelete {
                    if deleteSubCount > 0 || deleteExpenseCount > 0 {
                        let subLabel = deleteSubCount == 1 ? "subcategory" : "subcategories"
                        let expLabel = deleteExpenseCount == 1 ? "expense" : "expenses"
                        Text("Deleting '\(category.displayName)' will permanently delete \(deleteSubCount) \(subLabel) and \(deleteExpenseCount) \(expLabel). This action cannot be undone.")
                    } else {
                        Text("Are you sure you want to delete '\(category.displayName)'?")
                    }
                }
            }
            .alert("Error", isPresented: $showingErrorAlert) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(errorMessage)
            }
            .inkSlateSheet(item: $editCategorySheet) { category in
                EditCategoryView(category: category, budgetManager: budgetManager)
                    .inkSlateSheetDetents([.large])
                    .presentationDragIndicator(.visible)
            }
            .inkSlateSheet(item: $reassignDeleteTarget) { target in
                BudgetReassignAndDeleteSheet(target: target, budgetManager: budgetManager)
                    .inkSlateSheetDetents([.large])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    private func prepareDeleteCategory(_ category: BudgetCategory) {
        categoryToDelete = category
        deleteSubCount = budgetManager.subcategoryCount(for: category, in: viewContext)
        deleteExpenseCount = budgetManager.expenseItemCount(for: category, in: viewContext)
        deleteCanReassign = deleteExpenseCount > 0 &&
            budgetManager.hasAlternativeSubcategory(excluding: .category(category), in: viewContext)
        showingDeleteConfirmation = true
    }

    private func confirmDeleteCategory() {
        guard let category = categoryToDelete else { return }
        if !budgetManager.deleteCategory(category, with: viewContext) {
            errorMessage = "Failed to delete category."
            showingErrorAlert = true
        }
        categoryToDelete = nil
    }
}

// MARK: - Category Management Row

struct CategoryManagementRow: View {
    @Environment(\.managedObjectContext) private var viewContext
    @ObservedObject var category: BudgetCategory
    let budgetManager: BudgetManager
    let onEdit: () -> Void
    let onDelete: () -> Void

    private var categoryTint: Color {
        Color(hex: category.color ?? "") ?? DesignSystem.Colors.accent
    }

    private var subcategoryCount: Int {
        budgetManager.subcategoryCount(for: category, in: viewContext)
    }

    private var totalBudgetCents: Int64 {
        budgetManager.calculateTotalBudgetCents(for: category)
    }

    var body: some View {
        HStack(spacing: DesignSystem.Spacing.md) {
            ZStack {
                Circle()
                    .fill(categoryTint.opacity(0.16))
                    .frame(width: 40, height: 40)

                Image(systemName: category.icon ?? "tag")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(categoryTint)
            }

            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                Text(category.displayName)
                    .font(DesignSystem.Typography.headline)
                    .fontWeight(.medium)
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .lineLimit(1)

                HStack(spacing: DesignSystem.Spacing.md) {
                    Label("\(subcategoryCount)", systemImage: "folder")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)

                    Text(BudgetMoney.formatCurrency(cents: totalBudgetCents))
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }

            Spacer()

            HStack(spacing: 4) {
                Button {
                    onEdit()
                } label: {
                    Image(systemName: "pencil.circle.fill")
                        .font(.system(size: 24))
                        .foregroundColor(DesignSystem.Colors.accent)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit \(category.displayName)")

                Button {
                    onDelete()
                } label: {
                    Image(systemName: "trash.circle.fill")
                        .font(.system(size: 24))
                        .foregroundColor(DesignSystem.Colors.error)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete \(category.displayName)")
            }
        }
        .padding(DesignSystem.Spacing.lg)
        .background(DesignSystem.Colors.surface)
        .cornerRadius(DesignSystem.CornerRadius.md)
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
        )
    }
}

// MARK: - Edit Category View

struct EditCategoryView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    let category: BudgetCategory
    let budgetManager: BudgetManager

    @State private var name: String
    @State private var selectedIcon: String
    @State private var selectedColor: String
    @State private var showingError = false
    @State private var errorMessage = ""

    private let icons = BudgetDefaultSubcategories.availableCategoryIcons
    private let colors = BudgetDefaultSubcategories.availableCategoryColors

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(category: BudgetCategory, budgetManager: BudgetManager) {
        self.category = category
        self.budgetManager = budgetManager
        self._name = State(initialValue: category.name ?? "")
        self._selectedIcon = State(initialValue: category.icon ?? "dollarsign.circle")
        self._selectedColor = State(initialValue: category.color ?? "#8B4513")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.xl) {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                        Text("Category Name")
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.medium)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        TextField("Enter name", text: $name)
                            #if os(iOS)
                            .textInputAutocapitalization(.words)
                            #endif
                            .font(DesignSystem.Typography.body)
                            .padding(DesignSystem.Spacing.md)
                            .background(DesignSystem.Colors.backgroundSecondary)
                            .cornerRadius(DesignSystem.CornerRadius.sm)
                            .submitLabel(.done)
                            .onSubmit {
                                saveChanges()
                            }
                    }

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                        Text("Icon")
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.medium)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: DesignSystem.Spacing.md) {
                            ForEach(icons, id: \.self) { icon in
                                Button {
                                    selectedIcon = icon
                                    lightHaptic()
                                } label: {
                                    Image(systemName: icon)
                                        .font(.system(size: 20))
                                        .foregroundColor(selectedIcon == icon ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textPrimary)
                                        .frame(width: 44, height: 44)
                                        .background(selectedIcon == icon ? (Color(hex: selectedColor) ?? DesignSystem.Colors.accent) : DesignSystem.Colors.backgroundSecondary)
                                        .cornerRadius(DesignSystem.CornerRadius.sm)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(icon)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                        Text("Color")
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.medium)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: DesignSystem.Spacing.md) {
                            ForEach(colors, id: \.self) { color in
                                Button {
                                    selectedColor = color
                                    lightHaptic()
                                } label: {
                                    Circle()
                                        .fill(Color(hex: color) ?? .gray)
                                        .frame(width: 44, height: 44)
                                        .overlay(
                                            Circle()
                                                .stroke(selectedColor == color ? DesignSystem.Colors.textPrimary : DesignSystem.Colors.border, lineWidth: selectedColor == color ? 3 : 1)
                                        )
                                        .scaleEffect(selectedColor == color ? 1.08 : 1.0)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Color \(color)")
                            }
                        }
                    }

                    Button {
                        saveChanges()
                    } label: {
                        Text("Save Changes")
                            .font(DesignSystem.Typography.headline)
                            .foregroundColor(DesignSystem.Colors.textInverse)
                            .frame(maxWidth: .infinity)
                            .padding(DesignSystem.Spacing.lg)
                            .background(trimmedName.isEmpty ? DesignSystem.Colors.textTertiary : DesignSystem.Colors.accent)
                            .cornerRadius(DesignSystem.CornerRadius.md)
                    }
                    .disabled(trimmedName.isEmpty)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(DesignSystem.Spacing.lg)
            }
            .inkSlateEditorSheetChrome()
            .navigationTitle("Edit Category")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                }
            }
            .keyboardDismissToolbar()
            .alert("Error", isPresented: $showingError) {
                Button("OK") { }
            } message: {
                Text(errorMessage)
            }
        }
    }

    private func saveChanges() {
        let trimmed = trimmedName
        guard !trimmed.isEmpty else { return }

        if budgetManager.isDuplicateCategoryName(trimmed, excluding: category.objectID, in: viewContext) {
            errorMessage = "A category with this name already exists. Please choose a different name."
            showingError = true
            return
        }

        let previousName = category.name
        let previousIcon = category.icon
        let previousColor = category.color
        let previousModifiedDate = category.modifiedDate

        category.name = trimmed
        category.icon = selectedIcon
        category.color = selectedColor
        category.modifiedDate = Date()

        if viewContext.inkSlateSave(module: "Budget") {
            lightHaptic()
            dismiss()
        } else {
            category.name = previousName
            category.icon = previousIcon
            category.color = previousColor
            category.modifiedDate = previousModifiedDate
            errorMessage = "Failed to save changes."
            showingError = true
        }
    }
}

// MARK: - Reassign Expenses & Delete Sheet

struct BudgetReassignAndDeleteSheet: View {
    let target: BudgetDeleteReassignTarget
    let budgetManager: BudgetManager

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    @FetchRequest private var categories: FetchedResults<BudgetCategory>

    @State private var selectedDestination: BudgetSubcategory?
    @State private var showingError = false
    @State private var errorMessage = ""

    init(target: BudgetDeleteReassignTarget, budgetManager: BudgetManager) {
        self.target = target
        self.budgetManager = budgetManager
        let request: NSFetchRequest<BudgetCategory> = BudgetCategory.fetchRequest()
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \BudgetCategory.sortOrder, ascending: true),
            NSSortDescriptor(keyPath: \BudgetCategory.name, ascending: true)
        ]
        request.fetchBatchSize = 50
        _categories = FetchRequest(fetchRequest: request)
    }

    private func eligibleSubcategories(in category: BudgetCategory) -> [BudgetSubcategory] {
        if case .category(let excludedCategory) = target, category.objectID == excludedCategory.objectID {
            return []
        }
        let subs = (category.subcategories as? Set<BudgetSubcategory>) ?? []
        return subs
            .filter { sub in
                guard !sub.isDeleted else { return false }
                if case .subcategory(let excludedSub) = target, sub.objectID == excludedSub.objectID {
                    return false
                }
                return true
            }
            .sorted { lhs, rhs in
                if lhs.sortOrder == rhs.sortOrder {
                    return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
                }
                return lhs.sortOrder < rhs.sortOrder
            }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Choose a subcategory to receive all expenses from '\(target.displayName)' before it is deleted.")
                        .font(DesignSystem.Typography.callout)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .listRowBackground(Color.clear)
                }

                ForEach(categories, id: \.objectID) { category in
                    let subs = eligibleSubcategories(in: category)
                    if !subs.isEmpty {
                        Section(category.displayName) {
                            ForEach(subs, id: \.objectID) { sub in
                                Button {
                                    selectedDestination = sub
                                    lightHaptic()
                                } label: {
                                    HStack(spacing: DesignSystem.Spacing.md) {
                                        Image(systemName: (sub.icon?.isEmpty == false ? sub.icon! : "tag"))
                                            .foregroundStyle(Color(hex: category.color ?? "") ?? DesignSystem.Colors.accent)
                                        Text(sub.displayName)
                                            .foregroundStyle(DesignSystem.Colors.textPrimary)
                                        Spacer()
                                        if selectedDestination?.objectID == sub.objectID {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(DesignSystem.Colors.accent)
                                        }
                                    }
                                    .frame(minHeight: 40)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .inkSlateEditorSheetChrome()
            .navigationTitle("Move Expenses")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move & Delete") {
                        performReassignAndDelete()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(selectedDestination == nil ? DesignSystem.Colors.textTertiary : DesignSystem.Colors.error)
                    .disabled(selectedDestination == nil)
                }
            }
            .alert("Error", isPresented: $showingError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(errorMessage)
            }
        }
    }

    private func performReassignAndDelete() {
        guard let destination = selectedDestination else { return }
        if budgetManager.reassignExpensesAndDelete(target: target, to: destination, with: viewContext) {
            lightHaptic()
            dismiss()
        } else {
            errorMessage = "Failed to move expenses and delete '\(target.displayName)'."
            showingError = true
        }
    }
}
