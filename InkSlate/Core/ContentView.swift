import SwiftUI
import CoreData

// MARK: - Full Screen Cover Navigation Item
enum FullScreenCoverType: Identifiable, Equatable {
    case onboarding
    case paywall(MenuViewType?)

    var id: String {
        switch self {
        case .onboarding: return "onboarding"
        case .paywall(let feature): return "paywall_\(feature?.rawValue ?? "pro")"
        }
    }
}

// MARK: - Main Content View
struct ContentView: View {
    @State private var selectedView: MenuViewType = .items
    @EnvironmentObject var sharedStateManager: SharedStateManager
    @EnvironmentObject var subscription: SubscriptionService
    @Environment(\.managedObjectContext) private var viewContext
    @ObservedObject private var persistence = PersistenceController.shared
    @State private var hasAppliedInitialMainSection = false

    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding: Bool = false
    @State private var activeFullScreenCover: FullScreenCoverType?

    #if os(iOS)
    @State private var drawerDragOffset: CGFloat = 0
    @State private var isDraggingDrawer: Bool = false
    #endif

    #if os(macOS)
    @Binding var columnVisibility: NavigationSplitViewVisibility
  #endif

    #if os(macOS)
    init(columnVisibility: Binding<NavigationSplitViewVisibility> = .constant(.automatic)) {
        _columnVisibility = columnVisibility
    }
    #endif

    var body: some View {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
    }

    #if os(macOS)
    private var macBody: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            MacSidebarView(
                selectedView: $selectedView,
                onSelectMenu: selectMenu,
                onRequestUpgrade: { presentPaywall(for: $0) }
            )
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
        } detail: {
            macDetailContent
        }
        .overlay {
            if sharedStateManager.showSplashScreen {
                SplashScreenView {
                    sharedStateManager.hideSplashScreen()
                    presentOnboardingIfNeeded()
                }
                .transition(.opacity)
            }
        }
        .modifier(SharedContentModifiers(
            sharedStateManager: sharedStateManager,
            subscription: subscription,
            hasCompletedOnboarding: $hasCompletedOnboarding,
            activeFullScreenCover: $activeFullScreenCover,
            viewContext: viewContext,
            onAppearSetup: onAppearSetup,
            onPendingMenuChange: { menu in
                applyMenuSelection(menu)
                sharedStateManager.pendingMenuSelection = nil
            },
            onProChange: { isPro in
                if isPro {
                    if case .paywall(let feature) = activeFullScreenCover, let f = feature {
                        applyMenuSelection(f)
                    }
                }
            },
            confirmRemoteReset: confirmRemoteReset,
            dismissRemoteReset: dismissRemoteReset
        ))
    }

    private var macDetailContent: some View {
        // Keep the outer stack stable; remount only the feature so menu swaps stay fast
        // and features with their own stacks (Mind Maps, Places, Notes, …) drop pushed detail.
        NavigationStack {
            VStack(spacing: 0) {
                SyncBackupWarningBanner(persistence: persistence)
                MainContentView(
                    selectedView: selectedView,
                    onRequestUpgrade: { presentPaywall(for: $0) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(selectedView)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(sharedStateManager.showSplashScreen ? 0 : 1)
        .animation(.easeInOut(duration: 0.3), value: sharedStateManager.showSplashScreen)
    }
    #endif

    #if os(iOS)
    private var iosBody: some View {
        GeometryReader { proxy in
            let drawerWidth = min(320, proxy.size.width * 0.82)

            ZStack(alignment: .leading) {
                // Features maintain their own NavigationStacks internally.
                MainContentView(
                    selectedView: selectedView,
                    onRequestUpgrade: { presentPaywall(for: $0) }
                )
                .id(selectedView)
                .safeAreaInset(edge: .bottom) {
                    SyncBackupWarningBanner(persistence: persistence)
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 16, coordinateSpace: .local)
                        .onChanged { value in
                            guard sharedStateManager.navigationMenuStyle == .drawer,
                                  !sharedStateManager.isMenuOpen,
                                  !sharedStateManager.showSplashScreen else { return }
                            if !isDraggingDrawer {
                                guard value.startLocation.x < 24,
                                      value.startLocation.y > 100,
                                      value.translation.width > 20,
                                      abs(value.translation.width) > abs(value.translation.height) * 1.5 else {
                                    return
                                }
                                isDraggingDrawer = true
                            }
                            if isDraggingDrawer {
                                drawerDragOffset = max(0, min(drawerWidth, value.translation.width))
                            }
                        }
                        .onEnded { value in
                            guard isDraggingDrawer else { return }
                            isDraggingDrawer = false
                            if value.translation.width > 40 || value.predictedEndTranslation.width > 80 {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                                    sharedStateManager.isMenuOpen = true
                                    drawerDragOffset = 0
                                }
                            } else {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                                    sharedStateManager.isMenuOpen = false
                                    drawerDragOffset = 0
                                }
                            }
                        }
                )
                .opacity(sharedStateManager.showSplashScreen ? 0 : 1)
                .animation(.easeInOut(duration: 0.3), value: sharedStateManager.showSplashScreen)

                if sharedStateManager.showSplashScreen {
                    SplashScreenView {
                        sharedStateManager.hideSplashScreen()
                        presentOnboardingIfNeeded()
                    }
                    .transition(.opacity)
                }

                if !sharedStateManager.showSplashScreen {
                    if sharedStateManager.navigationMenuStyle == .radial {
                        FloatingRadialLauncher(
                            isMenuOpen: $sharedStateManager.isMenuOpen,
                            selectedView: $selectedView,
                            onSelectMenu: { selectMenu($0) }
                        )
                    } else {
                        drawerNavigationOverlay(drawerWidth: drawerWidth)
                    }
                }
            }
        }
        .modifier(SharedContentModifiers(
            sharedStateManager: sharedStateManager,
            subscription: subscription,
            hasCompletedOnboarding: $hasCompletedOnboarding,
            activeFullScreenCover: $activeFullScreenCover,
            viewContext: viewContext,
            onAppearSetup: onAppearSetup,
            onPendingMenuChange: { menu in
                applyMenuSelection(menu)
                sharedStateManager.pendingMenuSelection = nil
            },
            onProChange: { isPro in
                if isPro {
                    if case .paywall(let feature) = activeFullScreenCover, let f = feature {
                        applyMenuSelection(f)
                    }
                }
            },
            confirmRemoteReset: confirmRemoteReset,
            dismissRemoteReset: dismissRemoteReset
        ))
    }

    @ViewBuilder
    private func drawerNavigationOverlay(drawerWidth: CGFloat) -> some View {
        // Backdrop dimming (always in view tree to maintain stable ZStack layout)
        let isDrawerActive = sharedStateManager.isMenuOpen || isDraggingDrawer
        let backdropOpacity: Double = {
            if sharedStateManager.isMenuOpen {
                let dragFraction = max(0, min(1, 1.0 + (drawerDragOffset / drawerWidth)))
                return 0.38 * dragFraction
            } else if isDraggingDrawer {
                let dragFraction = max(0, min(1, drawerDragOffset / drawerWidth))
                return 0.38 * dragFraction
            } else {
                return 0
            }
        }()

        Color.black
            .opacity(backdropOpacity)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .allowsHitTesting(isDrawerActive)
            .onTapGesture {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                    sharedStateManager.isMenuOpen = false
                    drawerDragOffset = 0
                    isDraggingDrawer = false
                }
            }

        // Side Drawer Panel
        let currentOffset: CGFloat = {
            if sharedStateManager.isMenuOpen {
                return min(0, drawerDragOffset)
            } else {
                return -drawerWidth + max(0, drawerDragOffset)
            }
        }()

        SideDrawerMenuView(
            isDrawerOpen: $sharedStateManager.isMenuOpen,
            selectedView: $selectedView,
            onSelectMenu: { selectMenu($0) },
            onUpgradePro: { presentPaywall(for: $0) }
        )
        .frame(width: drawerWidth)
        .offset(x: currentOffset)
        .simultaneousGesture(
            DragGesture()
                .onChanged { value in
                    if sharedStateManager.isMenuOpen {
                        if value.translation.width < 0 {
                            isDraggingDrawer = true
                            drawerDragOffset = value.translation.width
                        }
                    }
                }
                .onEnded { value in
                    isDraggingDrawer = false
                    if sharedStateManager.isMenuOpen {
                        if value.translation.width < -45 || value.predictedEndTranslation.width < -90 {
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                                sharedStateManager.isMenuOpen = false
                                drawerDragOffset = 0
                            }
                        } else {
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                                drawerDragOffset = 0
                            }
                        }
                    }
                }
        )
        .ignoresSafeArea(edges: .vertical)
    }
    #endif

    private func onAppearSetup() {
        if !hasAppliedInitialMainSection {
            hasAppliedInitialMainSection = true
            selectedView = .items
        }
        if let menu = sharedStateManager.pendingMenuSelection {
            applyMenuSelection(menu)
            sharedStateManager.pendingMenuSelection = nil
        }
    }

    private func selectMenu(_ menu: MenuViewType) {
        if subscription.canAccess(menu) {
            selectedView = menu
        } else {
            presentPaywall(for: menu)
        }
    }

    private func applyMenuSelection(_ menu: MenuViewType) {
        if subscription.canAccess(menu) {
            selectedView = menu
        } else {
            presentPaywall(for: menu)
        }
    }

    private func presentPaywall(for feature: MenuViewType? = nil) {
        activeFullScreenCover = .paywall(feature)
    }

    private func confirmRemoteReset() {
        guard let token = sharedStateManager.pendingRemoteResetToken else { return }
        do {
            try FactoryResetService.shared.confirmRemoteReset(
                token: token,
                viewContext: viewContext,
                shared: sharedStateManager
            )
        } catch {
            ErrorHandlingService.shared.handleError(error, context: "Factory reset on this device")
        }
        sharedStateManager.pendingRemoteResetToken = nil
    }

    private func dismissRemoteReset() {
        if let token = sharedStateManager.pendingRemoteResetToken {
            FactoryResetService.shared.dismissRemoteReset(token: token)
        }
        sharedStateManager.pendingRemoteResetToken = nil
    }

    private func presentOnboardingIfNeeded() {
        guard !hasCompletedOnboarding else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            activeFullScreenCover = .onboarding
        }
    }
}

#if os(macOS)
private struct MacSidebarView: View {
    @Binding var selectedView: MenuViewType
    var onSelectMenu: (MenuViewType) -> Void
    var onRequestUpgrade: ((MenuViewType?) -> Void)? = nil
    @EnvironmentObject private var subscription: SubscriptionService
    @EnvironmentObject private var themeService: ThemeService
    @EnvironmentObject private var profileService: ProfileService
    @State private var menuItems: [MenuViewType] = []
    @State private var hiddenItems: Set<MenuViewType> = []

    private let userDefaults = UserDefaults.standard
    private let cloudStore = NSUbiquitousKeyValueStore.default
    private let menuOrderKey = "MenuOrder"
    private let hiddenMenuItemsKey = "HiddenMenuItems"

    private var mainSidebarItems: [MenuViewType] {
        MenuViewType.sidebarItems(
            from: menuItems,
            hidden: hiddenItems,
            pinHomeToTop: true,
            pinBottomItems: [.profile, .settings],
            includePinnedBottom: false
        )
    }

    private var footerSidebarItems: [MenuViewType] {
        [.profile, .settings].filter { !hiddenItems.contains($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            macProfileHeader
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 6)

            Divider()
                .opacity(0.3)

            List(selection: $selectedView) {
                Section("Workspace") {
                    ForEach(mainSidebarItems, id: \.self) { menu in
                        sidebarRow(for: menu)
                    }
                }
                if !footerSidebarItems.isEmpty {
                    Section {
                        ForEach(footerSidebarItems, id: \.self) { menu in
                            sidebarRow(for: menu)
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            if !subscription.isPro {
                Divider()
                    .opacity(0.3)
                proUpsellBanner
            }
        }
        .navigationTitle("InkSlate")
        .tint(themeService.accentColor)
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
        .onChange(of: selectedView) { _, newValue in
            if newValue.requiresPro && !subscription.isPro {
                onRequestUpgrade?(newValue)
            } else {
                onSelectMenu(newValue)
            }
        }
    }

    private var macProfileHeader: some View {
        Button {
            selectedView = .profile
            onSelectMenu(.profile)
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    if let image = profileService.userImage {
                        Image(platformImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 32, height: 32)
                            .clipShape(Circle())
                    } else {
                        Circle()
                            .fill(themeService.accentColor.opacity(0.14))
                            .frame(width: 32, height: 32)
                        Image(systemName: profileService.userIcon)
                            .font(.system(size: 15))
                            .foregroundStyle(themeService.accentColor)
                    }
                }
                .overlay(
                    Circle()
                        .stroke(themeService.accentColor.opacity(0.3), lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(profileService.userName.isEmpty ? "InkSlate" : profileService.userName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesignSystem.Colors.textPrimary)
                        .lineLimit(1)

                    HStack(spacing: 3) {
                        if subscription.isPro {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(themeService.accentColor)
                            Text("Pro Member")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(themeService.accentColor)
                        } else {
                            Text("Mindful Workspace")
                                .font(.system(size: 10.5))
                                .foregroundStyle(DesignSystem.Colors.textSecondary)
                        }
                    }
                }

                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selectedView == .profile ? themeService.accentColor.opacity(0.10) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var proUpsellBanner: some View {
        Button {
            onRequestUpgrade?(nil)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11))
                    .foregroundStyle(themeService.accentColor)

                Text("Unlock InkSlate Pro")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(DesignSystem.Colors.textPrimary)

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(DesignSystem.Colors.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(themeService.accentColor.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(themeService.accentColor.opacity(0.22), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func sidebarRow(for menu: MenuViewType) -> some View {
        Label {
            HStack {
                Text(menu.menuTitle)
                Spacer()
                if menu.requiresPro && !subscription.isPro {
                    HStack(spacing: 2) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 7.5))
                        Text("PRO")
                            .font(.system(size: 8.5, weight: .bold))
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(themeService.accentColor.opacity(0.14))
                    .foregroundStyle(themeService.accentColor)
                    .clipShape(Capsule())
                }
            }
        } icon: {
            Image(systemName: menu.icon)
        }
        .tag(menu)
    }

    private func loadMenuConfiguration() {
        cloudStore.synchronize()
        
        let menuOrder: [String]?
        if let cloudOrder = cloudStore.array(forKey: menuOrderKey) as? [String], !cloudOrder.isEmpty {
            menuOrder = cloudOrder
            // Persist cloud data back to UserDefaults for offline resilience
            userDefaults.set(cloudOrder, forKey: menuOrderKey)
        } else if let localOrder = userDefaults.array(forKey: menuOrderKey) as? [String], !localOrder.isEmpty {
            menuOrder = localOrder
            cloudStore.set(localOrder, forKey: menuOrderKey)
            cloudStore.synchronize()
        } else {
            menuOrder = nil
        }

        if let savedOrder = menuOrder {
            let orderedItems = savedOrder.compactMap { MenuViewType(rawValue: $0) }
            if orderedItems.isEmpty {
                menuItems = MenuViewType.allCases
            } else {
                // Reconcile: append any new MenuViewType cases not in the saved order
                let savedSet = Set(orderedItems)
                let newItems = MenuViewType.allCases.filter { !savedSet.contains($0) }
                menuItems = orderedItems + newItems
            }
        } else {
            menuItems = MenuViewType.allCases
        }

        let hiddenItemsData: [String]?
        if cloudStore.object(forKey: hiddenMenuItemsKey) != nil,
           let cloudHidden = cloudStore.array(forKey: hiddenMenuItemsKey) as? [String] {
            hiddenItemsData = cloudHidden
            userDefaults.set(cloudHidden, forKey: hiddenMenuItemsKey)
        } else if userDefaults.object(forKey: hiddenMenuItemsKey) != nil,
                  let localHidden = userDefaults.array(forKey: hiddenMenuItemsKey) as? [String] {
            hiddenItemsData = localHidden
            cloudStore.set(localHidden, forKey: hiddenMenuItemsKey)
            cloudStore.synchronize()
        } else {
            hiddenItemsData = nil
        }

        if let hiddenData = hiddenItemsData {
            var parsed = Set(hiddenData.compactMap { MenuViewType(rawValue: $0) })
            parsed.remove(.settings)
            hiddenItems = parsed
        } else {
            hiddenItems = []
        }
    }
}
#endif

private struct SharedContentModifiers: ViewModifier {
    @ObservedObject var sharedStateManager: SharedStateManager
    @ObservedObject var subscription: SubscriptionService
    @Binding var hasCompletedOnboarding: Bool
    @Binding var activeFullScreenCover: FullScreenCoverType?
    var viewContext: NSManagedObjectContext
    var onAppearSetup: () -> Void
    var onPendingMenuChange: (MenuViewType) -> Void
    var onProChange: (Bool) -> Void
    var confirmRemoteReset: () -> Void
    var dismissRemoteReset: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear(perform: onAppearSetup)
            .fullScreenCoverIfAvailable(item: $activeFullScreenCover) { cover in
                switch cover {
                case .onboarding:
                    OnboardingView {
                        hasCompletedOnboarding = true
                        activeFullScreenCover = nil
                    }
                    .interactiveDismissDisabled(true)
                case .paywall(let highlight):
                    PaywallView(highlightFeature: highlight)
                        .environmentObject(subscription)
                        .environmentObject(ThemeService.shared)
                }
            }
            .onChange(of: sharedStateManager.pendingMenuSelection) { _, newValue in
                guard let menu = newValue else { return }
                onPendingMenuChange(menu)
            }
            .onChange(of: subscription.isPro) { _, isPro in
                onProChange(isPro)
            }
            .alert("Erase this device?", isPresented: Binding(
                get: { sharedStateManager.pendingRemoteResetToken != nil },
                set: { if !$0 { sharedStateManager.pendingRemoteResetToken = nil } }
            )) {
                Button("Erase This Device", role: .destructive) { confirmRemoteReset() }
                Button("Not Now", role: .cancel) { dismissRemoteReset() }
            } message: {
                Text("InkSlate was factory reset on another one of your devices. Do you also want to permanently erase all InkSlate data on this device? This cannot be undone.")
            }
            .withErrorHandling()
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: .inkSlateOpenSettings)) { _ in
                if case .paywall = activeFullScreenCover {
                    activeFullScreenCover = nil
                }
            }
            #endif
    }
}

// MARK: - Main Content Container
struct MainContentView: View {
    let selectedView: MenuViewType
    var onRequestUpgrade: (MenuViewType) -> Void = { _ in }

    @EnvironmentObject private var subscription: SubscriptionService

    var body: some View {
        Group {
            if selectedView.requiresPro && !subscription.isPro {
                ProLockedFeatureView(feature: selectedView) {
                    onRequestUpgrade(selectedView)
                }
            } else {
                moduleContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.2), value: subscription.isPro)
    }

    @ViewBuilder
    private var moduleContent: some View {
        switch selectedView {
            case .items:
                ItemsListView()
            case .notes:
                NotesListView()
            case .mindMaps:
                MindMapListView()
            case .journal:
                BookshelfView()
            case .todo:
                TodoMainView()
            case .budget:
                BudgetMainView()
            case .recipes:
            RecipeTabView()
            case .places:
                PlacesMainView()
            case .quotes:
                ModernQuotesMainView()
            case .calendar:
                CalendarMainView()
            case .wantToWatch:
                WantToWatchMainView()
            case .settings:
                SettingsView()
            case .profile:
                ProfileMainView()
        }
    }
}

#Preview {
    ContentView()
        .environment(\.managedObjectContext, PersistenceController.shared.container.viewContext)
        .environmentObject(SharedStateManager.shared)
        .environmentObject(ThemeService.shared)
        .environmentObject(SubscriptionService.shared)
}
