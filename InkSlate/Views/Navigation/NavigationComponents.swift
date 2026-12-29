import SwiftUI
import Foundation

// MARK: - Navigation Types
enum NavigationMenuStyle: String, CaseIterable, Identifiable {
    case radial = "radial"
    case drawer = "drawer"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .radial: return "Radial Dial"
        case .drawer: return "Side Drawer"
        }
    }

    var subtitle: String {
        switch self {
        case .radial: return "Circular dial launcher in corner"
        case .drawer: return "Swipe from left edge or tap menu button"
        }
    }

    var icon: String {
        switch self {
        case .radial: return "circle.grid.cross.fill"
        case .drawer: return "sidebar.left"
        }
    }
}

struct MenuConfiguration: Equatable {
    var orderedItems: [MenuViewType]
    var hiddenItems: Set<MenuViewType>
}

enum MenuViewType: String, CaseIterable, Identifiable {
    case wantToWatch = "Want to Watch"
    case notes = "Notes"
    case mindMaps = "Mind Maps"
    case journal = "Journal"
    case todo = "To-Do"
    case budget = "Budget"
    case recipes = "Recipes"
    case places = "Places"
    case settings = "Settings"
    case calendar = "Calendar"
    case items = "Home"
    case quotes = "Quotes"
    case profile = "Profile"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .items: return "house.fill"
        case .notes: return "note.text"
        case .mindMaps: return "brain.head.profile"
        case .journal: return "book.closed"
        case .todo: return "checklist"
        case .budget: return "chart.pie.fill"
        case .recipes: return "fork.knife"
        case .places: return "mappin.and.ellipse"
        case .quotes: return "quote.bubble"
        case .calendar: return "calendar"
        case .wantToWatch: return "tv"
        case .settings: return "gear"
        case .profile: return "person.fill"
        }
    }

    var menuTitle: String {
        switch self {
        case .wantToWatch: return "Watchlist"
        default: return rawValue
        }
    }

    static let menuOrderKey = "MenuOrder"
    static let hiddenMenuItemsKey = "HiddenMenuItems"

    /// Single shared loader for menu order and visibility used by macOS Sidebar, Radial Launcher,
    /// Side Drawer, and Menu Reorder. Deduplicates saved entries and reconciles newly added modules.
    static func loadMenuConfiguration() -> MenuConfiguration {
        let userDefaults = UserDefaults.standard
        let cloudStore = NSUbiquitousKeyValueStore.default

        let savedOrderRaw: [String]?
        if let cloudOrder = cloudStore.array(forKey: menuOrderKey) as? [String], !cloudOrder.isEmpty {
            savedOrderRaw = cloudOrder
            userDefaults.set(cloudOrder, forKey: menuOrderKey)
        } else if let localOrder = userDefaults.array(forKey: menuOrderKey) as? [String], !localOrder.isEmpty {
            savedOrderRaw = localOrder
            cloudStore.set(localOrder, forKey: menuOrderKey)
        } else {
            savedOrderRaw = nil
        }

        let orderedItems: [MenuViewType]
        if let savedOrderRaw {
            var unique: [MenuViewType] = []
            var seen = Set<MenuViewType>()
            for raw in savedOrderRaw {
                if let item = MenuViewType(rawValue: raw), seen.insert(item).inserted {
                    unique.append(item)
                }
            }
            for item in MenuViewType.allCases where seen.insert(item).inserted {
                unique.append(item)
            }
            orderedItems = unique.isEmpty ? MenuViewType.allCases : unique
        } else {
            orderedItems = MenuViewType.allCases
        }

        let savedHiddenRaw: [String]?
        if cloudStore.object(forKey: hiddenMenuItemsKey) != nil,
           let cloudHidden = cloudStore.array(forKey: hiddenMenuItemsKey) as? [String] {
            savedHiddenRaw = cloudHidden
            userDefaults.set(cloudHidden, forKey: hiddenMenuItemsKey)
        } else if userDefaults.object(forKey: hiddenMenuItemsKey) != nil,
                  let localHidden = userDefaults.array(forKey: hiddenMenuItemsKey) as? [String] {
            savedHiddenRaw = localHidden
            cloudStore.set(localHidden, forKey: hiddenMenuItemsKey)
        } else {
            savedHiddenRaw = nil
        }

        var hiddenSet = Set((savedHiddenRaw ?? []).compactMap { MenuViewType(rawValue: $0) })
        hiddenSet.remove(.settings)

        return MenuConfiguration(orderedItems: orderedItems, hiddenItems: hiddenSet)
    }

    static func saveMenuConfiguration(orderedItems: [MenuViewType], hiddenItems: Set<MenuViewType>) {
        var seen = Set<MenuViewType>()
        var deduplicatedOrder: [MenuViewType] = []
        for item in orderedItems where seen.insert(item).inserted {
            deduplicatedOrder.append(item)
        }
        for item in MenuViewType.allCases where seen.insert(item).inserted {
            deduplicatedOrder.append(item)
        }

        var sanitizedHidden = hiddenItems
        sanitizedHidden.remove(.settings)

        let orderStrings = deduplicatedOrder.map(\.rawValue)
        let hiddenStrings = Array(sanitizedHidden).map(\.rawValue)

        let cloudStore = NSUbiquitousKeyValueStore.default
        cloudStore.set(orderStrings, forKey: menuOrderKey)
        cloudStore.set(hiddenStrings, forKey: hiddenMenuItemsKey)

        let userDefaults = UserDefaults.standard
        userDefaults.set(orderStrings, forKey: menuOrderKey)
        userDefaults.set(hiddenStrings, forKey: hiddenMenuItemsKey)

        NotificationCenter.default.post(name: .inkSlateMenuConfigurationChanged, object: nil)
    }

    /// Visible sidebar / launcher items, optionally pinning Home first and footer items last (macOS sidebar).
    static func sidebarItems(
        from order: [MenuViewType],
        hidden: Set<MenuViewType>,
        pinHomeToTop: Bool,
        pinBottomItems: [MenuViewType] = [],
        includePinnedBottom: Bool = true
    ) -> [MenuViewType] {
        let base = order.isEmpty ? allCases : order
        var visible = base.filter { !hidden.contains($0) }

        if pinHomeToTop {
            visible.removeAll { $0 == .items }
        }
        if !pinBottomItems.isEmpty {
            let bottomSet = Set(pinBottomItems)
            visible.removeAll { bottomSet.contains($0) }
        }

        var result: [MenuViewType] = []
        if pinHomeToTop, !hidden.contains(.items) {
            result.append(.items)
        }
        result.append(contentsOf: visible)
        if includePinnedBottom {
            for item in pinBottomItems where !hidden.contains(item) {
                result.append(item)
            }
        }
        return result
    }
}

// MARK: - Radial Launcher Components
struct RadialLauncherButton: View {
    @Binding var isMenuOpen: Bool
    @Binding var isHovering: Bool

    var body: some View {
        Button(action: {
            withAnimation(.easeInOut(duration: 0.25)) {
                isMenuOpen.toggle()
            }
        }) {
            ModernMenuLogo(isMenuOpen: isMenuOpen)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .scaleEffect(isHovering ? 1.08 : 1.0)
        .opacity(isHovering ? 0.8 : 1.0)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.2)) {
                isHovering = hovering
            }
        }
        .buttonStyle(PlainButtonStyle())
        .accessibilityLabel(isMenuOpen ? "Close menu" : "Open menu")
        .accessibilityHint("Opens InkSlate navigation menu")
    }
}

/// Static ambient logo when idle (zero background TimelineView battery drain), smoothly
/// animating only when `isMenuOpen` changes and respecting Reduce Motion.
private struct ModernMenuLogo: View {
    let isMenuOpen: Bool
    @EnvironmentObject private var themeService: ThemeService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let accent = themeService.accentColor
        let isActive = scenePhase == .active
        let squareAngle: Angle = (isMenuOpen && !reduceMotion) ? .degrees(45) : .zero

        ZStack {
            Circle()
                .fill(accent.opacity(isMenuOpen ? 0.24 : 0.18))
                .frame(width: 34, height: 34)
                .scaleEffect(isMenuOpen ? 0.94 : 1.0)
                .overlay(
                    Circle()
                        .stroke(
                            accent.opacity(isMenuOpen ? 0.44 : 0.32),
                            lineWidth: 1
                        )
                )

            Circle()
                .fill(Color.primary.opacity(isActive ? 0.08 : 0.05))
                .frame(width: 25, height: 25)
                .overlay(
                    Circle()
                        .stroke(accent.opacity(0.32), lineWidth: 0.8)
                )

            RoundedRectangle(cornerRadius: isMenuOpen ? 4 : 5, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color.black.opacity(0.92),
                            Color.black.opacity(0.76)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: isMenuOpen ? 15 : 13, height: isMenuOpen ? 15 : 13)
                .rotationEffect(squareAngle)
                .overlay(
                    RoundedRectangle(cornerRadius: isMenuOpen ? 4 : 5, style: .continuous)
                        .stroke(Color.white.opacity(0.20), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.20), radius: 3, x: 0, y: 1.5)

            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(DesignSystem.Colors.surface.opacity(0.80))
                .frame(width: 6, height: 6)
                .rotationEffect(-squareAngle)
        }
        .padding(5)
        .scaleEffect(isMenuOpen ? 0.96 : 1.0)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82), value: isMenuOpen)
        .accessibilityHidden(true)
    }
}

// MARK: - Backwards-compatible alias
struct MenuLauncherButton: View {
    @Binding var isMenuOpen: Bool
    @Binding var isHovering: Bool

    var body: some View {
        RadialLauncherButton(isMenuOpen: $isMenuOpen, isHovering: $isHovering)
    }
}

@available(*, deprecated, renamed: "MenuLauncherButton")
struct HamburgerMenuButton: View {
    @Binding var isMenuOpen: Bool
    @Binding var isHovering: Bool

    var body: some View {
        MenuLauncherButton(isMenuOpen: $isMenuOpen, isHovering: $isHovering)
    }
}

// MARK: - Menu Item Component
struct MenuItem: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 20)
                .foregroundColor(isSelected ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textPrimary)

            Text(title)
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(isSelected ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textPrimary)

            Spacer()
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.accentColor : (isHovering ? Color.accentColor.opacity(0.1) : Color.clear))
        )
        .scaleEffect(isHovering ? 1.02 : 1.0)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.2)) {
                isHovering = hovering
            }
        }
        .onTapGesture {
            action()
        }
    }
}

private struct RadialLauncherItemButton: View {
    let viewType: MenuViewType
    let isSelected: Bool
    let isLocked: Bool
    let action: () -> Void
    @State private var isHovering = false
    @EnvironmentObject private var themeService: ThemeService

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Circle()
                    .fill(isSelected ? AnyShapeStyle(themeService.accentColor) : AnyShapeStyle(.ultraThinMaterial))
                    .overlay(
                        Circle().strokeBorder(
                            isSelected
                                ? Color.white.opacity(0.38)
                                : themeService.accentColor.opacity(isLocked ? 0.28 : 0.48),
                            lineWidth: isSelected ? 1.1 : 1.35
                        )
                    )
                    .shadow(color: DesignSystem.Shadows.small, radius: 8, x: 0, y: 4)
                    .frame(width: 42, height: 42)
                    .overlay {
                        Image(systemName: viewType.icon)
                            .symbolRenderingMode(.hierarchical)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(isSelected ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textPrimary.opacity(isLocked ? 0.72 : 1))
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if isLocked {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(DesignSystem.Colors.textInverse)
                                .padding(4)
                                .background(Circle().fill(themeService.accentColor))
                                .offset(x: 4, y: 4)
                        }
                    }

                HStack(spacing: 3) {
                    Text(viewType.menuTitle)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DesignSystem.Colors.textPrimary.opacity(0.98))
                    if isLocked {
                        ProFeatureBadge(compact: true)
                    }
                }
                .shadow(color: DesignSystem.Shadows.medium, radius: 2, x: 0, y: 1)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 64)
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovering ? 1.06 : 1.0)
        .opacity(isHovering ? 0.9 : 1.0)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovering = hovering
            }
        }
        .accessibilityLabel(Text(isLocked ? "\(viewType.menuTitle), Pro feature" : viewType.menuTitle))
    }
}

struct FloatingRadialLauncher: View {
    @Binding var isMenuOpen: Bool
    @Binding var selectedView: MenuViewType
    var onSelectMenu: (MenuViewType) -> Void
    @EnvironmentObject private var subscription: SubscriptionService
    @State private var visibleMenuItems: [MenuViewType] = []
    @State private var hiddenItems: Set<MenuViewType> = []
    @State private var isHovering = false
    @State private var bloom: Bool = false
    @State private var presented: Bool = false
    @State private var isClosing: Bool = false
    @State private var closeGeneration: Int = 0

    private let cloudStore = NSUbiquitousKeyValueStore.default

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let safeBottom = proxy.safeAreaInsets.bottom
            let items = radialItems()
            let buttonSize: CGFloat = 56
            let margin: CGFloat = 16

            let unclamped = CGPoint(
                x: size.width / 2,
                y: size.height - safeBottom - 64
            )
            let buttonCenter = CGPoint(
                x: min(max(unclamped.x, margin + buttonSize / 2), size.width - margin - buttonSize / 2),
                y: min(max(unclamped.y, margin + buttonSize / 2), size.height - margin - buttonSize / 2)
            )

            // Clamp outer radius to available width so buttons never clip in Slide Over or narrow screens.
            let maxHorizRadius = max(60, size.width / 2 - 44)
            let outerRadius = min(max(size.width, size.height) * 0.21, 198, maxHorizRadius)
            let innerRadius = min(max(outerRadius * 0.58, 64), max(48, outerRadius - 46))

            let anglePadDeg: CGFloat = 9

            ZStack {
                if size.width > 1, size.height > 1 {
                    launcherContent(
                        size: size,
                        items: items,
                        buttonSize: buttonSize,
                        buttonCenter: buttonCenter,
                        outerRadius: outerRadius,
                        innerRadius: innerRadius,
                        anglePadDeg: anglePadDeg
                    )
                }
            }
            .onAppear {
                loadMenuConfiguration()
            }
            .onReceive(
                NotificationCenter.default
                    .publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)
                    .filter { ($0.object as? NSUbiquitousKeyValueStore) === cloudStore }
                    .receive(on: DispatchQueue.main)
            ) { _ in
                loadMenuConfiguration()
            }
            .onReceive(
                NotificationCenter.default
                    .publisher(for: .inkSlateMenuConfigurationChanged)
                    .receive(on: DispatchQueue.main)
            ) { _ in
                loadMenuConfiguration()
            }
            .onChange(of: isMenuOpen) { _, open in
                if open {
                    openWithBloom()
                } else {
                    closeWithSuckBack(external: true)
                }
            }
        }
    }

    @ViewBuilder
    private func launcherContent(
        size: CGSize,
        items: [MenuViewType],
        buttonSize: CGFloat,
        buttonCenter: CGPoint,
        outerRadius: CGFloat,
        innerRadius: CGFloat,
        anglePadDeg: CGFloat
    ) -> some View {
        ZStack {
            if presented {
                Color.black.opacity(0.10)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        closeWithSuckBack()
                    }
                    .transition(.opacity)
            }

            if presented {
                let layout = flowerLayout(items)

                ForEach(Array(layout.enumerated()), id: \.element.viewType) { idx, entry in
                    let pOpen = arcPosition(
                        index: entry.index,
                        count: entry.count,
                        center: buttonCenter,
                        radius: entry.ring == .outer ? outerRadius : innerRadius,
                        startDegrees: 0 + anglePadDeg,
                        endDegrees: 180 - anglePadDeg
                    )
                    let p = bloom ? pOpen : buttonCenter

                    RadialLauncherItemButton(
                        viewType: entry.viewType,
                        isSelected: selectedView == entry.viewType,
                        isLocked: entry.viewType.requiresPro && !subscription.isPro
                    ) {
                        onSelectMenu(entry.viewType)
                        closeWithSuckBack()
                    }
                    .position(p)
                    .animation(
                        .spring(response: 0.26, dampingFraction: 0.86)
                            .delay(Double(idx) * 0.010),
                        value: bloom
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
            }

            RadialLauncherButton(isMenuOpen: $isMenuOpen, isHovering: $isHovering)
                .frame(width: buttonSize, height: buttonSize)
                .background(
                    Circle()
                        .fill(DesignSystem.Colors.surface)
                        .shadow(color: DesignSystem.Shadows.small, radius: 12, x: 0, y: 8)
                )
                .clipShape(Circle())
                .position(buttonCenter)
        }
    }

    private func openWithBloom() {
        closeGeneration &+= 1
        isClosing = false
        if !presented {
            presented = true
        }
        bloom = false
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            bloom = true
        }
        if !isMenuOpen {
            isMenuOpen = true
        }
    }

    private func closeWithSuckBack(external: Bool = false) {
        guard !isClosing else { return }
        guard presented || bloom || (!external && isMenuOpen) else { return }
        isClosing = true
        closeGeneration &+= 1
        let generation = closeGeneration
        withAnimation(.spring(response: 0.22, dampingFraction: 0.92)) {
            bloom = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            guard closeGeneration == generation else { return }
            isClosing = false
            presented = false
            if !external {
                isMenuOpen = false
            }
        }
    }

    private func loadMenuConfiguration() {
        let config = MenuViewType.loadMenuConfiguration()
        hiddenItems = config.hiddenItems
        visibleMenuItems = config.orderedItems.filter { !config.hiddenItems.contains($0) }
    }

    private func radialItems() -> [MenuViewType] {
        let base = visibleMenuItems.isEmpty ? MenuViewType.allCases : visibleMenuItems
        return base.filter { !hiddenItems.contains($0) }
    }

    private func arcPosition(
        index: Int,
        count: Int,
        center: CGPoint,
        radius: CGFloat,
        startDegrees: CGFloat,
        endDegrees: CGFloat
    ) -> CGPoint {
        guard count > 0 else { return center }
        if count == 1 {
            return CGPoint(x: center.x, y: center.y - radius)
        }

        let start = startDegrees * CGFloat.pi / 180
        let end = endDegrees * CGFloat.pi / 180
        let step = (end - start) / CGFloat(count - 1)
        let angle = start + (CGFloat(index) * step)

        return CGPoint(
            x: center.x + cos(angle) * radius,
            y: center.y - sin(angle) * radius
        )
    }

    private enum Ring {
        case outer
        case inner
    }

    private struct FlowerEntry {
        let viewType: MenuViewType
        let ring: Ring
        let index: Int
        let count: Int
    }

    private func flowerLayout(_ items: [MenuViewType]) -> [FlowerEntry] {
        if items.isEmpty { return [] }
        if items.count <= 6 {
            return items.enumerated().map { idx, vt in
                FlowerEntry(viewType: vt, ring: .outer, index: idx, count: items.count)
            }
        }

        var outerCount = Int(ceil(Double(items.count) * 0.55))
        outerCount = min(max(outerCount, 1), items.count - 1)
        let innerCount = items.count - outerCount

        let outer = items.prefix(outerCount).enumerated().map { idx, vt in
            FlowerEntry(viewType: vt, ring: .outer, index: idx, count: outerCount)
        }

        let inner = items.suffix(innerCount).enumerated().map { idx, vt in
            FlowerEntry(viewType: vt, ring: .inner, index: idx, count: max(innerCount, 1))
        }

        return Array(outer) + Array(inner)
    }
}
