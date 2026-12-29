import SwiftUI
import CoreData


struct PantryItemRowView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @ObservedObject var item: PantryItemEntity
    var showCategoryBadge: Bool = false
    var onEdit: (() -> Void)? = nil
    var onFeedback: ((String) -> Void)? = nil
    
    @State private var showingUsedUpPrompt = false

    private var trimmedQuantity: String {
        item.wrappedQuantity.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var numericQuantity: Double? {
        if trimmedQuantity.isEmpty {
            return nil
        }
        return RecipeService.parseAmountString(trimmedQuantity)
    }

    private var isOutOfStock: Bool {
        guard let value = numericQuantity else { return false }
        return value <= 0
    }

    private var canDecrement: Bool {
        guard let value = numericQuantity else { return false }
        return value > 0
    }

    private var canIncrement: Bool {
        trimmedQuantity.isEmpty || numericQuantity != nil
    }
    
    private var quantityDisplay: String {
        let unit = item.wrappedUnit.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedQuantity.isEmpty {
            return unit.isEmpty ? "—" : unit
        }
        if unit.isEmpty {
            return trimmedQuantity
        }
        return "\(trimmedQuantity) \(unit)"
    }

    private enum ExpirationStatus {
        case expired(String)
        case expiringSoon(String)
        case normal(String)
    }

    private var expirationStatus: ExpirationStatus? {
        guard let date = item.expirationDate else { return nil }
        let calendar = Calendar.current
        let now = Date()
        let todayStart = calendar.startOfDay(for: now)
        let expirationDay = calendar.startOfDay(for: date)
        let relative = RelativeDateTimeFormatter.relativeDateFormatter.localizedString(for: date, relativeTo: now)

        if expirationDay < todayStart {
            return .expired("Expired · \(relative)")
        }
        if expirationDay == todayStart {
            return .expiringSoon("Expires today")
        }
        if let soonCutoff = calendar.date(byAdding: .day, value: 7, to: todayStart),
           expirationDay <= soonCutoff {
            return .expiringSoon("Expiring soon · \(relative)")
        }
        return .normal(relative)
    }
    
    var body: some View {
        HStack(alignment: .center, spacing: DesignSystem.Spacing.lg) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.wrappedName)
                        .font(DesignSystem.Typography.body)
                        .fontWeight(.medium)
                        .foregroundColor(isOutOfStock ? DesignSystem.Colors.textTertiary : DesignSystem.Colors.textPrimary)

                    if showCategoryBadge {
                        Text(item.wrappedCategory.rawValue)
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(DesignSystem.Colors.backgroundSecondary)
                            .cornerRadius(DesignSystem.CornerRadius.sm)
                    }
                }
                
                if let status = expirationStatus {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(expirationDotColor(for: status))
                            .frame(width: 6, height: 6)
                        Text(expirationLabel(for: status))
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(expirationTextColor(for: status))
                    }
                }
                
                if isOutOfStock {
                    Text("Out of stock")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.error)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                onEdit?()
            }
            
            Spacer()
            
            HStack(spacing: 0) {
                Button {
                    adjustQuantity(-1)
                } label: {
                    Image(systemName: "minus")
                        .font(DesignSystem.Typography.caption)
                        .fontWeight(.medium)
                        .foregroundColor(canDecrement ? DesignSystem.Colors.textSecondary : DesignSystem.Colors.textTertiary.opacity(0.4))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canDecrement)
                
                Text(quantityDisplay)
                    .font(DesignSystem.Typography.headline)
                    .monospacedDigit()
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .frame(minWidth: 48)
                    .padding(.horizontal, 4)
                
                Button {
                    adjustQuantity(1)
                } label: {
                    Image(systemName: "plus")
                        .font(DesignSystem.Typography.caption)
                        .fontWeight(.medium)
                        .foregroundColor(canIncrement ? DesignSystem.Colors.textSecondary : DesignSystem.Colors.textTertiary.opacity(0.4))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canIncrement)
            }
            .background(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                    .stroke(DesignSystem.Colors.textTertiary.opacity(0.2), lineWidth: 1)
            )
        }
        .padding(.vertical, DesignSystem.Spacing.md)
        .alert("\(item.wrappedName) used up?", isPresented: $showingUsedUpPrompt) {
            Button("Add to Shopping List") {
                addToShoppingList()
            }
            Button("Remove from Pantry", role: .destructive) {
                removeItem()
            }
            Button("Keep at 0", role: .cancel) { }
        } message: {
            Text("You're out of this item. Add it to your shopping list, remove it from your pantry, or keep it at 0.")
        }
    }

    private func expirationLabel(for status: ExpirationStatus) -> String {
        switch status {
        case .expired(let text), .expiringSoon(let text), .normal(let text):
            return text
        }
    }

    private func expirationDotColor(for status: ExpirationStatus) -> Color {
        switch status {
        case .expired:
            return DesignSystem.Colors.error
        case .expiringSoon:
            return .orange
        case .normal:
            return DesignSystem.Colors.textTertiary.opacity(0.5)
        }
    }

    private func expirationTextColor(for status: ExpirationStatus) -> Color {
        switch status {
        case .expired:
            return DesignSystem.Colors.error
        case .expiringSoon:
            return .orange
        case .normal:
            return DesignSystem.Colors.textTertiary
        }
    }
    
    private func adjustQuantity(_ delta: Double) {
        let current: Double
        if let parsed = numericQuantity {
            current = parsed
        } else if trimmedQuantity.isEmpty && delta > 0 {
            current = 0
        } else {
            return
        }

        let newQuantity = max(0, current + delta)
        guard newQuantity != current else { return }
        item.quantity = newQuantity == 0 ? "0" : RecipeService.formatCulinaryAmount(newQuantity)
        item.modifiedDate = Date()

        if viewContext.inkSlateSave(module: "Pantry") {
            lightHaptic()
            if newQuantity == 0 {
                showingUsedUpPrompt = true
            }
        } else {
            viewContext.rollback()
        }
    }

    private func addToShoppingList() {
        do {
            let added = try RecipeService.addPantryItemToShoppingList(item, in: viewContext)
            lightHaptic()
            if added {
                onFeedback?("Added “\(item.wrappedName)” to shopping list")
            } else {
                onFeedback?("“\(item.wrappedName)” is already on your shopping list")
            }
        } catch {
            handleRecipeError(error, context: "Failed to add pantry item to shopping list")
        }
    }
    
    private func removeItem() {
        viewContext.delete(item)
        if viewContext.inkSlateSave(module: "Pantry") {
            lightHaptic()
        } else {
            viewContext.rollback()
        }
    }
}
