import Foundation
import SwiftUI
import Combine
import os

// MARK: - Error Types

enum NotesError: LocalizedError {
    case saveFailed(String)
    case deleteFailed(String)
    case networkError(String)
    case validationError(String)
    case unknown(String)

    var errorDescription: String? {
        switch self {
        case .saveFailed(let message):
            return "Failed to save note: \(message)"
        case .deleteFailed(let message):
            return "Failed to delete note: \(message)"
        case .networkError(let message):
            return "Network error: \(message)"
        case .validationError(let message):
            return "Validation error: \(message)"
        case .unknown(let message):
            return "Unknown error: \(message)"
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .saveFailed:
            return "Please try again or check your storage space."
        case .deleteFailed:
            return "Please try again or restart the app."
        case .networkError:
            return "Please check your internet connection."
        case .validationError:
            return "Please check your input and try again."
        case .unknown:
            return "Please restart the app and try again."
        }
    }
}

enum InkSlateAppError: LocalizedError {
    case saveFailed(module: String, detail: String)
    case syncWarning(String)
    case operationFailed(module: String, detail: String)

    var errorDescription: String? {
        switch self {
        case .saveFailed(let module, let detail):
            return "Couldn't save in \(module): \(detail)"
        case .syncWarning(let message):
            return message
        case .operationFailed(let module, let detail):
            return "\(module): \(detail)"
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .saveFailed:
            return "Your changes may only exist on this device until save succeeds. Check iCloud status in Settings."
        case .syncWarning:
            return "Open Settings → iCloud Sync for troubleshooting. Connect to the internet and ensure you're signed into iCloud."
        case .operationFailed:
            return "Please try again. If the problem continues, check iCloud sync in Settings."
        }
    }
}

// MARK: - Error Handling Service

@MainActor
class ErrorHandlingService: ObservableObject {
    nonisolated static let shared = ErrorHandlingService()
    private static let log = Logger(subsystem: "com.lucas.InkSlateNew", category: "ErrorHandling")
    private static let maxQueuedErrors = 10

    private struct QueuedError {
        let error: any LocalizedError
        let retry: (() -> Void)?
    }

    @Published var currentError: (any LocalizedError)?
    @Published var showingError = false
    private(set) var pendingRetry: (() -> Void)?
    private var errorQueue: [QueuedError] = []
    private var isAdvancingQueue = false

    nonisolated private init() {}

    nonisolated func handleError(_ error: Error, context: String = "", retry: (() -> Void)? = nil) {
        let displayError: any LocalizedError

        if let notesErr = error as? NotesError {
            displayError = notesErr
        } else if let appErr = error as? InkSlateAppError {
            displayError = appErr
        } else {
            let prefix = context.isEmpty ? "" : "\(context): "
            displayError = InkSlateAppError.operationFailed(module: "InkSlate", detail: "\(prefix)\(error.localizedDescription)")
        }

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.enqueueError(displayError, retry: retry)
            }
        }
    }

    nonisolated func reportSaveFailure(_ error: Error, module: String, retry: (() -> Void)? = nil) {
        handleError(InkSlateAppError.saveFailed(module: module, detail: error.localizedDescription), retry: retry)
    }

    nonisolated func reportSyncWarning(_ message: String) {
        handleError(InkSlateAppError.syncWarning(message))
    }

    nonisolated func reportOperationFailure(module: String, detail: String, retry: (() -> Void)? = nil) {
        handleError(InkSlateAppError.operationFailed(module: module, detail: detail), retry: retry)
    }

    private func enqueueError(_ error: any LocalizedError, retry: (() -> Void)?) {
        if showingError || currentError != nil || isAdvancingQueue {
            if errorQueue.count >= Self.maxQueuedErrors {
                let dropped = errorQueue.removeFirst()
                Self.log.error("Error queue full; dropped oldest queued alert: \(dropped.error.errorDescription ?? "unknown", privacy: .public)")
            }
            errorQueue.append(QueuedError(error: error, retry: retry))
            return
        }

        currentError = error
        pendingRetry = retry
        showingError = true
    }

    func clearError() {
        currentError = nil
        showingError = false
        pendingRetry = nil
        presentNextQueuedIfNeeded()
    }

    func runPendingRetry() {
        let work = pendingRetry
        pendingRetry = nil
        currentError = nil
        showingError = false
        work?()
        presentNextQueuedIfNeeded()
    }

    private func presentNextQueuedIfNeeded() {
        guard !errorQueue.isEmpty, !isAdvancingQueue, !showingError, currentError == nil else {
            return
        }
        isAdvancingQueue = true
        Task { @MainActor [weak self] in
            // Allow SwiftUI's alert dismissal transition to finish before presenting the next queued alert.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self else { return }
            self.isAdvancingQueue = false
            guard !self.showingError, self.currentError == nil, !self.errorQueue.isEmpty else {
                return
            }
            let next = self.errorQueue.removeFirst()
            self.currentError = next.error
            self.pendingRetry = next.retry
            self.showingError = true
        }
    }
}

// MARK: - Error Alert View

struct ErrorAlertView: View {
    @ObservedObject var errorService: ErrorHandlingService

    var body: some View {
        EmptyView()
            .alert("Error", isPresented: $errorService.showingError) {
                Button("OK") {
                    errorService.clearError()
                }
                if errorService.pendingRetry != nil {
                    Button("Retry") {
                        errorService.runPendingRetry()
                    }
                }
            } message: {
                if let error = errorService.currentError {
                    let description = error.errorDescription ?? "An unknown error occurred"
                    if let suggestion = error.recoverySuggestion, !suggestion.isEmpty {
                        Text("\(description)\n\n\(suggestion)")
                    } else {
                        Text(description)
                    }
                }
            }
            .onChange(of: errorService.showingError) { _, isShowing in
                if !isShowing {
                    // Defer one runloop turn so a Retry or OK button action runs before external-dismissal cleanup.
                    Task { @MainActor in
                        await Task.yield()
                        if !errorService.showingError && errorService.currentError != nil {
                            errorService.clearError()
                        }
                    }
                }
            }
    }
}

// MARK: - Error Handling Extensions

extension View {
    func withErrorHandling() -> some View {
        self.background(
            ErrorAlertView(errorService: ErrorHandlingService.shared)
        )
    }
}

// MARK: - Safe Database Operations

extension ErrorHandlingService {
    nonisolated func safeSave<T>(_ operation: () throws -> T, context: String = "Save operation") -> T? {
        do {
            return try operation()
        } catch {
            handleError(error, context: context)
            return nil
        }
    }

    nonisolated func safeDelete<T>(_ operation: () throws -> T, context: String = "Delete operation") -> T? {
        do {
            return try operation()
        } catch {
            handleError(error, context: context)
            return nil
        }
    }
}
