import SwiftUI
import CoreData
import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#endif
#if os(macOS)
import AppKit
#endif

@main
@MainActor
struct InkSlateApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(InkSlateAppDelegate.self) private var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(InkSlateMacAppDelegate.self) private var macAppDelegate
    #endif

    // Observe only ThemeService at the App root; PersistenceController load failure is tracked
    // via a deduplicated state flag so CloudKit sync ticks don't rebuild the entire scene tree.
    private let persistenceController = PersistenceController.shared
    @ObservedObject private var themeService = ThemeService.shared
    @State private var persistentStoreLoadFailed = PersistenceController.shared.persistentStoreLoadFailed

    #if os(macOS)
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    #endif
    /// Guard one-time launch work against repeated `.onAppear` deliveries.
    @State private var didRunLaunchWork = false

    init() {
        PerformanceLogger.measure(log: PerformanceMetrics.appLaunch, name: "AppInitialization") {
            URLCache.shared = URLCache(
                memoryCapacity: 50 * 1024 * 1024,
                diskCapacity: 200 * 1024 * 1024
            )
        }
    }

    @SceneBuilder
    var body: some Scene {
        WindowGroup {
            Group {
                if persistentStoreLoadFailed {
                    StoreLoadFailureView()
                } else {
                    Group {
                        #if os(macOS)
                        ContentView(columnVisibility: $columnVisibility)
                        #else
                        ContentView()
                        #endif
                    }
                    .environment(\.managedObjectContext, persistenceController.container.viewContext)
                    .environment(\.inkSlateAppearanceVersion, themeService.appearanceVersion)
                    .environmentObject(SharedStateManager.shared)
                    .environmentObject(themeService)
                    .environmentObject(ProfileService.shared)
                    .environmentObject(SubscriptionService.shared)
                    .preferredColorScheme(themeService.preferredColorScheme)
                    .tint(themeService.accentColor)
                    .onOpenURL { url in
                        SharedImportManager.handleIncomingURL(url, in: persistenceController.container.viewContext)
                    }
                    .onAppear {
                        guard !didRunLaunchWork else { return }
                        didRunLaunchWork = true
                        PerformanceLogger.measure(log: PerformanceMetrics.appLaunch, name: "ContentViewOnAppear") {
                            performCleanup()
                            #if os(iOS)
                            InkSlateAppDelegate.scheduleBackgroundCleanup()
                            #else
                            scheduleMacPeriodicCleanup()
                            #endif
                        }
                        Task {
                            await checkCloudKitStatus()
                        }
                        Task {
                            await InkSlateNotificationService.shared.refreshRepeatingNotificationsFromDefaultsIfAuthorized()
                        }
                        checkForRemoteReset()
                    }
                    .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.didBecomeActive)) { _ in
                        #if os(iOS)
                        SharedImportManager.importPendingPayload(in: persistenceController.container.viewContext)
                        #endif
                        Task {
                            await SubscriptionService.shared.refreshEntitlements()
                            await InkSlateNotificationService.shared.rescheduleCaptureNudgeIfNeeded()
                        }
                        checkForRemoteReset()
                        persistenceController.forceCloudKitSync()
                    }
                    .onReceive(
                        NotificationCenter.default
                            .publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)
                            .receive(on: DispatchQueue.main)
                    ) { _ in
                        checkForRemoteReset()
                        persistenceController.scheduleForceCloudKitSync()
                    }
                    .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.significantTimeChange)) { _ in
                        Task {
                            await InkSlateNotificationService.shared.refreshRepeatingNotificationsFromDefaultsIfAuthorized()
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.willResignActive)) { _ in
                        BudgetLiveBudgetStore.shared.flushAllDrafts(in: persistenceController.container.viewContext)
                        persistenceController.save()
                        #if os(iOS)
                        InkSlateAppDelegate.scheduleBackgroundCleanup()
                        #endif
                    }
                    .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.willTerminate)) { _ in
                        BudgetLiveBudgetStore.shared.flushAllDrafts(in: persistenceController.container.viewContext)
                        persistenceController.save()
                    }
                    #if os(macOS)
                    .focusedSceneValue(\.inkSlateCommandContext, InkSlateCommandContext(
                        newNote: {
                            SharedStateManager.shared.requestOpenMenu(.notes)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                NotificationCenter.default.post(name: .inkSlateNewNote, object: nil)
                            }
                        },
                        save: {
                            NotificationCenter.default.post(name: .inkSlateSave, object: nil)
                            persistenceController.save()
                        },
                        searchNotes: {
                            SharedStateManager.shared.requestOpenMenu(.notes)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                NotificationCenter.default.post(name: .inkSlateSearchNotes, object: nil)
                            }
                        },
                        toggleSidebar: {
                            NotificationCenter.default.post(name: .inkSlateToggleSidebar, object: nil)
                            withAnimation {
                                columnVisibility = columnVisibility == .detailOnly ? .automatic : .detailOnly
                            }
                        },
                        openSettings: {
                            NotificationCenter.default.post(name: .inkSlateOpenSettings, object: nil)
                            SharedStateManager.shared.requestOpenMenu(.settings)
                        },
                        selectMenu: { menu in
                            SharedStateManager.shared.requestOpenMenu(menu)
                        }
                    ))
                    #endif
                }
            }
            .onReceive(
                persistenceController.$persistentStoreLoadFailed
                    .removeDuplicates()
                    .receive(on: DispatchQueue.main)
            ) { failed in
                persistentStoreLoadFailed = failed
            }
        }
        #if os(macOS)
        .defaultSize(width: 1200, height: 800)
        .commands {
            InkSlateCommands()
        }
        #endif

        #if os(macOS)
        Settings {
            SettingsView()
                .environment(\.managedObjectContext, persistenceController.container.viewContext)
                .environment(\.inkSlateAppearanceVersion, themeService.appearanceVersion)
                .environmentObject(SharedStateManager.shared)
                .environmentObject(themeService)
                .environmentObject(ProfileService.shared)
                .environmentObject(SubscriptionService.shared)
                .preferredColorScheme(themeService.preferredColorScheme)
                .tint(themeService.accentColor)
                .withErrorHandling()
                .frame(minWidth: 560, idealWidth: 720, maxWidth: .infinity, minHeight: 480, idealHeight: 640, maxHeight: .infinity)
        }
        .defaultSize(width: 720, height: 640)
        #endif
    }

    @MainActor
    private func checkForRemoteReset() {
        guard !persistentStoreLoadFailed, !SharedStateManager.shared.isResettingData else { return }
        if let request = FactoryResetService.shared.pendingRemoteReset() {
            SharedStateManager.shared.pendingRemoteResetToken = request.token
        }
    }

    private func performCleanup() {
        persistenceController.performBackgroundMaintenance()
    }

    private func checkCloudKitStatus() async {
        await persistenceController.checkCloudKitStatus()
    }

    #if os(macOS)
    private static var macCleanupTimer: Timer?

    private func scheduleMacPeriodicCleanup() {
        Self.macCleanupTimer?.invalidate()
        Self.macCleanupTimer = Timer.scheduledTimer(withTimeInterval: 86400, repeats: true) { _ in
            Task { @MainActor in
                PersistenceController.shared.performBackgroundMaintenance()
            }
        }
    }
    #endif
}

private struct StoreLoadFailureView: View {
    @State private var isRetrying = false

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 48))
                .foregroundStyle(.orange)
            Text("Couldn't open your library")
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            Text("InkSlate couldn't load its database. Free space, restart the device, or try loading again.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            Button {
                guard !isRetrying else { return }
                isRetrying = true
                PersistenceController.shared.reloadPersistentStores()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    isRetrying = false
                }
            } label: {
                HStack(spacing: 8) {
                    if isRetrying {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(isRetrying ? "Retrying…" : "Try Again")
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isRetrying)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.adaptiveSystemBackground)
    }
}
