import SwiftUI
import Combine
import os
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Theme Service
@MainActor
final class ThemeService: ObservableObject {
    static let shared = ThemeService()

    enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
        case system
        case light
        case dark

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .system: return "System"
            case .light: return "Light"
            case .dark: return "Dark"
            }
        }

        var preferredColorScheme: ColorScheme? {
            switch self {
            case .system: return nil
            case .light: return .light
            case .dark: return .dark
            }
        }
    }

    @Published var appearanceMode: AppearanceMode = .system
    @Published var accentTheme: AccentTheme = .graphite
    /// `true` = System proportional font, `false` = Monospaced font.
    /// Kept under this property & UserDefaults key for backwards compatibility.
    @Published var dynamicFonts: Bool = true
    @Published var fontSize: CGFloat = 16
    @Published private(set) var appearanceVersion: Int = 0

    var isDarkMode: Bool {
        appearanceMode == .dark
    }

    var preferredColorScheme: ColorScheme? {
        appearanceMode.preferredColorScheme
    }

    var useMonospacedFont: Bool {
        !dynamicFonts
    }

    private enum Keys {
        static let appearanceMode = "theme.appearanceMode"
        static let isDarkMode = "theme.isDarkMode"
        static let accentTheme = "theme.accentTheme"
        static let dynamicFonts = "theme.dynamicFonts"
        static let fontSize = "theme.fontSize"
    }

    /// Thread-safe snapshot for nonisolated UIKit/AppKit dynamic color providers and typography lookups.
    private struct Snapshot: Sendable {
        var appearanceMode: AppearanceMode = .system
        var accentTheme: AccentTheme = .graphite
        var dynamicFonts: Bool = true
        var fontSize: CGFloat = 16
    }

    private nonisolated static let snapshotLock = OSAllocatedUnfairLock(initialState: Snapshot())

    nonisolated static var currentAppearanceMode: AppearanceMode {
        snapshotLock.withLock { $0.appearanceMode }
    }

    nonisolated static var currentAccentTheme: AccentTheme {
        snapshotLock.withLock { $0.accentTheme }
    }

    nonisolated static var currentUsesSystemFont: Bool {
        snapshotLock.withLock { $0.dynamicFonts }
    }

    nonisolated static var currentFontSize: CGFloat {
        snapshotLock.withLock { $0.fontSize }
    }

    enum AccentTheme: String, CaseIterable, Identifiable, Sendable {
        case graphite
        case blue
        case green
        case purple
        case orange
        case pink
        case yellow
        case cyan
        case mint
        case indigo
        case brown
        case red

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .graphite: return "Graphite"
            case .blue: return "Ocean"
            case .green: return "Forest"
            case .purple: return "Violet"
            case .orange: return "Sunset"
            case .pink: return "Blush"
            case .yellow: return "Sunshine"
            case .cyan: return "Aqua"
            case .mint: return "Mint"
            case .indigo: return "Indigo"
            case .brown: return "Mocha"
            case .red: return "Ruby"
            }
        }

        var adaptiveAccentColor: Color {
            switch self {
            case .graphite:
                return Color(light: Color(red: 0.2, green: 0.2, blue: 0.2),
                             dark: Color(red: 0.85, green: 0.85, blue: 0.85))
            case .blue:
                return Color(light: Color(red: 0.14, green: 0.43, blue: 0.98),
                             dark: Color(red: 0.26, green: 0.56, blue: 0.98))
            case .green:
                return Color(light: Color(red: 0.15, green: 0.62, blue: 0.36),
                             dark: Color(red: 0.18, green: 0.66, blue: 0.39))
            case .purple:
                return Color(light: Color(red: 0.58, green: 0.29, blue: 0.94),
                             dark: Color(red: 0.62, green: 0.38, blue: 0.96))
            case .orange:
                return Color(light: Color(red: 0.88, green: 0.42, blue: 0.08),
                             dark: Color(red: 0.92, green: 0.48, blue: 0.16))
            case .pink:
                return Color(light: Color(red: 0.88, green: 0.24, blue: 0.50),
                             dark: Color(red: 0.92, green: 0.34, blue: 0.58))
            case .yellow:
                return Color(light: Color(red: 0.90, green: 0.70, blue: 0.08),
                             dark: Color(red: 1.00, green: 0.86, blue: 0.30))
            case .cyan:
                return Color(light: Color(red: 0.08, green: 0.62, blue: 0.76),
                             dark: Color(red: 0.40, green: 0.90, blue: 1.00))
            case .mint:
                return Color(light: Color(red: 0.00, green: 0.64, blue: 0.58),
                             dark: Color(red: 0.40, green: 0.95, blue: 0.85))
            case .indigo:
                return Color(light: Color(red: 0.35, green: 0.34, blue: 0.84),
                             dark: Color(red: 0.42, green: 0.41, blue: 0.96))
            case .brown:
                return Color(light: Color(red: 0.60, green: 0.42, blue: 0.28),
                             dark: Color(red: 0.70, green: 0.50, blue: 0.34))
            case .red:
                return Color(light: Color(red: 0.82, green: 0.20, blue: 0.22),
                             dark: Color(red: 0.90, green: 0.30, blue: 0.32))
            }
        }
    }

    private init() {
        loadFromDefaults()
        syncSnapshot()
    }

    private func loadFromDefaults() {
        let defaults = UserDefaults.standard
        if let rawMode = defaults.string(forKey: Keys.appearanceMode),
           let parsedMode = AppearanceMode(rawValue: rawMode) {
            appearanceMode = parsedMode
        } else if defaults.object(forKey: Keys.isDarkMode) != nil {
            // Preserve existing users' explicit light/dark preference on upgrade.
            appearanceMode = defaults.bool(forKey: Keys.isDarkMode) ? .dark : .light
        } else {
            appearanceMode = .system
        }

        if let raw = defaults.string(forKey: Keys.accentTheme),
           let parsed = AccentTheme(rawValue: raw) {
            accentTheme = parsed
        }
        if defaults.object(forKey: Keys.dynamicFonts) != nil {
            dynamicFonts = defaults.bool(forKey: Keys.dynamicFonts)
        }
        if defaults.object(forKey: Keys.fontSize) != nil {
            let v = defaults.double(forKey: Keys.fontSize)
            if v > 0 { fontSize = min(24, max(12, CGFloat(v))) }
        }
    }

    func setAppearanceMode(_ mode: AppearanceMode) {
        guard appearanceMode != mode else { return }
        appearanceMode = mode
        persist()
    }

    func toggleDarkMode() {
        setDarkMode(!isDarkMode)
    }

    func setDarkMode(_ enabled: Bool) {
        setAppearanceMode(enabled ? .dark : .light)
    }

    func setDynamicFonts(_ enabled: Bool) {
        guard dynamicFonts != enabled else { return }
        dynamicFonts = enabled
        persist()
    }

    func setMonospacedFont(_ enabled: Bool) {
        setDynamicFonts(!enabled)
    }

    func setAccentTheme(_ theme: AccentTheme) {
        guard accentTheme != theme else { return }
        accentTheme = theme
        persist()
    }

    func setFontSize(_ size: CGFloat) {
        let clamped = min(24, max(12, size))
        guard fontSize != clamped else { return }
        fontSize = clamped
        persist()
    }

    /// Called for every slider tick. Updates `fontSize` and `appearanceVersion` cleanly.
    func applyFontSizeFromSlider(_ size: CGFloat) {
        let clamped = min(24, max(12, round(size)))
        guard clamped != fontSize else { return }
        fontSize = clamped
        UserDefaults.standard.set(Double(clamped), forKey: Keys.fontSize)
        syncSnapshot()
        appearanceVersion &+= 1
    }

    /// Back to factory defaults for the live session without writing back to UserDefaults,
    /// so Factory Reset keeps UserDefaults clean.
    func resetToDefaults() {
        appearanceMode = .system
        accentTheme = .graphite
        dynamicFonts = true
        fontSize = 16
        syncSnapshot()
        appearanceVersion &+= 1
    }

    private func persist() {
        let defaults = UserDefaults.standard
        defaults.set(appearanceMode.rawValue, forKey: Keys.appearanceMode)
        if appearanceMode == .system {
            defaults.removeObject(forKey: Keys.isDarkMode)
        } else {
            defaults.set(appearanceMode == .dark, forKey: Keys.isDarkMode)
        }
        defaults.set(accentTheme.rawValue, forKey: Keys.accentTheme)
        defaults.set(dynamicFonts, forKey: Keys.dynamicFonts)
        defaults.set(Double(fontSize), forKey: Keys.fontSize)
        syncSnapshot()
        appearanceVersion &+= 1
    }

    private func syncSnapshot() {
        let snapshot = Snapshot(
            appearanceMode: appearanceMode,
            accentTheme: accentTheme,
            dynamicFonts: dynamicFonts,
            fontSize: fontSize
        )
        Self.snapshotLock.withLock { $0 = snapshot }
    }
}

// MARK: - Accent Palette
extension ThemeService {
    var accentColor: Color {
        accentTheme.adaptiveAccentColor
    }
}

// MARK: - Dynamic Font Support
extension Font {
    static func dynamicFont(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        let design: Font.Design = ThemeService.currentUsesSystemFont ? .default : .monospaced
        #if canImport(UIKit)
        let scaled = UIFontMetrics(forTextStyle: .body).scaledValue(for: size)
        return .system(size: scaled, weight: weight, design: design)
        #else
        return .system(size: size, weight: weight, design: design)
        #endif
    }
}

// MARK: - Theme-Aware Colors
extension Color {
    static var themeBackground: Color {
        DesignSystem.Colors.surface
    }

    static var themeSecondary: Color {
        DesignSystem.Colors.textSecondary
    }

    static var themeAccent: Color {
        DesignSystem.Colors.accent
    }
}

// MARK: - Theme Settings View
struct ThemeSettingsView: View {
    @EnvironmentObject private var themeService: ThemeService
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Appearance") {
                    Picker("Appearance", selection: Binding(
                        get: { themeService.appearanceMode },
                        set: { themeService.setAppearanceMode($0) }
                    )) {
                        ForEach(ThemeService.AppearanceMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Accent Color")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 44), spacing: 12)],
                            alignment: .leading,
                            spacing: 12
                        ) {
                            ForEach(ThemeService.AccentTheme.allCases) { theme in
                                let isCurrent = themeService.accentTheme == theme
                                Button {
                                    themeService.setAccentTheme(theme)
                                } label: {
                                    ZStack {
                                        Circle()
                                            .fill(theme.adaptiveAccentColor)
                                            .frame(width: 34, height: 34)
                                        if isCurrent {
                                            Circle()
                                                .strokeBorder(Color.primary, lineWidth: 2.5)
                                                .frame(width: 42, height: 42)
                                        } else {
                                            Circle()
                                                .strokeBorder(theme.adaptiveAccentColor.opacity(0.35), lineWidth: 1)
                                                .frame(width: 38, height: 38)
                                        }
                                    }
                                    .frame(width: 44, height: 44)
                                    .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text(theme.displayName))
                                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))

                    Toggle("Monospaced Font", isOn: Binding(
                        get: { themeService.useMonospacedFont },
                        set: { themeService.setMonospacedFont($0) }
                    ))
                }

                Section("Font Size") {
                    HStack {
                        Text("Size")
                        Spacer()
                        Slider(
                            value: Binding(
                                get: { themeService.fontSize },
                                set: { themeService.applyFontSizeFromSlider($0) }
                            ),
                            in: 12...24,
                            step: 1
                        )
                        .frame(width: 150)
                        Text("\(Int(themeService.fontSize))")
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                }

                Section("Preview") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Sample Text")
                            .font(.dynamicFont(size: themeService.fontSize, weight: .bold))
                            .foregroundStyle(DesignSystem.Colors.textPrimary)

                        Text("This is how your notes will look with the current settings.")
                            .font(.dynamicFont(size: themeService.fontSize))
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DesignSystem.Colors.surface)
                    .cornerRadius(8)
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            .scrollContentBackground(.visible)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
            .navigationTitle("Theme Settings")
            #if os(iOS)
            .inlineNavigationTitle()
            #endif
            .tint(themeService.accentColor)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .inkSlateFormContainer()
        }
    }
}
