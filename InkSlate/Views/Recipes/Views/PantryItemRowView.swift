import SwiftUI
import CoreData


struct PantryItemRowView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @ObservedObject var item: PantryItemEntity
    var onEdit: (() -> Void)? = nil
    
    @State private var showingUsedUpPrompt = false

    private var trimmedQuantity: String {
        item.wrappedQuantity.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var numericQuantity: Double? {
        if trimmedQuantity.isEmpty {
            return 0
        }
        return RecipeService.parseAmountString(trimmedQuantity)
    }

    private var isOutOfStock: Bool {
        if let value = numericQuantity {
            return value <= 0
        }
        return false
    }
    
    private var quantityDisplay: String {
        let qtyText = trimmedQuantity.isEmpty ? "0" : trimmedQuantity
        let unit = item.wrappedUnit.trimmingCharacters(in: .whitespacesAndNewlines)
        if unit.isEmpty {
            return qtyText
        }
        return "\(qtyText) \(unit)"
    }
    
    private var isExpiringSoon: Bool {
        guard let date = item.expirationDate else { return false }
        return date < Date().addingTimeInterval(7 * 24 * 60 * 60)
    }
    
    private var expirationDisplay: String? {
        guard let date = item.expirationDate else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
    
    var body: some View {
        HStack(alignment: .center, spacing: DesignSystem.Spacing.lg) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.wrappedName)
                    .font(DesignSystem.Typography.body)
                    .fontWeight(.medium)
                    .foregroundColor(isOutOfStock ? DesignSystem.Colors.textTertiary : DesignSystem.Colors.textPrimary)
                
                if let expiration = expirationDisplay {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(isExpiringSoon ? Color.orange : DesignSystem.Colors.textTertiary.opacity(0.5))
                            .frame(width: 6, height: 6)
                        Text(expiration)
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(isExpiringSoon ? .orange : DesignSystem.Colors.textTertiary)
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
                        .foregroundColor(numericQuantity != nil && !isOutOfStock ? DesignSystem.Colors.textSecondary : DesignSystem.Colors.textTertiary.opacity(0.4))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(numericQuantity == nil || isOutOfStock)
                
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
                        .foregroundColor(numericQuantity != nil ? DesignSystem.Colors.textSecondary : DesignSystem.Colors.textTertiary.opacity(0.4))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(numericQuantity == nil)
            }
            .background(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                    .stroke(DesignSystem.Colors.textTertiary.opacity(0.2), lineWidth: 1)
            )
        }
        .padding(.vertical, DesignSystem.Spacing.md)
        .alert("\(item.wrappedName) used up?", isPresented: $showingUsedUpPrompt) {
            Button("Remove from Pantry", role: .destructive) {
                removeItem()
            }
            Button("Keep at 0", role: .cancel) { }
        } message: {
            Text("You're out of this item. Remove it from your pantry, or keep it at 0 as a reminder to restock.")
        }
    }
    
    private func adjustQuantity(_ delta: Double) {
        guard let current = numericQuantity else { return }
        let newQuantity = max(0, current + delta)
        guard newQuantity != current else { return }
        item.quantity = Self.formatQuantity(newQuantity)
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

    private static func formatQuantity(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "0" }
        let rounded = (value * 1000).rounded() / 1000
        if rounded.truncatingRemainder(dividingBy: 1) == 0, rounded < 1_000_000_000 {
            return String(Int(rounded))
        }
        var formatted = String(format: "%.3f", rounded)
        while formatted.contains(".") && (formatted.hasSuffix("0") || formatted.hasSuffix(".")) {
            formatted.removeLast()
        }
        return formatted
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
