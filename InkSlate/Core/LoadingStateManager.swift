import SwiftUI
import Combine
import CoreData

// MARK: - Loading State Manager

@MainActor
class LoadingStateManager: ObservableObject {
    @Published var isLoading = false
    @Published var loadingMessage = ""

    func startLoading(message: String = "Loading...") {
        loadingMessage = message
        isLoading = true
    }

    func stopLoading() {
        isLoading = false
        loadingMessage = ""
    }
}

// MARK: - Auto Save Manager

private final class AutoSaveFlushBox: @unchecked Sendable {
    private let lock = NSLock()
    private var context: NSManagedObjectContext?
    private var hasPendingSave = false
    private var scheduledTask: Task<Void, Never>?

    func setContext(_ context: NSManagedObjectContext) {
        lock.lock()
        self.context = context
        lock.unlock()
    }

    func setPending(_ pending: Bool) {
        lock.lock()
        self.hasPendingSave = pending
        lock.unlock()
    }

    func setTask(_ task: Task<Void, Never>?) {
        lock.lock()
        scheduledTask?.cancel()
        scheduledTask = task
        lock.unlock()
    }

    func cancelTask() {
        lock.lock()
        scheduledTask?.cancel()
        scheduledTask = nil
        lock.unlock()
    }

    func takeForDeinit() -> (context: NSManagedObjectContext?, pending: Bool, task: Task<Void, Never>?) {
        lock.lock()
        defer { lock.unlock() }
        let result = (context, hasPendingSave, scheduledTask)
        hasPendingSave = false
        scheduledTask = nil
        return result
    }
}

@MainActor
class AutoSaveManager: ObservableObject {
    private let debounceInterval: TimeInterval = 15.0
    private var pendingSave = false
    private var lastSaveTime = Date()
    private var managedObjectContext: NSManagedObjectContext?
    private let flushBox = AutoSaveFlushBox()

    @Published var isSaving = false
    @Published var lastSaveStatus = "Ready"

    func setManagedObjectContext(_ context: NSManagedObjectContext) {
        self.managedObjectContext = context
        flushBox.setContext(context)
    }

    func scheduleSave() {
        pendingSave = true
        flushBox.setPending(true)
        let delayNanos = UInt64(debounceInterval * 1_000_000_000)
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled, let self else { return }
            self.performSave()
        }
        flushBox.setTask(task)
    }

    private func performSave() {
        guard pendingSave, let context = managedObjectContext else { return }
        pendingSave = false
        flushBox.setPending(false)
        flushBox.cancelTask()

        isSaving = true
        lastSaveStatus = "Saving..."

        context.perform { [weak self] in
            guard let self = self else { return }
            do {
                var didSave = false
                try PerformanceLogger.measure(log: PerformanceMetrics.persistence, name: "AutoSaveSave") {
                    if context.hasChanges {
                        for object in context.insertedObjects {
                            object.ensureCloudKitMetadata()
                        }
                        for object in context.updatedObjects {
                            object.stampModifiedDateIfContentChanged()
                        }
                        try context.save()
                        didSave = true
                    }
                }
                if didSave {
                    SyncPing.send()
                }
                let now = Date()
                Task { @MainActor in
                    self.lastSaveTime = now
                    self.isSaving = false
                    self.lastSaveStatus = "Saved at \(DateFormatter.timeFormatter.string(from: now))"
                }
            } catch {
                ErrorHandlingService.shared.reportSaveFailure(error, module: "AutoSave")
                Task { @MainActor in
                    self.isSaving = false
                    self.lastSaveStatus = "Save failed"
                }
            }
        }
    }

    func forceSave() {
        flushBox.cancelTask()
        pendingSave = true
        flushBox.setPending(true)
        performSave()
    }

    func cancelAndFlush() {
        flushBox.cancelTask()
        if pendingSave {
            performSave()
        }
    }

    deinit {
        let (context, shouldFlush, task) = flushBox.takeForDeinit()
        task?.cancel()
        guard shouldFlush, let context else { return }
        context.perform {
            guard context.hasChanges else { return }
            for object in context.insertedObjects {
                object.ensureCloudKitMetadata()
            }
            for object in context.updatedObjects {
                object.stampModifiedDateIfContentChanged()
            }
            do {
                try context.save()
                SyncPing.send()
            } catch {
                ErrorHandlingService.shared.reportSaveFailure(error, module: "AutoSave")
            }
        }
    }
}

// MARK: - Date Formatter Extension

extension DateFormatter {
    @MainActor
    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter
    }()
}

// MARK: - Model Context Extensions

extension NSManagedObjectContext {
    @MainActor
    func saveWithDebounce(using autoSaveManager: AutoSaveManager) {
        autoSaveManager.setManagedObjectContext(self)
        autoSaveManager.scheduleSave()
    }

    func forceSave() {
        guard hasChanges else { return }
        for object in insertedObjects {
            object.ensureCloudKitMetadata()
        }
        for object in updatedObjects {
            object.stampModifiedDateIfContentChanged()
        }
        do {
            try self.save()
            SyncPing.send()
        } catch {
            ErrorHandlingService.shared.reportSaveFailure(error, module: "CoreData")
        }
    }

    func performBatch(_ operation: () throws -> Void) throws {
        try operation()
        if hasChanges {
            for object in insertedObjects {
                object.ensureCloudKitMetadata()
            }
            for object in updatedObjects {
                object.stampModifiedDateIfContentChanged()
            }
            try save()
        }
    }
}

// MARK: - Loading Overlay View Modifier
struct LoadingOverlayModifier: ViewModifier {
    @ObservedObject var loadingManager: LoadingStateManager
    
    func body(content: Content) -> some View {
        ZStack {
            content
            
            if loadingManager.isLoading {
                Color.black.opacity(0.3)
                    .ignoresSafeArea()
                
                VStack(spacing: DesignSystem.Spacing.md) {
                    ProgressView()
                        .scaleEffect(1.2)
                        .progressViewStyle(CircularProgressViewStyle(tint: DesignSystem.Colors.accent))
                    
                    if !loadingManager.loadingMessage.isEmpty {
                        Text(loadingManager.loadingMessage)
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                    }
                }
                .padding(DesignSystem.Spacing.xl)
                .background(
                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                        .fill(DesignSystem.Colors.surface)
                        .shadow(color: DesignSystem.Shadows.medium, radius: 8, x: 0, y: 4)
                )
            }
        }
    }
}

extension View {
    func loadingOverlay(loadingManager: LoadingStateManager) -> some View {
        modifier(LoadingOverlayModifier(loadingManager: loadingManager))
    }
}
