import SwiftUI
import CoreData

// MARK: - Donut Slice Data

private struct BudgetGraphSlice: Identifiable, Equatable {
    let id: String
    let title: String
    let icon: String
    let amountCents: Int64
    let spentCents: Int64
    let sharePercent: Double
    let color: Color
    let startAngle: Angle
    let endAngle: Angle
    let isZeroPlaceholder: Bool
    let categoryObjectID: NSManagedObjectID?
    let subcategoryObjectID: NSManagedObjectID?

    var midAngleRadians: Double {
        ((startAngle.radians + endAngle.radians) / 2.0) - (.pi / 2.0)
    }

    var sweepDegrees: Double {
        endAngle.degrees - startAngle.degrees
    }

    /// Strips leading emoji / symbols so the text label on the donut slice stays crisp and legible.
    var cleanLabel: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.unicodeScalars.first, first.properties.isEmojiPresentation else {
            return trimmed
        }
        let stripped = trimmed.drop(while: { ch in
            ch.unicodeScalars.allSatisfy { $0.properties.isEmoji || $0.properties.isEmojiPresentation || $0.value == 0xFE0F || $0.value == 0x200D }
                || ch.isWhitespace
        })
        let result = String(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? trimmed : result
    }
}

// MARK: - Donut Arc Shape

private struct BudgetDonutArcShape: Shape {
    var startAngle: Angle
    var endAngle: Angle
    var innerRadiusRatio: CGFloat
    var progress: CGFloat

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<Double, Double>> {
        get {
            AnimatablePair(progress, AnimatablePair(startAngle.degrees, endAngle.degrees))
        }
        set {
            progress = newValue.first
            startAngle = .degrees(newValue.second.first)
            endAngle = .degrees(newValue.second.second)
        }
    }

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outerRadius = min(rect.width, rect.height) / 2.0
        let innerRadius = outerRadius * innerRadiusRatio
        let clampedProgress = max(0, min(1, progress))

        let sweep = (endAngle.degrees - startAngle.degrees) * Double(clampedProgress)
        guard sweep > 0.2 else { return Path() }

        let adjustedStart = Angle.degrees(startAngle.degrees - 90)
        let adjustedEnd = Angle.degrees(startAngle.degrees + sweep - 90)

        var path = Path()
        path.addArc(
            center: center,
            radius: outerRadius,
            startAngle: adjustedStart,
            endAngle: adjustedEnd,
            clockwise: false
        )
        path.addArc(
            center: center,
            radius: innerRadius,
            startAngle: adjustedEnd,
            endAngle: adjustedStart,
            clockwise: true
        )
        path.closeSubpath()
        return path
    }
}

// MARK: - Burst Ripple Ring

private struct BudgetBurstRipple: View {
    let color: Color
    let trigger: Int

    @State private var scale: CGFloat = 0.45
    @State private var opacity: Double = 0.0

    var body: some View {
        Circle()
            .stroke(color.opacity(0.65), lineWidth: 5)
            .scaleEffect(scale)
            .opacity(opacity)
            .allowsHitTesting(false)
            .onChange(of: trigger) { _, _ in
                scale = 0.45
                opacity = 0.85
                withAnimation(.easeOut(duration: 0.55)) {
                    scale = 1.28
                    opacity = 0.0
                }
            }
    }
}

// MARK: - Full-Screen Animated Circle Graph View

struct BudgetCircleGraphView: View {
    let categories: [BudgetCategory]
    let subcategoriesByCategoryID: [NSManagedObjectID: [BudgetSubcategory]]
    let monthlyIncomeCents: Int64
    let period: BudgetPeriod
    @ObservedObject var budgetManager: BudgetManager
    @ObservedObject var liveBudgetStore: BudgetLiveBudgetStore
    let onTapIncome: () -> Void
    let onAddItem: (BudgetSubcategory) -> Void

    @State private var expandedCategoryID: NSManagedObjectID?
    @State private var highlightedSubcategoryID: NSManagedObjectID?
    @State private var ringDrawProgress: CGFloat = 0.0
    @State private var burstScale: CGFloat = 1.0
    @State private var burstRippleTrigger: Int = 0
    @State private var burstRippleColor: Color = DesignSystem.Colors.accent

    private static let subcategoryPaletteHex: [String] = [
        "#2196F3", "#4CAF50", "#FF9800", "#E91E63",
        "#9C27B0", "#00BCD4", "#3F51B5", "#FF5722",
        "#009688", "#FFC107", "#795548", "#607D8B"
    ]

    private var expandedCategory: BudgetCategory? {
        guard let id = expandedCategoryID else { return nil }
        return categories.first { $0.objectID == id && !$0.isDeleted }
    }

    private var allSubcategories: [BudgetSubcategory] {
        categories.flatMap { subcategoriesByCategoryID[$0.objectID] ?? [] }
    }

    private var totalBudgetCents: Int64 {
        liveBudgetStore.totalBudgetCents(for: allSubcategories)
    }

    private var budgetRemainingCents: Int64 {
        monthlyIncomeCents - totalBudgetCents
    }

    private var activeSlices: [BudgetGraphSlice] {
        if let category = expandedCategory {
            return makeSubcategorySlices(for: category)
        }
        return makeCategorySlices()
    }

    private var highlightedSubcategorySlice: BudgetGraphSlice? {
        guard let subID = highlightedSubcategoryID else { return nil }
        return activeSlices.first { $0.subcategoryObjectID == subID }
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: DesignSystem.Spacing.lg) {
                summaryStrip

                if let category = expandedCategory {
                    expandedBreadcrumbHeader(for: category)
                }

                circleChartCard

                breakdownListSection
            }
            .padding(.horizontal, DesignSystem.Spacing.lg)
            .padding(.bottom, 120)
        }
        .onAppear {
            animateRingIn()
        }
        .onChange(of: categories.count) { _, _ in
            if let id = expandedCategoryID,
               !categories.contains(where: { $0.objectID == id && !$0.isDeleted }) {
                expandedCategoryID = nil
                highlightedSubcategoryID = nil
            }
        }
    }

    // MARK: - Top Summary Strip

    private var summaryStrip: some View {
        HStack(spacing: DesignSystem.Spacing.sm) {
            Button {
                lightHaptic()
                onTapIncome()
            } label: {
                summaryPill(
                    title: "Income",
                    value: BudgetMoney.formatCurrency(cents: monthlyIncomeCents),
                    valueColor: DesignSystem.Colors.textPrimary
                )
            }
            .buttonStyle(.plain)

            summaryPill(
                title: "Budgeted",
                value: BudgetMoney.formatCurrency(cents: totalBudgetCents),
                valueColor: (monthlyIncomeCents > 0 && totalBudgetCents > monthlyIncomeCents)
                    ? DesignSystem.Colors.error
                    : DesignSystem.Colors.textPrimary
            )

            summaryPill(
                title: "Budget Left",
                value: BudgetMoney.formatCurrency(cents: budgetRemainingCents),
                valueColor: budgetRemainingCents < 0
                    ? DesignSystem.Colors.error
                    : DesignSystem.Colors.success
            )
        }
    }

    private func summaryPill(title: String, value: String, valueColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(DesignSystem.Colors.textSecondary)
                .lineLimit(1)
            Text(value)
                .font(DesignSystem.Typography.callout)
                .fontWeight(.bold)
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .contentTransition(.numericText())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DesignSystem.Spacing.md)
        .padding(.vertical, DesignSystem.Spacing.sm)
        .background(DesignSystem.Colors.surface)
        .cornerRadius(DesignSystem.CornerRadius.md)
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
        )
    }

    // MARK: - Breadcrumb Header (Subcategory Mode)

    private func expandedBreadcrumbHeader(for category: BudgetCategory) -> some View {
        let tint = Color(hex: category.color ?? "") ?? DesignSystem.Colors.accent
        return HStack(spacing: DesignSystem.Spacing.sm) {
            Button {
                collapseToCategories()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .bold))
                    Text("All Categories")
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.semibold)
                }
                .foregroundStyle(DesignSystem.Colors.accent)
                .padding(.horizontal, DesignSystem.Spacing.md)
                .padding(.vertical, 8)
                .background(DesignSystem.Colors.surface)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(DesignSystem.Colors.border, lineWidth: 0.6)
                )
            }
            .buttonStyle(.plain)

            Spacer()

            HStack(spacing: 6) {
                Circle()
                    .fill(tint)
                    .frame(width: 10, height: 10)
                Text(category.displayName)
                    .font(DesignSystem.Typography.callout)
                    .fontWeight(.semibold)
                    .foregroundStyle(DesignSystem.Colors.textPrimary)
                    .lineLimit(1)
            }
        }
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    // MARK: - Interactive Circle Chart Card

    private var circleChartCard: some View {
        let slices = activeSlices
        return VStack(spacing: DesignSystem.Spacing.md) {
            GeometryReader { geo in
                let size = min(geo.size.width, 320)
                let center = CGPoint(x: size / 2.0, y: size / 2.0)

                ZStack {
                    // Ambient outer glow
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    burstRippleColor.opacity(0.14),
                                    Color.clear
                                ],
                                center: .center,
                                startRadius: size * 0.24,
                                endRadius: size * 0.56
                            )
                        )
                        .frame(width: size * 1.06, height: size * 1.06)

                    // Burst ripple when drilling into a category
                    BudgetBurstRipple(color: burstRippleColor, trigger: burstRippleTrigger)
                        .frame(width: size, height: size)

                    // Subtle track ring
                    Circle()
                        .stroke(DesignSystem.Colors.border.opacity(0.3), lineWidth: size * 0.22)
                        .frame(width: size * 0.78, height: size * 0.78)

                    // Animated donut slices with names on each slice
                    ForEach(slices) { slice in
                        let isHighlighted = slice.subcategoryObjectID != nil
                            && slice.subcategoryObjectID == highlightedSubcategoryID
                        let popDistance: CGFloat = isHighlighted ? 12 : 0
                        let dx = CGFloat(cos(slice.midAngleRadians)) * popDistance
                        let dy = CGFloat(sin(slice.midAngleRadians)) * popDistance

                        ZStack {
                            BudgetDonutArcShape(
                                startAngle: slice.startAngle,
                                endAngle: slice.endAngle,
                                innerRadiusRatio: 0.52,
                                progress: ringDrawProgress
                            )
                            .fill(
                                LinearGradient(
                                    colors: [
                                        slice.color.opacity(slice.isZeroPlaceholder ? 0.45 : 0.96),
                                        slice.color.opacity(slice.isZeroPlaceholder ? 0.28 : 0.74)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .overlay(
                                BudgetDonutArcShape(
                                    startAngle: slice.startAngle,
                                    endAngle: slice.endAngle,
                                    innerRadiusRatio: 0.52,
                                    progress: ringDrawProgress
                                )
                                .stroke(DesignSystem.Colors.surface, lineWidth: isHighlighted ? 3 : 2)
                            )
                            .shadow(
                                color: slice.color.opacity(isHighlighted ? 0.45 : 0.18),
                                radius: isHighlighted ? 12 : 5,
                                x: 0,
                                y: isHighlighted ? 5 : 2
                            )

                            sliceLabelOverlay(for: slice, size: size)
                        }
                        .offset(x: dx, y: dy)
                        .scaleEffect(isHighlighted ? 1.03 : 1.0)
                        .animation(.spring(response: 0.42, dampingFraction: 0.74), value: isHighlighted)
                    }
                    .frame(width: size, height: size)
                    .scaleEffect(burstScale)

                    // Center hub
                    centerHubView(diameter: size * 0.48)
                }
                .frame(width: size, height: size)
                .contentShape(Circle())
                .gesture(
                    SpatialTapGesture()
                        .onEnded { value in
                            handleCircleTap(at: value.location, center: center, diameter: size, slices: slices)
                        }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 326)

            Text(
                expandedCategory == nil
                    ? "Tap any category slice to burst open its subcategories"
                    : "Tap a subcategory slice to inspect, or tap the center to go back"
            )
            .font(DesignSystem.Typography.caption)
            .foregroundStyle(DesignSystem.Colors.textSecondary)
            .multilineTextAlignment(.center)
        }
        .padding(DesignSystem.Spacing.lg)
        .background(DesignSystem.Colors.surface)
        .cornerRadius(DesignSystem.CornerRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func sliceLabelOverlay(for slice: BudgetGraphSlice, size: CGFloat) -> some View {
        let outerRadius = size / 2.0
        let innerRadius = outerRadius * 0.52
        let midRadius = (outerRadius + innerRadius) / 2.0
        let ringThickness = outerRadius - innerRadius
        let labelX = CGFloat(cos(slice.midAngleRadians)) * midRadius
        let labelY = CGFloat(sin(slice.midAngleRadians)) * midRadius
        let labelOpacity = ringDrawProgress > 0.65 ? Double((ringDrawProgress - 0.65) / 0.35) : 0.0
        let isWideSlice = slice.sweepDegrees >= 34.0

        // For narrow slices, orient text radially along the spoke and flip on the left half so it stays upright.
        let spokeDegrees = slice.midAngleRadians * 180.0 / .pi
        let normalizedSpoke = ((spokeDegrees.truncatingRemainder(dividingBy: 360)) + 360)
            .truncatingRemainder(dividingBy: 360)
        let isLeftHalf = normalizedSpoke > 90 && normalizedSpoke < 270
        let radialRotation: Angle = .degrees(isLeftHalf ? spokeDegrees + 180 : spokeDegrees)

        Group {
            if isWideSlice {
                VStack(spacing: 1) {
                    Text(slice.cleanLabel)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .lineLimit(2)
                        .minimumScaleFactor(0.65)
                        .multilineTextAlignment(.center)
                    if slice.sweepDegrees >= 52.0 && !slice.isZeroPlaceholder && slice.sharePercent > 0 {
                        Text(String(format: "%.0f%%", slice.sharePercent))
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .opacity(0.9)
                    }
                }
                .frame(maxWidth: min(76, ringThickness + 12))
            } else {
                Text(slice.cleanLabel)
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: ringThickness - 8)
                    .rotationEffect(radialRotation)
            }
        }
        .foregroundStyle(Color.white)
        .shadow(color: Color.black.opacity(0.45), radius: 2, x: 0, y: 1)
        .offset(x: labelX, y: labelY)
        .opacity(labelOpacity)
        .allowsHitTesting(false)
    }

    private func centerHubView(diameter: CGFloat) -> some View {
        let content: (icon: String, tint: Color, label: String, amount: String, sublabel: String) = {
            if let highlighted = highlightedSubcategorySlice {
                let pctText = String(format: "%.0f%% of category", highlighted.sharePercent)
                return (
                    highlighted.icon,
                    highlighted.color,
                    highlighted.title,
                    BudgetMoney.formatCurrency(cents: highlighted.amountCents),
                    pctText
                )
            }
            if let category = expandedCategory {
                let subs = subcategoriesByCategoryID[category.objectID] ?? []
                let catTotal = liveBudgetStore.totalBudgetCents(for: subs)
                let tint = Color(hex: category.color ?? "") ?? DesignSystem.Colors.accent
                return (
                    category.icon ?? "folder.fill",
                    tint,
                    category.displayName,
                    BudgetMoney.formatCurrency(cents: catTotal),
                    "\(subs.count) \(subs.count == 1 ? "subcategory" : "subcategories")"
                )
            }
            return (
                "chart.pie.fill",
                DesignSystem.Colors.accent,
                "Total Budgeted",
                BudgetMoney.formatCurrency(cents: totalBudgetCents),
                "\(categories.count) \(categories.count == 1 ? "category" : "categories")"
            )
        }()

        return VStack(spacing: 4) {
            Image(systemName: content.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(content.tint)

            Text(content.label)
                .font(DesignSystem.Typography.caption)
                .fontWeight(.semibold)
                .foregroundStyle(DesignSystem.Colors.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Text(content.amount)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundStyle(DesignSystem.Colors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .contentTransition(.numericText())

            Text(content.sublabel)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(DesignSystem.Colors.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 12)
        .frame(width: diameter, height: diameter)
        .background(DesignSystem.Colors.surface)
        .clipShape(Circle())
        .shadow(color: DesignSystem.Shadows.medium.opacity(0.6), radius: 6, x: 0, y: 2)
    }

    // MARK: - Breakdown Legend Section

    private var breakdownListSection: some View {
        let slices = activeSlices
        return VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            HStack {
                Text(expandedCategory == nil ? "Categories" : "Subcategories")
                    .font(DesignSystem.Typography.title3)
                    .fontWeight(.semibold)
                    .foregroundStyle(DesignSystem.Colors.textPrimary)

                Spacer()

                Text("\(slices.count)")
                    .font(DesignSystem.Typography.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(DesignSystem.Colors.surface)
                    .clipShape(Capsule())
            }

            VStack(spacing: DesignSystem.Spacing.sm) {
                ForEach(slices) { slice in
                    breakdownRow(for: slice)
                }
            }
        }
    }

    private func breakdownRow(for slice: BudgetGraphSlice) -> some View {
        let isHighlighted = slice.subcategoryObjectID != nil
            && slice.subcategoryObjectID == highlightedSubcategoryID

        return Button {
            handleSliceSelection(slice)
        } label: {
            HStack(spacing: DesignSystem.Spacing.md) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(slice.color.opacity(0.16))
                    .frame(width: 40, height: 40)
                    .overlay {
                        Image(systemName: slice.icon)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(slice.color)
                    }

                VStack(alignment: .leading, spacing: 3) {
                    Text(slice.title)
                        .font(DesignSystem.Typography.body)
                        .fontWeight(.semibold)
                        .foregroundStyle(DesignSystem.Colors.textPrimary)
                        .lineLimit(1)

                    Text(String(format: "%.1f%% of total", slice.sharePercent))
                        .font(DesignSystem.Typography.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(slice.color)
                        .lineLimit(1)
                }

                Spacer(minLength: DesignSystem.Spacing.xs)

                Text(BudgetMoney.formatCurrency(cents: slice.amountCents))
                    .font(DesignSystem.Typography.callout)
                    .fontWeight(.bold)
                    .foregroundStyle(DesignSystem.Colors.textPrimary)
                    .lineLimit(1)

                if expandedCategory == nil {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DesignSystem.Colors.textTertiary)
                } else if let subID = slice.subcategoryObjectID,
                          let sub = findSubcategory(by: subID) {
                    Button {
                        lightHaptic()
                        onAddItem(sub)
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(slice.color)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add expense to \(slice.title)")
                }
            }
            .padding(DesignSystem.Spacing.md)
            .background(isHighlighted ? slice.color.opacity(0.10) : DesignSystem.Colors.surface)
            .cornerRadius(DesignSystem.CornerRadius.md)
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                    .stroke(
                        isHighlighted ? slice.color : DesignSystem.Colors.border,
                        lineWidth: isHighlighted ? 1.5 : 0.5
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Slice Computation

    private func makeCategorySlices() -> [BudgetGraphSlice] {
        guard !categories.isEmpty else { return [] }

        let entries: [(cat: BudgetCategory, budgetCents: Int64, spentCents: Int64, color: Color)] = categories.enumerated().map { idx, cat in
            let subs = subcategoriesByCategoryID[cat.objectID] ?? []
            let budget = liveBudgetStore.totalBudgetCents(for: subs)
            let spent = budgetManager.totalSpentCents(for: subs, in: period)
            let color = Color(hex: cat.color ?? "")
                ?? (Color(hex: Self.subcategoryPaletteHex[idx % Self.subcategoryPaletteHex.count]) ?? DesignSystem.Colors.accent)
            return (cat, budget, spent, color)
        }

        let totalCents = entries.reduce(Int64(0)) { $0 + $1.budgetCents }
        let weights = computeVisualWeights(amounts: entries.map(\.budgetCents))
        let totalWeight = weights.reduce(0, +)
        guard totalWeight > 0 else { return [] }

        let gapDegrees: Double = entries.count > 1 ? 2.2 : 0.0
        var cursor: Double = 0
        var slices: [BudgetGraphSlice] = []

        for (index, entry) in entries.enumerated() {
            let sweep = (weights[index] / totalWeight) * 360.0
            let start = cursor + (gapDegrees / 2.0)
            let end = max(start + 0.5, cursor + sweep - (gapDegrees / 2.0))
            cursor += sweep

            let sharePercent: Double = totalCents > 0
                ? (Double(entry.budgetCents) / Double(totalCents)) * 100.0
                : 0.0

            slices.append(
                BudgetGraphSlice(
                    id: "cat-\(entry.cat.objectID.uriRepresentation().absoluteString)",
                    title: entry.cat.displayName,
                    icon: (entry.cat.icon?.isEmpty == false) ? entry.cat.icon! : "folder.fill",
                    amountCents: entry.budgetCents,
                    spentCents: entry.spentCents,
                    sharePercent: sharePercent,
                    color: entry.color,
                    startAngle: .degrees(start),
                    endAngle: .degrees(end),
                    isZeroPlaceholder: totalCents > 0 && entry.budgetCents == 0,
                    categoryObjectID: entry.cat.objectID,
                    subcategoryObjectID: nil
                )
            )
        }

        return slices
    }

    private func makeSubcategorySlices(for category: BudgetCategory) -> [BudgetGraphSlice] {
        let subs = subcategoriesByCategoryID[category.objectID] ?? []
        guard !subs.isEmpty else { return [] }

        let entries: [(sub: BudgetSubcategory, budgetCents: Int64, spentCents: Int64, color: Color)] = subs.enumerated().map { idx, sub in
            let budget = liveBudgetStore.effectiveBudgetCents(for: sub)
            let spent = budgetManager.calculateTotalSpentCents(for: sub, in: period)
            let hex = Self.subcategoryPaletteHex[idx % Self.subcategoryPaletteHex.count]
            let color = Color(hex: hex) ?? DesignSystem.Colors.accent
            return (sub, budget, spent, color)
        }

        let totalCents = entries.reduce(Int64(0)) { $0 + $1.budgetCents }
        let weights = computeVisualWeights(amounts: entries.map(\.budgetCents))
        let totalWeight = weights.reduce(0, +)
        guard totalWeight > 0 else { return [] }

        let gapDegrees: Double = entries.count > 1 ? 2.4 : 0.0
        var cursor: Double = 0
        var slices: [BudgetGraphSlice] = []

        for (index, entry) in entries.enumerated() {
            let sweep = (weights[index] / totalWeight) * 360.0
            let start = cursor + (gapDegrees / 2.0)
            let end = max(start + 0.5, cursor + sweep - (gapDegrees / 2.0))
            cursor += sweep

            let sharePercent: Double = totalCents > 0
                ? (Double(entry.budgetCents) / Double(totalCents)) * 100.0
                : 0.0

            slices.append(
                BudgetGraphSlice(
                    id: "sub-\(entry.sub.objectID.uriRepresentation().absoluteString)",
                    title: entry.sub.displayName,
                    icon: (entry.sub.icon?.isEmpty == false) ? entry.sub.icon! : "tag",
                    amountCents: entry.budgetCents,
                    spentCents: entry.spentCents,
                    sharePercent: sharePercent,
                    color: entry.color,
                    startAngle: .degrees(start),
                    endAngle: .degrees(end),
                    isZeroPlaceholder: totalCents > 0 && entry.budgetCents == 0,
                    categoryObjectID: category.objectID,
                    subcategoryObjectID: entry.sub.objectID
                )
            )
        }

        return slices
    }

    /// Gives every item a visible slice while preserving proportional dominance for budgeted amounts.
    private func computeVisualWeights(amounts: [Int64]) -> [Double] {
        guard !amounts.isEmpty else { return [] }
        let total = amounts.reduce(Int64(0), +)
        if total <= 0 {
            return Array(repeating: 1.0, count: amounts.count)
        }

        let minSliceShare = min(0.045, 0.35 / Double(amounts.count))
        return amounts.map { cents in
            let proportional = Double(cents) / Double(total)
            return max(proportional, minSliceShare)
        }
    }

    // MARK: - Interactions & Burst Animations

    private func handleCircleTap(
        at point: CGPoint,
        center: CGPoint,
        diameter: CGFloat,
        slices: [BudgetGraphSlice]
    ) {
        let dx = point.x - center.x
        let dy = point.y - center.y
        let distance = hypot(dx, dy)
        let outerRadius = diameter / 2.0
        let innerRadius = outerRadius * 0.50

        // Tapping the center hub while in subcategory mode collapses back to all categories.
        if distance < innerRadius {
            if expandedCategoryID != nil {
                collapseToCategories()
            }
            return
        }

        guard distance <= outerRadius + 16 else { return }

        // Convert polar coordinates so 0 deg is at 12 o'clock and increases clockwise.
        var degrees = atan2(dy, dx) * 180.0 / .pi + 90.0
        if degrees < 0 { degrees += 360.0 }

        if let hit = slices.first(where: { degrees >= $0.startAngle.degrees && degrees <= $0.endAngle.degrees }) {
            handleSliceSelection(hit)
        }
    }

    private func handleSliceSelection(_ slice: BudgetGraphSlice) {
        if expandedCategoryID == nil, let categoryID = slice.categoryObjectID {
            burstOpenCategory(categoryID, color: slice.color)
        } else if let subID = slice.subcategoryObjectID {
            lightHaptic()
            withAnimation(.spring(response: 0.36, dampingFraction: 0.72)) {
                highlightedSubcategoryID = (highlightedSubcategoryID == subID) ? nil : subID
            }
        }
    }

    private func burstOpenCategory(_ categoryID: NSManagedObjectID, color: Color) {
        mediumHaptic()
        burstRippleColor = color
        burstRippleTrigger &+= 1

        // Brief outward burst impulse before blooming into the subcategory ring.
        withAnimation(.easeOut(duration: 0.14)) {
            burstScale = 1.09
            ringDrawProgress = 0.0
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) {
            withAnimation(.spring(response: 0.52, dampingFraction: 0.72)) {
                expandedCategoryID = categoryID
                highlightedSubcategoryID = nil
                burstScale = 1.0
                ringDrawProgress = 1.0
            }
        }
    }

    private func collapseToCategories() {
        lightHaptic()
        burstRippleColor = DesignSystem.Colors.accent
        burstRippleTrigger &+= 1

        withAnimation(.easeIn(duration: 0.12)) {
            burstScale = 0.90
            ringDrawProgress = 0.0
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) {
            withAnimation(.spring(response: 0.50, dampingFraction: 0.76)) {
                expandedCategoryID = nil
                highlightedSubcategoryID = nil
                burstScale = 1.0
                ringDrawProgress = 1.0
            }
        }
    }

    private func animateRingIn() {
        ringDrawProgress = 0.0
        withAnimation(.spring(response: 0.65, dampingFraction: 0.78)) {
            ringDrawProgress = 1.0
        }
    }

    private func findSubcategory(by objectID: NSManagedObjectID) -> BudgetSubcategory? {
        guard let category = expandedCategory else { return nil }
        return (subcategoriesByCategoryID[category.objectID] ?? []).first { $0.objectID == objectID }
    }
}
