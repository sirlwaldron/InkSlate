import SwiftUI
import Combine
import CoreData
import os

// MARK: - Shared State Manager
@MainActor
final class SharedStateManager: ObservableObject {
    static let shared = SharedStateManager()

    let loadingManager = LoadingStateManager()
    let autoSaveManager = AutoSaveManager()

    @Published var showSplashScreen = true
    @Published var isMenuOpen = false

    /// Set to `true` while a local or remote Factory Reset is tearing down Core Data so
    /// `ContentView` unmounts all live `@FetchRequest` views before `viewContext.reset()`.
    @Published var isResettingData = false
    /// Bumped after every completed Factory Reset to force a clean remount of the root workspace.
    @Published var resetGenerationID = UUID()
    @Published var factoryResetCompletionMessage: String?
    @Published var factoryResetErrorMessage: String?

    private let menuStyleKey = "NavigationMenuStyle"
    private let log = Logger(subsystem: "com.lucas.InkSlateNew", category: "SharedState")
    private var suppressStylePersistence = false
    private var cloudStoreObserver: NSObjectProtocol?

    @Published var navigationMenuStyle: NavigationMenuStyle {
        didSet {
            if isMenuOpen {
                isMenuOpen = false
            }
            guard !suppressStylePersistence else { return }
            UserDefaults.standard.set(navigationMenuStyle.rawValue, forKey: menuStyleKey)
            NSUbiquitousKeyValueStore.default.set(navigationMenuStyle.rawValue, forKey: menuStyleKey)
        }
    }

    @Published var pendingMenuSelection: MenuViewType?

    /// Note imported from the share extension that should be opened in the editor.
    @Published var pendingOpenNoteID: NSManagedObjectID?

    @Published var pendingRemoteResetToken: String?

    private init() {
        let savedStyle = NSUbiquitousKeyValueStore.default.string(forKey: menuStyleKey)
            ?? UserDefaults.standard.string(forKey: menuStyleKey)
        if let raw = savedStyle, let style = NavigationMenuStyle(rawValue: raw) {
            self.navigationMenuStyle = style
        } else {
            self.navigationMenuStyle = .radial
        }

        cloudStoreObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let cloudStyle = NSUbiquitousKeyValueStore.default.string(forKey: self.menuStyleKey),
                   let style = NavigationMenuStyle(rawValue: cloudStyle),
                   self.navigationMenuStyle != style {
                    self.suppressStylePersistence = true
                    self.navigationMenuStyle = style
                    self.suppressStylePersistence = false
                }
            }
        }
    }

    deinit {
        if let cloudStoreObserver {
            NotificationCenter.default.removeObserver(cloudStoreObserver)
        }
    }

    func requestOpenMenu(_ menu: MenuViewType) {
        pendingMenuSelection = menu
    }

    func hideSplashScreen() {
        showSplashScreen = false
    }

    func toggleMenu() {
        withAnimation(.easeInOut(duration: 0.3)) {
            isMenuOpen.toggle()
        }
    }

    /// Resets in-memory state ONLY without writing defaults back to UserDefaults or iCloud KVS.
    func clearInMemoryStateWithoutSync() {
        isMenuOpen = false
        suppressStylePersistence = true
        navigationMenuStyle = .radial
        suppressStylePersistence = false

        pendingMenuSelection = nil
        pendingOpenNoteID = nil
        pendingRemoteResetToken = nil

        loadingManager.stopLoading()
        autoSaveManager.lastSaveStatus = "Ready"
        autoSaveManager.isSaving = false
    }

    func resetToDefaults() {
        clearInMemoryStateWithoutSync()
        resetGenerationID = UUID()
        showSplashScreen = true
    }

    /// App-level interactive Factory Reset: unmounts live `@FetchRequest` views before
    /// deleting Core Data objects and calling `viewContext.reset()`, so SwiftUI never faults
    /// on deleted managed objects and view teardown never cancels the CloudKit cleanup task.
    func startFactoryReset(viewContext: NSManagedObjectContext) {
        guard !isResettingData else { return }
        isResettingData = true
        isMenuOpen = false
        factoryResetErrorMessage = nil
        factoryResetCompletionMessage = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            // Allow SwiftUI a frame to unmount all @FetchRequest views before Core Data reset.
            try? await Task.sleep(nanoseconds: 120_000_000)

            do {
                try FactoryResetService.shared.performLocalReset(
                    viewContext: viewContext,
                    shared: self,
                    preserveResetToken: false,
                    resetSharedState: false
                )
            } catch {
                self.isResettingData = false
                self.factoryResetErrorMessage = error.localizedDescription
                self.log.error("Factory reset failed: \(error.localizedDescription, privacy: .public)")
                return
            }

            // Broadcast remote reset token only after local reset succeeded.
            _ = FactoryResetService.shared.requestRemoteReset()

            var cloudKitPhotoWarning: String?
            do {
                try await CloudKitAssetService.shared.deleteAllCloudAssetsForFactoryReset()
            } catch {
                cloudKitPhotoWarning = error.localizedDescription
                self.log.error("Factory reset CloudKit asset cleanup failed: \(error.localizedDescription, privacy: .public)")
            }

            self.clearInMemoryStateWithoutSync()
            self.resetGenerationID = UUID()
            self.isResettingData = false

            if let cloudKitPhotoWarning {
                self.factoryResetCompletionMessage =
                    "All data on this device was erased. Some iCloud photos may still be deleting: \(cloudKitPhotoWarning). Open Settings → iCloud Sync if items reappear after you go online."
            } else {
                self.factoryResetCompletionMessage =
                    "All InkSlate data on this device was erased. If iCloud is enabled, deletions will propagate to your other devices when online."
            }
        }
    }

    /// App-level confirmed remote Factory Reset: safely unmounts live `@FetchRequest` views first.
    func startRemoteFactoryReset(token: String, viewContext: NSManagedObjectContext) {
        guard !isResettingData else { return }
        pendingRemoteResetToken = nil
        isResettingData = true
        isMenuOpen = false
        factoryResetErrorMessage = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 120_000_000)

            do {
                try FactoryResetService.shared.confirmRemoteReset(
                    token: token,
                    viewContext: viewContext,
                    shared: self
                )
                self.resetGenerationID = UUID()
                self.isResettingData = false
                self.showSplashScreen = true
            } catch {
                self.isResettingData = false
                ErrorHandlingService.shared.handleError(error, context: "Factory reset on this device")
            }
        }
    }
}

// MARK: - Environment Key for Shared State
private struct SharedStateManagerKey: EnvironmentKey {
    @MainActor
    static var defaultValue: SharedStateManager { SharedStateManager.shared }
}

extension EnvironmentValues {
    var sharedStateManager: SharedStateManager {
        get { self[SharedStateManagerKey.self] }
        set { self[SharedStateManagerKey.self] = newValue }
    }
}

extension Notification.Name {
    static let inkSlateMenuConfigurationChanged = Notification.Name("inkSlateMenuConfigurationChanged")
}
