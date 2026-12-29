import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Modern Homescreen Views
struct ItemsListView: View {
    @EnvironmentObject private var profileService: ProfileService

    var body: some View {
        VStack(spacing: 0) {
            ModernHomeHeader()

            ModernHomeMainView(usesPhotoBackground: profileService.homeBackgroundImage != nil)
        }
        .background {
            HomeScreenBackgroundView(
                image: profileService.homeBackgroundImage,
                scale: profileService.homeBackgroundScale,
                offsetX: profileService.homeBackgroundOffsetX,
                offsetY: profileService.homeBackgroundOffsetY
            )
        }
    }
}

// MARK: - Home Screen Background
private struct HomeScreenBackgroundView: View {
    let image: PlatformImage?
    let scale: Double
    let offsetX: Double
    let offsetY: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                DesignSystem.Colors.background

                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .scaledToFill()
                        .scaleEffect(scale)
                        .offset(x: offsetX * proxy.size.width, y: offsetY * proxy.size.height)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()

                    LinearGradient(
                        colors: [
                            Color.black.opacity(0.28),
                            Color.black.opacity(0.08),
                            Color.black.opacity(0.34)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
        }
        .ignoresSafeArea()
    }
}

// MARK: - Modern Home Header
struct ModernHomeHeader: View {
    @State private var showingProfileCustomization = false
    @State private var showingQuoteDetail = false
    @EnvironmentObject private var profileService: ProfileService
    @ObservedObject private var dailyQuoteService = DailyQuoteService.shared

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.lg) {
            if let quote = dailyQuoteService.currentQuote {
                ModernDailyQuoteCard(
                    quote: quote,
                    userName: profileService.userName,
                    userIcon: profileService.userIcon,
                    userImage: profileService.userImage,
                    onOpenProfileCustomization: { showingProfileCustomization = true },
                    onExpandQuote: { showingQuoteDetail = true }
                )
                .frame(maxWidth: .infinity)
                .padding(.horizontal, DesignSystem.Spacing.lg)
            }
        }
        .padding(.top, DesignSystem.Spacing.xl)
        .onAppear {
            if dailyQuoteService.currentQuote == nil {
                dailyQuoteService.loadDailyQuote()
            }
        }
        .inkSlateSheet(isPresented: $showingProfileCustomization) {
            ProfileCustomizationView(profileService: profileService)
        }
        .inkSlateSheet(isPresented: $showingQuoteDetail) {
            DailyQuoteDetailSheet(dailyQuoteService: dailyQuoteService)
                .inkSlateSheetDetents([.medium, .large])
                #if os(iOS)
                .presentationDragIndicator(.visible)
                #endif
        }
    }
}

// MARK: - Modern Daily Quote Card (Homescreen)
private struct ModernDailyQuoteCard: View {
    let quote: DailyQuote
    let userName: String
    let userIcon: String
    let userImage: PlatformImage?
    let onOpenProfileCustomization: () -> Void
    let onExpandQuote: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: DesignSystem.Spacing.md) {
            Button(action: onOpenProfileCustomization) {
                ZStack {
                    Circle()
                        .fill(DesignSystem.Colors.accent)
                        .frame(width: 48, height: 48)
                        .overlay(
                            Circle()
                                .stroke(Color.white.opacity(0.35), lineWidth: 1)
                        )
                        .shadow(color: DesignSystem.Colors.textSecondary.opacity(0.14), radius: 6, x: 0, y: 3)

                    if let userImage {
                        Image(platformImage: userImage)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 48, height: 48)
                            .clipShape(Circle())
                    } else {
                        Image(systemName: userIcon)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textInverse)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Customize profile")

            Button(action: onExpandQuote) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: DesignSystem.Spacing.sm) {
                        Text(userName)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Text("Daily thought")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .textCase(.uppercase)
                    }

                    Text("“\(quote.text)”")
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundColor(DesignSystem.Colors.textPrimary.opacity(0.92))
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        Text("- \(quote.author)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .italic()
                            .lineLimit(1)

                        Spacer(minLength: 0)

                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(DesignSystem.Colors.textTertiary)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilitySummary)
            .accessibilityHint("Double tap to read the full quote, copy, or refresh")
        }
        .padding(DesignSystem.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(DesignSystem.Colors.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            DesignSystem.Colors.accent.opacity(0.45),
                            DesignSystem.Colors.accent.opacity(0.14),
                            DesignSystem.Colors.accent.opacity(0.35)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.25
                )
        )
        .shadow(color: DesignSystem.Colors.textSecondary.opacity(0.10), radius: 14, x: 0, y: 8)
        .shadow(color: DesignSystem.Colors.textSecondary.opacity(0.06), radius: 4, x: 0, y: 2)
    }

    private var accessibilitySummary: String {
        "Daily thought for \(userName). \(quote.text) - \(quote.author)"
    }
}

// MARK: - Expanded Daily Quote Sheet
private struct DailyQuoteDetailSheet: View {
    @ObservedObject var dailyQuoteService: DailyQuoteService
    @Environment(\.dismiss) private var dismiss
    @State private var didCopy = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                if let quote = dailyQuoteService.currentQuote {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.xl) {
                        HStack {
                            Text(quote.category)
                                .font(DesignSystem.Typography.caption)
                                .fontWeight(.semibold)
                                .foregroundColor(DesignSystem.Colors.accent)
                                .padding(.horizontal, DesignSystem.Spacing.md)
                                .padding(.vertical, DesignSystem.Spacing.sm)
                                .background(
                                    Capsule()
                                        .fill(DesignSystem.Colors.accent.opacity(0.12))
                                )

                            Spacer()
                        }

                        Text("“\(quote.text)”")
                            .font(.system(size: 22, weight: .medium, design: .serif))
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)

                        Text("- \(quote.author)")
                            .font(DesignSystem.Typography.headline)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .italic()

                        HStack(spacing: DesignSystem.Spacing.md) {
                            Button {
                                copyQuote(quote)
                            } label: {
                                Label(didCopy ? "Copied" : "Copy Quote", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                                    .font(DesignSystem.Typography.button)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, DesignSystem.Spacing.md)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                                    .background(
                                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                                            .fill(DesignSystem.Colors.backgroundSecondary)
                                    )
                            }
                            .buttonStyle(.plain)

                            Button {
                                dailyQuoteService.refreshQuote()
                                didCopy = false
                                lightHaptic()
                            } label: {
                                Label("New Quote", systemImage: "arrow.clockwise")
                                    .font(DesignSystem.Typography.button)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, DesignSystem.Spacing.md)
                                    .foregroundColor(DesignSystem.Colors.textInverse)
                                    .background(
                                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                                            .fill(DesignSystem.Colors.accent)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.top, DesignSystem.Spacing.md)
                    }
                    .padding(DesignSystem.Spacing.xl)
                }
            }
            .background(DesignSystem.Colors.background)
            .navigationTitle("Daily Thought")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
        }
    }

    private func copyQuote(_ quote: DailyQuote) {
        let formatted = "“\(quote.text)” - \(quote.author)"
        #if canImport(UIKit)
        UIPasteboard.general.string = formatted
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(formatted, forType: .string)
        #endif
        didCopy = true
        lightHaptic()
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            didCopy = false
        }
    }
}

// MARK: - Modern Home Main View
struct ModernHomeMainView: View {
    var usesPhotoBackground: Bool = false
    @State private var clockRefreshID = UUID()

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            TimelineView(.everyMinute) { context in
                ModernBottomTimeDisplay(
                    currentTime: context.date,
                    usesPhotoBackground: usesPhotoBackground
                )
            }
            .id(clockRefreshID)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            clockRefreshID = UUID()
        }
        .onReceive(NotificationCenter.default.publisher(for: PlatformLifecycle.significantTimeChange)) { _ in
            clockRefreshID = UUID()
        }
    }
}

// MARK: - Modern Bottom Time Display
struct ModernBottomTimeDisplay: View {
    let currentTime: Date
    var usesPhotoBackground: Bool = false

    var body: some View {
        VStack(spacing: DesignSystem.Spacing.sm) {
            Text(currentTime, format: .dateTime.hour().minute())
                .font(.system(size: 22, weight: .medium))
                .foregroundColor(usesPhotoBackground ? .white : DesignSystem.Colors.textPrimary)
                .shadow(color: usesPhotoBackground ? .black.opacity(0.35) : .clear, radius: 4, x: 0, y: 1)

            Text(currentTime, format: .dateTime.weekday(.wide).month(.wide).day())
                .font(.system(size: 16, weight: .regular))
                .foregroundColor(usesPhotoBackground ? .white.opacity(0.88) : DesignSystem.Colors.textSecondary)
                .shadow(color: usesPhotoBackground ? .black.opacity(0.3) : .clear, radius: 3, x: 0, y: 1)
        }
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.bottom, DesignSystem.Spacing.xl)
    }
}
