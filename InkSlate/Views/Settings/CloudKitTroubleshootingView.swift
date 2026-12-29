import SwiftUI
import CloudKit
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

struct CloudKitTroubleshootingView: View {
    @ObservedObject private var persistence = PersistenceController.shared
    @State private var isChecking = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Circle()
                                .fill(statusColor)
                                .frame(width: 12, height: 12)

                            Text("iCloud Sync Status")
                                .font(.headline)
                                .fontWeight(.semibold)
                        }

                        Text(statusDescription)
                            .font(.body)
                            .foregroundColor(.secondary)

                        if persistence.syncStatus == .error,
                           let errorMessage = persistence.lastSyncErrorMessage,
                           !errorMessage.isEmpty {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundColor(.red)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Color.red.opacity(0.08))
                                )
                        }
                    }
                    .padding(16)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.adaptiveSystemBackground)
                            .shadow(color: .black.opacity(0.1), radius: 8, x: 0, y: 4)
                    )

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Troubleshooting Steps")
                            .font(.headline)
                            .fontWeight(.semibold)

                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(troubleshootingSteps, id: \.title) { step in
                                HStack(alignment: .top, spacing: 12) {
                                    Text("\(step.number)")
                                        .font(.caption)
                                        .fontWeight(.semibold)
                                        .foregroundColor(.blue)
                                        .frame(width: 24, height: 24)
                                        .background(
                                            Circle()
                                                .fill(Color.blue.opacity(0.1))
                                        )

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(step.title)
                                            .font(.body)
                                            .fontWeight(.medium)

                                        Text(step.description)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .padding(16)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.adaptiveSystemBackground)
                            .shadow(color: .black.opacity(0.1), radius: 8, x: 0, y: 4)
                    )

                    VStack(spacing: 12) {
                        Button(action: retrySync) {
                            HStack {
                                if isChecking || persistence.isSyncing {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                }

                                Text(persistence.isSyncing ? "Syncing..." : "Retry Sync")
                            }
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.blue)
                            .foregroundColor(.white)
                            .cornerRadius(12)
                        }
                        .disabled(isChecking || persistence.isSyncing)

                        Button(action: checkCloudKitStatus) {
                            HStack {
                                Image(systemName: "arrow.clockwise")
                                Text(isChecking ? "Checking..." : "Check Status Again")
                            }
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.adaptiveSystemBackground)
                            .foregroundColor(.blue)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(Color.blue, lineWidth: 1)
                            )
                            .cornerRadius(12)
                        }
                        .disabled(isChecking)

                        Button(action: openSettings) {
                            HStack {
                                Image(systemName: "gear")
                                Text(openSettingsButtonTitle)
                            }
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.adaptiveSystemBackground)
                            .foregroundColor(.blue)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(Color.blue, lineWidth: 1)
                            )
                            .cornerRadius(12)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .inkSlateFormContainer()
            .navigationTitle("iCloud Sync")
            #if os(iOS)
            .inlineNavigationTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            checkCloudKitStatus()
        }
    }

    private var settingsAppName: String {
        #if os(macOS)
        return "System Settings"
        #else
        return "Settings"
        #endif
    }

    private var openSettingsButtonTitle: String {
        #if os(macOS)
        return "Open System Settings"
        #else
        return "Open Settings"
        #endif
    }

    private var deviceName: String {
        #if os(macOS)
        return "Mac"
        #else
        return "device"
        #endif
    }

    private var statusColor: Color {
        if isChecking || persistence.isSyncing {
            return .blue
        }
        switch persistence.syncStatus {
        case .available:
            return .green
        case .noAccount, .restricted, .temporarilyUnavailable:
            return .orange
        case .couldNotDetermine, .unknown:
            return .secondary
        case .error:
            return .red
        }
    }

    private var statusDescription: String {
        if isChecking {
            return "Checking iCloud status..."
        }
        if persistence.isSyncing {
            return "Syncing your InkSlate library with iCloud..."
        }
        switch persistence.syncStatus {
        case .available:
            return "iCloud sync is working properly. Your data will sync across all your devices."
        case .noAccount:
            return "No iCloud account is signed in. Sign in to iCloud in \(settingsAppName) to enable sync."
        case .restricted:
            return "Your iCloud account is restricted. Check Screen Time or account restrictions in \(settingsAppName)."
        case .temporarilyUnavailable:
            return "iCloud is temporarily unavailable. Your app will continue working offline until iCloud is available again."
        case .couldNotDetermine:
            return "Could not determine iCloud status. Check your internet connection and try again."
        case .unknown:
            return "Checking iCloud status..."
        case .error:
            return "InkSlate encountered an iCloud sync issue. Your local data is safe on this \(deviceName)."
        }
    }

    private var troubleshootingSteps: [TroubleshootingStep] {
        switch persistence.syncStatus {
        case .noAccount:
            return [
                TroubleshootingStep(
                    number: 1,
                    title: "Sign in to iCloud",
                    description: "Open \(settingsAppName) and sign in with your Apple Account."
                ),
                TroubleshootingStep(
                    number: 2,
                    title: "Enable iCloud for InkSlate",
                    description: "In \(settingsAppName) > [Your Name] > iCloud, ensure InkSlate is enabled under Saved to iCloud."
                ),
                TroubleshootingStep(
                    number: 3,
                    title: "Retry sync",
                    description: "Return to InkSlate and tap Retry Sync, or reopen the app."
                )
            ]
        case .temporarilyUnavailable:
            return [
                TroubleshootingStep(
                    number: 1,
                    title: "Check internet connection",
                    description: "Make sure this \(deviceName) has a stable internet connection."
                ),
                TroubleshootingStep(
                    number: 2,
                    title: "Wait and retry",
                    description: "iCloud services may be temporarily unavailable. Try again in a few minutes."
                ),
                TroubleshootingStep(
                    number: 3,
                    title: "Check Apple System Status",
                    description: "Visit apple.com/support/systemstatus to check iCloud service availability."
                )
            ]
        case .restricted:
            return [
                TroubleshootingStep(
                    number: 1,
                    title: "Check account restrictions",
                    description: "Review Screen Time or parental controls in \(settingsAppName)."
                ),
                TroubleshootingStep(
                    number: 2,
                    title: "Verify Apple Account status",
                    description: "Make sure your Apple Account is signed in and has no pending prompts."
                ),
                TroubleshootingStep(
                    number: 3,
                    title: "Contact support",
                    description: "If the issue persists, contact Apple Support."
                )
            ]
        default:
            return [
                TroubleshootingStep(
                    number: 1,
                    title: "Check internet and iCloud storage",
                    description: "Ensure this \(deviceName) is online and your iCloud account has available storage."
                ),
                TroubleshootingStep(
                    number: 2,
                    title: "Verify iCloud permissions",
                    description: "Open \(settingsAppName) > [Your Name] > iCloud and confirm InkSlate is enabled under Saved to iCloud."
                ),
                TroubleshootingStep(
                    number: 3,
                    title: "Retry sync or restart",
                    description: "Tap Retry Sync below. If the issue continues, restart your \(deviceName) and try again."
                )
            ]
        }
    }

    private func retrySync() {
        persistence.retryCloudKitSync()
    }

    private func checkCloudKitStatus() {
        isChecking = true
        Task {
            await persistence.checkCloudKitStatus()
            await MainActor.run {
                isChecking = false
            }
        }
    }

    private func openSettings() {
        #if canImport(UIKit)
        if let settingsUrl = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(settingsUrl)
        }
        #elseif canImport(AppKit)
        let candidateURLs = [
            "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings",
            "x-apple.systempreferences:com.apple.preferences.AppleIDPrefPane",
            "x-apple.systempreferences:"
        ]
        for raw in candidateURLs {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
        #endif
    }
}

struct TroubleshootingStep {
    let number: Int
    let title: String
    let description: String
}

#Preview {
    CloudKitTroubleshootingView()
}
