import SwiftUI
import CoreData

struct AddSubcategoryView: View {
    let category: BudgetCategory

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    @State private var name: String = ""
    @State private var selectedIcon: String
    @State private var showingError = false
    @State private var errorMessage = ""
    @FocusState private var isNameFocused: Bool

    private let availableIcons = BudgetDefaultSubcategories.availableSubcategoryIcons

    init(category: BudgetCategory) {
        self.category = category
        let initialIcon = (category.icon?.isEmpty == false) ? category.icon! : "tag"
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
                            .focused($isNameFocused)
                            .submitLabel(.done)
                            .onSubmit { createSubcategory() }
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
                        createSubcategory()
                    } label: {
                        Text("Create Subcategory")
                            .font(DesignSystem.Typography.headline)
                            .foregroundStyle(DesignSystem.Colors.textInverse)
                            .frame(maxWidth: .infinity)
                            .padding(DesignSystem.Spacing.lg)
                            .background(canSave ? DesignSystem.Colors.accent : DesignSystem.Colors.textTertiary)
                            .cornerRadius(DesignSystem.CornerRadius.md)
                    }
                    .disabled(!canSave)
                    .padding(.top, DesignSystem.Spacing.sm)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(DesignSystem.Spacing.lg)
            }
            .inkSlateEditorSheetChrome()
            .navigationTitle("New Subcategory")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                }
            }
            .keyboardDismissToolbar()
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    isNameFocused = true
                }
            }
            .alert("Error", isPresented: $showingError) {
                Button("OK") { }
            } message: {
                Text(errorMessage)
            }
        }
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func createSubcategory() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }

        if BudgetManager.shared.isDuplicateSubcategoryName(trimmedName, in: category, context: viewContext) {
            errorMessage = "A subcategory with this name already exists."
            showingError = true
            return
        }

        if BudgetManager.shared.createSubcategory(
            name: trimmedName,
            category: category,
            icon: selectedIcon,
            budgetAmountCents: 0,
            with: viewContext
        ) != nil {
            lightHaptic()
            dismiss()
        } else {
            errorMessage = "Failed to create subcategory."
            showingError = true
        }
    }
}

struct SubcategoryManagementView: View {
    let category: BudgetCategory

    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    @FetchRequest private var subcategories: FetchedResults<BudgetSubcategory>

    @State private var subcategoryToDelete: BudgetSubcategory?
    @State private var deleteExpenseCount: Int = 0
    @State private var deleteCanReassign: Bool = false
    @State private var showingDeleteConfirmation = false
    @State private var reassignDeleteTarget: BudgetDeleteReassignTarget?
    @State private var editSubcategorySheet: BudgetSubcategory?
    @State private var showingErrorAlert = false
    @State private var errorMessage = ""

    private let budgetManager = BudgetManager.shared

    init(category: BudgetCategory) {
        self.category = category
        let request: NSFetchRequest<BudgetSubcategory> = BudgetSubcategory.fetchRequest()
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \BudgetSubcategory.sortOrder, ascending: true),
            NSSortDescriptor(keyPath: \BudgetSubcategory.name, ascending: true)
        ]
        request.predicate = NSPredicate(format: "category == %@", category)
        request.fetchBatchSize = 50
        _subcategories = FetchRequest(fetchRequest: request)
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(subcategories, id: \.objectID) { subcategory in
                    SubcategoryManagementRow(
                        subcategory: subcategory,
                        categoryTint: Color(hex: category.color ?? "") ?? DesignSystem.Colors.accent,
                        budgetManager: budgetManager,
                        onEdit: {
                            editSubcategorySheet = subcategory
                        },
                        onDelete: {
                            prepareDelete(subcategory)
                        }
                    )
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(DesignSystem.Colors.background)
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button {
                            editSubcategorySheet = subcategory
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        .tint(DesignSystem.Colors.accent)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            prepareDelete(subcategory)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .inkSlateEditorSheetChrome()
            .navigationTitle("Manage Subcategories")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(DesignSystem.Colors.accent)
                }
            }
            .alert("Delete Subcategory", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) {
                    subcategoryToDelete = nil
                }
                if deleteExpenseCount > 0 && deleteCanReassign,
                   let subcategory = subcategoryToDelete {
                    Button("Move Expenses & Delete...") {
                        reassignDeleteTarget = .subcategory(subcategory)
                        subcategoryToDelete = nil
                    }
                }
                Button("Delete", role: .destructive) {
                    confirmDelete()
                }
            } message: {
                if let subcategory = subcategoryToDelete {
                    if deleteExpenseCount > 0 {
                        let expLabel = deleteExpenseCount == 1 ? "expense" : "expenses"
                        Text("This will permanently delete '\(subcategory.displayName)' and its \(deleteExpenseCount) \(expLabel). This action cannot be undone.")
                    } else {
                        Text("Are you sure you want to delete '\(subcategory.displayName)'?")
                    }
                }
            }
            .alert("Error", isPresented: $showingErrorAlert) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(errorMessage)
            }
            .inkSlateSheet(item: $editSubcategorySheet) { subcategory in
                EditSubcategoryView(subcategory: subcategory)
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

    private func prepareDelete(_ subcategory: BudgetSubcategory) {
        subcategoryToDelete = subcategory
        deleteExpenseCount = budgetManager.expenseItemCount(for: subcategory, in: viewContext)
        deleteCanReassign = deleteExpenseCount > 0 &&
            budgetManager.hasAlternativeSubcategory(excluding: .subcategory(subcategory), in: viewContext)
        showingDeleteConfirmation = true
    }

    private func confirmDelete() {
        guard let subcategory = subcategoryToDelete else { return }

        if !budgetManager.deleteSubcategory(subcategory, with: viewContext) {
            errorMessage = "Failed to delete subcategory."
            showingErrorAlert = true
        }

        subcategoryToDelete = nil
    }
}

private struct SubcategoryManagementRow: View {
    @Environment(\.managedObjectContext) private var viewContext
    @ObservedObject var subcategory: BudgetSubcategory
    let categoryTint: Color
    let budgetManager: BudgetManager
    let onEdit: () -> Void
    let onDelete: () -> Void

    private var expenseCount: Int {
        budgetManager.expenseItemCount(for: subcategory, in: viewContext)
    }

    private var iconName: String {
        if let icon = subcategory.icon, !icon.isEmpty {
            return icon
        }
        return "tag"
    }

    var body: some View {
        HStack(spacing: DesignSystem.Spacing.md) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(categoryTint.opacity(0.16))
                    .frame(width: 36, height: 36)

                Image(systemName: iconName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(categoryTint)
            }

            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                Text(subcategory.displayName)
                    .font(DesignSystem.Typography.headline)
                    .fontWeight(.medium)
                    .foregroundStyle(DesignSystem.Colors.textPrimary)
                    .lineLimit(1)

                HStack(spacing: DesignSystem.Spacing.md) {
                    Label("\(expenseCount)", systemImage: "tray.full")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)

                    Text(BudgetMoney.formatCurrency(cents: BudgetMoney.nonNegativeCents(from: subcategory.budgetAmount)))
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                }
            }

            Spacer()

            HStack(spacing: 4) {
                Button(action: onEdit) {
                    Image(systemName: "pencil.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(DesignSystem.Colors.accent)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit \(subcategory.displayName)")

                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(DesignSystem.Colors.error)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete \(subcategory.displayName)")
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
