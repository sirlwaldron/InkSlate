#if os(iOS)
import UIKit
import CloudKit
import CoreData
import UserNotifications
import BackgroundTasks

/// Handles silent remote notifications so `NSPersistentCloudKitContainer` can finish CloudKit work before `UIBackgroundFetchResult` is reported.
final class InkSlateAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Register the notification delegate before finishLaunching so cold-launch taps are never missed.
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        registerBackgroundTasks()
        application.registerForRemoteNotifications()
        return true
    }

    private func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: "com.lucas.InkSlateNew.cleanup",
            using: nil
        ) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Self.handleBackgroundCleanup(task: processingTask)
        }
    }

    private static func handleBackgroundCleanup(task: BGProcessingTask) {
        let lock = NSLock()
        var completed = false
        let finishTask: (Bool) -> Void = { success in
            lock.lock()
            let shouldComplete = !completed
            completed = true
            lock.unlock()
            guard shouldComplete else { return }
            task.setTaskCompleted(success: success)
        }

        task.expirationHandler = {
            finishTask(false)
        }

        PersistenceController.shared.performBackgroundMaintenance {
            finishTask(true)
            DispatchQueue.main.async {
                InkSlateAppDelegate.scheduleBackgroundCleanup()
            }
        }
    }

    static func scheduleBackgroundCleanup() {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == nil else { return }

        let request = BGProcessingTaskRequest(identifier: "com.lucas.InkSlateNew.cleanup")
        request.earliestBeginDate = Calendar.current.date(byAdding: .day, value: 1, to: Date())
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false

        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            let fallbackRequest = BGProcessingTaskRequest(identifier: "com.lucas.InkSlateNew.cleanup")
            fallbackRequest.earliestBeginDate = Calendar.current.date(byAdding: .hour, value: 1, to: Date())
            fallbackRequest.requiresNetworkConnectivity = false
            fallbackRequest.requiresExternalPower = false
            try? BGTaskScheduler.shared.submit(fallbackRequest)
        }
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        let cloudKit = CKNotification(fromRemoteNotificationDictionary: userInfo) != nil
        let silentContent = (userInfo["aps"] as? [String: Any])?["content-available"] as? Int == 1

        guard cloudKit || silentContent else {
            completionHandler(.noData)
            return
        }

        // Ensure the persistent container is initialized so NSPersistentCloudKitContainer handles the push.
        _ = PersistenceController.shared.container

        let lock = NSLock()
        var completed = false
        var sawImportEvent = false
        var observer: NSObjectProtocol?
        var timeoutWorkItem: DispatchWorkItem?

        let finish: (UIBackgroundFetchResult) -> Void = { result in
            lock.lock()
            let shouldComplete = !completed
            completed = true
            let activeObserver = observer
            observer = nil
            let activeTimeout = timeoutWorkItem
            timeoutWorkItem = nil
            lock.unlock()

            guard shouldComplete else { return }
            activeTimeout?.cancel()
            if let activeObserver {
                NotificationCenter.default.removeObserver(activeObserver)
            }
            DispatchQueue.main.async {
                completionHandler(result)
            }
        }

        let scheduleTimeout: (TimeInterval) -> Void = { delay in
            lock.lock()
            guard !completed else {
                lock.unlock()
                return
            }
            timeoutWorkItem?.cancel()
            let item = DispatchWorkItem {
                lock.lock()
                let hadImport = sawImportEvent
                lock.unlock()
                finish(hadImport ? .newData : .noData)
            }
            timeoutWorkItem = item
            lock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }

        let registeredObserver = NotificationCenter.default.addObserver(
            forName: NSPersistentCloudKitContainer.eventChangedNotification,
            object: nil,
            queue: nil
        ) { notification in
            guard let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event,
                  event.type == .import else {
                return
            }
            lock.lock()
            sawImportEvent = true
            lock.unlock()

            if event.endDate != nil {
                finish(event.error == nil ? .newData : .failed)
            } else {
                // An import just started; extend the grace window so it can finish cleanly.
                scheduleTimeout(8.0)
            }
        }

        lock.lock()
        if completed {
            lock.unlock()
            NotificationCenter.default.removeObserver(registeredObserver)
        } else {
            observer = registeredObserver
            lock.unlock()
            scheduleTimeout(2.5)
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            InkSlateNotificationService.shared.handleNotificationResponse(response)
            completionHandler()
        }
    }
}
#endif
