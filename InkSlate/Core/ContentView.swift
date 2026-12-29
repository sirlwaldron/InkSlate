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
    private let persistence = PersistenceController.shared
    @State private var hasAppliedInitialMainSection = false

    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding: Bool = false
    @State private var activeFullScreenCover: FullScreenCoverType?

    #if os(iOS)
    @State private var drawerDragOffset: CGFloat = 0
    @State private var isDraggingDrawer: Bool = false
    #endif

    #if os(macOS)
    @Binding var columnVisibility: NavigationSplitViewVisibility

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
                isDisabled: sharedStateManager.isResettingData,
                onSelectMenu: selectMenu,
                onRequestUpgrade: { presentPaywall(for: $0) }
            )
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
        } detail: {
            macDetailContent
        }
        .overlay {
            if sharedStateManager.showSplashScreen && !sharedStateManager.isResettingData {
                SplashScreenView {
                    sharedStateManager.hideSplashScreen()
                    presentOnboardingIfNeeded()
                    processPendingMenuSelectionIfReady()
                }
                .transition(.opacity)
            }
        }
        .modifier(SharedContentModifiers(
            sharedStateManager: sharedStateManager,
            subscription: subscription,
            hasCompletedOnboarding: $hasCompletedOnboarding,
            activeFullScreenCover: $activeFullScreenCover,
            onAppearSetup: onAppearSetup,
            onPendingMenuChange: { _ in
                processPendingMenuSelectionIfReady()
            },
            onResetGenerationChange: {
                selectedView = .items
            },
            onOnboardingFinished: {
                processPendingMenuSelectionIfReady()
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
        // Feature views manage their own NavigationStacks (Settings & Profile are wrapped inside
        // MainContentView), avoiding nested NavigationStacks on macOS.
        VStack(spacing: 0) {
            if sharedStateManager.isResettingData {
                FactoryResetProgressView()
            } else {
                SyncBackupWarningBanner(persistence: persistence)
                MainContentView(
                    selectedView: selectedView,
                    onRequestUpgrade: { presentPaywall(for: $0) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(sharedStateManager.resetGenerationID)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(sharedStateManager.showSplashScreen && !sharedStateManager.isResettingData ? 0 : 1)
        .animation(.easeInOut(duration: 0.25), value: sharedStateManager.showSplashScreen)
    }
    #endif

    #if os(iOS)
    private var iosBody: some View {
        GeometryReader { proxy in
            let drawerWidth = min(320, proxy.size.width * 0.82)

            ZStack(alignment: .leading) {
                if sharedStateManager.isResettingData {
                    FactoryResetProgressView()
                } else {
                    // Features maintain their own NavigationStacks internally (Settings & Profile
                    // are wrapped in NavigationStack inside MainContentView).
                    MainContentView(
                        selectedView: selectedView,
                        onRequestUpgrade: { presentPaywall(for: $0) }
                    )
                    .id(sharedStateManager.resetGenerationID)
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
                                    guard value.startLocation.x < 20,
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
                    .animation(.easeInOut(duration: 0.25), value: sharedStateManager.showSplashScreen)
                }

                if sharedStateManager.showSplashScreen && !sharedStateManager.isResettingData {
                    SplashScreenView {
                        sharedStateManager.hideSplashScreen()
                        presentOnboardingIfNeeded()
                        processPendingMenuSelectionIfReady()
                    }
                    .transition(.opacity)
                }

                if !sharedStateManager.showSplashScreen && !sharedStateManager.isResettingData {
                    if sharedStateManager.navigationMenuStyle == .radial {
                        FloatingRadialLauncher(
                            isMenuOpen: $sharedStateManager.isMenuOpen,
                            selectedView: $selectedView,
                            onSelectMenu: { selectMenu($0) }
                        )
                    } else {
                        drawerNavigationOverlay(
                            drawerWidth: drawerWidth,
                            safeAreaInsets: proxy.safeAreaInsets
                        )
                    }
                }
            }
        }
        .modifier(SharedContentModifiers(
            sharedStateManager: sharedStateManager,
            subscription: subscription,
            hasCompletedOnboarding: $hasCompletedOnboarding,
            activeFullScreenCover: $activeFullScreenCover,
            onAppearSetup: onAppearSetup,
            onPendingMenuChange: { _ in
                processPendingMenuSelectionIfReady()
            },
            onResetGenerationChange: {
                selectedView = .items
            },
            onOnboardingFinished: {
                processPendingMenuSelectionIfReady()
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
    private func drawerNavigationOverlay(drawerWidth: CGFloat, safeAreaInsets: EdgeInsets) -> some View {
        // Accessible corner button so VoiceOver / Switch Control users and pushed NavigationStack
        // views can always open the side drawer without relying solely on an edge swipe.
        if !sharedStateManager.isMenuOpen && !isDraggingDrawer {
            VStack {
                Spacer()
                HStack {
                    Button {
                        lightHaptic()
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                            sharedStateManager.isMenuOpen = true
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(DesignSystem.Colors.textPrimary)
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(
                                Circle()
                                    .strokeBorder(DesignSystem.Colors.border, lineWidth: 0.8)
                            )
                            .shadow(color: DesignSystem.Shadows.medium, radius: 8, x: 0, y: 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open menu")
                    .accessibilityHint("Opens InkSlate navigation drawer")
                    .padding(.leading, 16)
                    .padding(.bottom, max(safeAreaInsets.bottom, 12) + 12)
                    Spacer()
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .transition(.opacity)
        }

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
            safeAreaInsets: safeAreaInsets,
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
        processPendingMenuSelectionIfReady()
    }

    /// Processes notification / command deep links only once splash, onboarding, and any
    /// active factory reset are finished so modals never collide.
    private func processPendingMenuSelectionIfReady() {
        guard !sharedStateManager.showSplashScreen,
              !sharedStateManager.isResettingData,
              hasCompletedOnboarding,
              activeFullScreenCover != .onboarding else {
            return
        }
        guard let menu = sharedStateManager.pendingMenuSelection else { return }
        sharedStateManager.pendingMenuSelection = nil
        sharedStateManager.isMenuOpen = false
        applyMenuSelection(menu)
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
        sharedStateManager.startRemoteFactoryReset(token: token, viewContext: viewContext)
    }

    private func dismissRemoteReset() {
        if let token = sharedStateManager.pendingRemoteResetToken {
            FactoryResetService.shared.dismissRemoteReset(token: token)
        }
        sharedStateManager.pendingRemoteResetToken = nil
    }

    private func presentOnboardingIfNeeded() {
        guard !hasCompletedOnboarding, !sharedStateManager.isResettingData else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard !hasCompletedOnboarding, !sharedStateManager.isResettingData else { return }
            activeFullScreenCover = .onboarding
        }
    }
}

private struct FactoryResetProgressView: View {
    var body: some View {
        VStack(spacing: DesignSystem.Spacing.lg) {
            ProgressView()
                .controlSize(.large)
            Text("Resetting InkSlate…")
                .font(DesignSystem.Typography.title3)
                .fontWeight(.semibold)
                .foregroundStyle(DesignSystem.Colors.textPrimary)
            Text("Erasing local data, preferences, and cached photos.")
                .font(DesignSystem.Typography.callout)
                .foregroundStyle(DesignSystem.Colors.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, DesignSystem.Spacing.xxl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignSystem.Colors.background.ignoresSafeArea())
    }
}

#if os(macOS)
private struct MacSidebarView: View {
    @Binding var selectedView: MenuViewType
    var isDisabled: Bool = false
    var onSelectMenu: (MenuViewType) -> Void
    var onRequestUpgrade: ((MenuViewType?) -> Void)? = nil
    @EnvironmentObject private var subscription: SubscriptionService
    @EnvironmentObject private var themeService: ThemeService
    @EnvironmentObject private var profileService: ProfileService
    @State private var menuItems: [MenuViewType] = []
    @State private var hiddenItems: Set<MenuViewType> = []

    private let cloudStore = NSUbiquitousKeyValueStore.default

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

    /// Intercepts Pro-locked sidebar clicks before mutating `selectedView` so the user's
    /// active workspace is never destroyed when opening the Paywall.
    private var sidebarSelectionBinding: Binding<MenuViewType> {
        Binding(
            get: { selectedView },
            set: { newValue in
                guard !isDisabled else { return }
                if newValue.requiresPro && !subscription.isPro {
                    onRequestUpgrade?(newValue)
                } else if newValue != selectedView {
                    onSelectMenu(newValue)
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            macProfileHeader
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 6)

            Divider()
                .opacity(0.3)

            List(selection: sidebarSelectionBinding) {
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
        .disabled(isDisabled)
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
    }

    private var macProfileHeader: some View {
        Button {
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
        let config = MenuViewType.loadMenuConfiguration()
        menuItems = config.orderedItems
        hiddenItems = config.hiddenItems
    }
}
#endif

private struct SharedContentModifiers: ViewModifier {
    @ObservedObject var sharedStateManager: SharedStateManager
    @ObservedObject var subscription: SubscriptionService
    @Binding var hasCompletedOnboarding: Bool
    @Binding var activeFullScreenCover: FullScreenCoverType?
    var onAppearSetup: () -> Void
    var onPendingMenuChange: (MenuViewType) -> Void
    var onResetGenerationChange: () -> Void
    var onOnboardingFinished: () -> Void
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
                        onOnboardingFinished()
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
            .onChange(of: sharedStateManager.resetGenerationID) { _, _ in
                onResetGenerationChange()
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
                Text("InkSlate was factory reset on another one of your devices. If iCloud Sync is enabled, your synced records may already be deleting. Confirm to also erase local data, settings, and cached photos on this device. This cannot be undone.")
            }
            .alert("Factory reset", isPresented: Binding(
                get: { sharedStateManager.factoryResetErrorMessage != nil },
                set: { if !$0 { sharedStateManager.factoryResetErrorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { sharedStateManager.factoryResetErrorMessage = nil }
            } message: {
                Text(sharedStateManager.factoryResetErrorMessage ?? "")
            }
            .alert("Factory reset complete", isPresented: Binding(
                get: { sharedStateManager.factoryResetCompletionMessage != nil },
                set: {
                    if !$0 && sharedStateManager.factoryResetCompletionMessage != nil {
                        sharedStateManager.factoryResetCompletionMessage = nil
                        sharedStateManager.resetToDefaults()
                    }
                }
            )) {
                Button("OK", role: .cancel) {
                    sharedStateManager.factoryResetCompletionMessage = nil
                    sharedStateManager.resetToDefaults()
                }
            } message: {
                Text(sharedStateManager.factoryResetCompletionMessage ?? "")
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
            NavigationStack {
                SettingsView()
            }
        case .profile:
            NavigationStack {
                ProfileMainView()
            }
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
