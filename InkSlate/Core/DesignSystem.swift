import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Color Extension for Light/Dark Mode
extension Color {
    init(light: Color, dark: Color) {
        #if canImport(UIKit)
        self.init(UIColor { traitCollection in
            switch traitCollection.userInterfaceStyle {
            case .light, .unspecified:
                return UIColor(light)
            case .dark:
                return UIColor(dark)
            @unknown default:
                return UIColor(light)
            }
        })
        #elseif canImport(AppKit)
        self.init(nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                return NSColor(dark)
            }
            return NSColor(light)
        })
        #else
        self = light
        #endif
    }
}

// MARK: - Appearance Propagation Environment Key
private struct InkSlateAppearanceVersionKey: EnvironmentKey {
    static let defaultValue: Int = 0
}

extension EnvironmentValues {
    var inkSlateAppearanceVersion: Int {
        get { self[InkSlateAppearanceVersionKey.self] }
        set { self[InkSlateAppearanceVersionKey.self] = newValue }
    }
}

// MARK: - Minimalist Design System
struct DesignSystem {

    // MARK: - Colors
    struct Colors {
        static var accent: Color {
            #if canImport(UIKit)
            return Color(UIColor { traitCollection in
                UIColor(ThemeService.currentAccentTheme.adaptiveAccentColor)
                    .resolvedColor(with: traitCollection)
            })
            #elseif canImport(AppKit)
            return Color(nsColor: NSColor(name: nil) { appearance in
                var resolved: NSColor = .controlAccentColor
                appearance.performAsCurrentDrawingAppearance {
                    let base = NSColor(ThemeService.currentAccentTheme.adaptiveAccentColor)
                    resolved = base.usingColorSpace(.sRGB) ?? base
                }
                return resolved
            })
            #else
            return ThemeService.currentAccentTheme.adaptiveAccentColor
            #endif
        }
        static var accentLight: Color { accent.opacity(0.75) }
        static var accentDark: Color { accent.opacity(0.95) }

        static let background = Color(light: Color(red: 0.98, green: 0.98, blue: 0.98),
                                      dark: Color(red: 0.1, green: 0.1, blue: 0.1))
        static let backgroundSecondary = Color(light: Color(red: 0.96, green: 0.96, blue: 0.96),
                                               dark: Color(red: 0.15, green: 0.15, blue: 0.15))
        static let backgroundTertiary = Color(light: Color(red: 0.94, green: 0.94, blue: 0.94),
                                              dark: Color(red: 0.2, green: 0.2, blue: 0.2))
        static let surface = Color(light: .white,
                                   dark: Color(red: 0.12, green: 0.12, blue: 0.12))

        // WCAG AA (>= 4.5:1) text hierarchy across both Light and Dark surfaces.
        static let textPrimary = Color(light: Color(red: 0.12, green: 0.12, blue: 0.12),
                                       dark: Color(red: 0.95, green: 0.95, blue: 0.95))
        static let textSecondary = Color(light: Color(red: 0.34, green: 0.34, blue: 0.34),
                                         dark: Color(red: 0.74, green: 0.74, blue: 0.74))
        static let textTertiary = Color(light: Color(red: 0.42, green: 0.42, blue: 0.42),
                                        dark: Color(red: 0.64, green: 0.64, blue: 0.64))

        /// Contrasting foreground for text/icons placed on `accent` fills and pills.
        /// Stays crisp white on saturated accents in both Light and Dark Mode, and switches to
        /// dark ink only on very bright accents (e.g. Graphite, Sunshine, Mint, Aqua in Dark Mode).
        static var textInverse: Color {
            #if canImport(UIKit)
            return Color(UIColor { traitCollection in
                let accentColor = UIColor(ThemeService.currentAccentTheme.adaptiveAccentColor)
                    .resolvedColor(with: traitCollection)
                return Self.contrastingUIColor(for: accentColor)
            })
            #elseif canImport(AppKit)
            return Color(nsColor: NSColor(name: nil) { appearance in
                var resolved: NSColor = .white
                appearance.performAsCurrentDrawingAppearance {
                    let base = NSColor(ThemeService.currentAccentTheme.adaptiveAccentColor)
                    let srgb = base.usingColorSpace(.sRGB) ?? base
                    resolved = Self.contrastingNSColor(for: srgb)
                }
                return resolved
            })
            #else
            return .white
            #endif
        }

        static let success = Color(light: Color(red: 0.16, green: 0.50, blue: 0.24),
                                   dark: Color(red: 0.38, green: 0.78, blue: 0.46))
        static let warning = Color(light: Color(red: 0.62, green: 0.38, blue: 0.04),
                                   dark: Color(red: 0.95, green: 0.72, blue: 0.30))
        static let error = Color(light: Color(red: 0.76, green: 0.15, blue: 0.18),
                                 dark: Color(red: 0.96, green: 0.38, blue: 0.38))
        static let destructiveFill = Color(light: Color(red: 0.76, green: 0.15, blue: 0.18),
                                           dark: Color(red: 0.80, green: 0.20, blue: 0.22))
        static let info = Color(light: Color(red: 0.16, green: 0.38, blue: 0.64),
                                dark: Color(red: 0.45, green: 0.68, blue: 0.96))

        static let border = Color(light: Color(red: 0.88, green: 0.88, blue: 0.88),
                                  dark: Color(red: 0.25, green: 0.25, blue: 0.25))
        static let borderLight = Color(light: Color(red: 0.92, green: 0.92, blue: 0.92),
                                       dark: Color(red: 0.2, green: 0.2, blue: 0.2))

        private static func relativeLuminance(r: CGFloat, g: CGFloat, b: CGFloat) -> CGFloat {
            func linearize(_ c: CGFloat) -> CGFloat {
                c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
        }

        #if canImport(UIKit)
        private static func contrastingUIColor(for background: UIColor) -> UIColor {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if !background.getRed(&r, green: &g, blue: &b, alpha: &a) {
                var w: CGFloat = 0
                if background.getWhite(&w, alpha: &a) { r = w; g = w; b = w }
            }
            return relativeLuminance(r: r, g: g, b: b) > 0.46
                ? UIColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1)
                : .white
        }
        #elseif canImport(AppKit)
        private static func contrastingNSColor(for background: NSColor) -> NSColor {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            background.getRed(&r, green: &g, blue: &b, alpha: &a)
            return relativeLuminance(r: r, g: g, b: b) > 0.46
                ? NSColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1)
                : .white
        }
        #endif
    }

    // MARK: - Typography - Minimalist (Dynamic Type & HIG minimum floor compliant)
    struct Typography {
        private static var scale: CGFloat {
            max(0.75, min(1.5, ThemeService.currentFontSize / 16.0))
        }

        private static var design: Font.Design {
            ThemeService.currentUsesSystemFont ? .default : .monospaced
        }

        #if canImport(UIKit)
        private static func scaled(
            _ baseSize: CGFloat,
            minSize: CGFloat,
            weight: Font.Weight,
            textStyle: UIFont.TextStyle
        ) -> Font {
            let preferredBase = max(minSize, baseSize * scale)
            let dynamicSize = UIFontMetrics(forTextStyle: textStyle).scaledValue(for: preferredBase)
            return Font.system(size: max(minSize, dynamicSize), weight: weight, design: design)
        }
        #else
        private static func scaled(
            _ baseSize: CGFloat,
            minSize: CGFloat,
            weight: Font.Weight
        ) -> Font {
            let preferredBase = max(minSize, baseSize * scale)
            return Font.system(size: preferredBase, weight: weight, design: design)
        }
        #endif

        static var largeTitle: Font {
            #if canImport(UIKit)
            return scaled(26, minSize: 22, weight: .light, textStyle: .largeTitle)
            #else
            return scaled(26, minSize: 22, weight: .light)
            #endif
        }
        static var title1: Font {
            #if canImport(UIKit)
            return scaled(22, minSize: 18, weight: .light, textStyle: .title1)
            #else
            return scaled(22, minSize: 18, weight: .light)
            #endif
        }
        static var title2: Font {
            #if canImport(UIKit)
            return scaled(19, minSize: 16, weight: .light, textStyle: .title2)
            #else
            return scaled(19, minSize: 16, weight: .light)
            #endif
        }
        static var title3: Font {
            #if canImport(UIKit)
            return scaled(17, minSize: 15, weight: .regular, textStyle: .title3)
            #else
            return scaled(17, minSize: 15, weight: .regular)
            #endif
        }

        static var headline: Font {
            #if canImport(UIKit)
            return scaled(15, minSize: 13, weight: .medium, textStyle: .headline)
            #else
            return scaled(15, minSize: 13, weight: .medium)
            #endif
        }
        static var body: Font {
            #if canImport(UIKit)
            return scaled(15, minSize: 13, weight: .regular, textStyle: .body)
            #else
            return scaled(15, minSize: 13, weight: .regular)
            #endif
        }
        static var callout: Font {
            #if canImport(UIKit)
            return scaled(13.5, minSize: 12, weight: .regular, textStyle: .callout)
            #else
            return scaled(13.5, minSize: 12, weight: .regular)
            #endif
        }
        static var subheadline: Font {
            #if canImport(UIKit)
            return scaled(13, minSize: 11.5, weight: .regular, textStyle: .subheadline)
            #else
            return scaled(13, minSize: 11.5, weight: .regular)
            #endif
        }
        static var footnote: Font {
            #if canImport(UIKit)
            return scaled(12, minSize: 11, weight: .regular, textStyle: .footnote)
            #else
            return scaled(12, minSize: 11, weight: .regular)
            #endif
        }
        static var caption: Font {
            #if canImport(UIKit)
            return scaled(11.5, minSize: 11, weight: .regular, textStyle: .caption1)
            #else
            return scaled(11.5, minSize: 11, weight: .regular)
            #endif
        }

        static var button: Font {
            #if canImport(UIKit)
            return scaled(14, minSize: 12, weight: .medium, textStyle: .callout)
            #else
            return scaled(14, minSize: 12, weight: .medium)
            #endif
        }
        static var tabBar: Font {
            #if canImport(UIKit)
            return scaled(10.5, minSize: 10, weight: .regular, textStyle: .caption2)
            #else
            return scaled(10.5, minSize: 10, weight: .regular)
            #endif
        }
    }

    // MARK: - Spacing - Minimalist
    struct Spacing {
        static let xs: CGFloat = 2
        static let sm: CGFloat = 4
        static let md: CGFloat = 8
        static let lg: CGFloat = 12
        static let xl: CGFloat = 16
        static let xxl: CGFloat = 24
    }

    // MARK: - Corner Radius - Minimalist
    struct CornerRadius {
        static let xs: CGFloat = 2
        static let sm: CGFloat = 4
        static let md: CGFloat = 6
        static let lg: CGFloat = 8
        static let xl: CGFloat = 10
        static let xxl: CGFloat = 12
    }

    // MARK: - Shadows - Minimalist (Dark Mode Adaptive)
    struct Shadows {
        static let small = Color(light: Color.black.opacity(0.05),
                                 dark: Color.black.opacity(0.3))
        static let medium = Color(light: Color.black.opacity(0.08),
                                  dark: Color.black.opacity(0.4))
        static let large = Color(light: Color.black.opacity(0.12),
                                 dark: Color.black.opacity(0.5))
    }
}

// MARK: - Minimalist Button Styles
struct MinimalistButtonStyle: ButtonStyle {
    let variant: ButtonVariant
    let size: ButtonSize

    enum ButtonVariant {
        case primary
        case secondary
        case tertiary
        case destructive
        case ghost
    }

    enum ButtonSize {
        case small
        case medium
        case large
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(buttonFont)
            .foregroundColor(foregroundColor)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(backgroundColor)
            .cornerRadius(DesignSystem.CornerRadius.sm)
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.sm)
                    .stroke(borderColor, lineWidth: borderWidth)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }

    private var buttonFont: Font {
        switch size {
        case .small: return DesignSystem.Typography.caption
        case .medium: return DesignSystem.Typography.button
        case .large: return DesignSystem.Typography.callout
        }
    }

    private var horizontalPadding: CGFloat {
        switch size {
        case .small: return DesignSystem.Spacing.sm
        case .medium: return DesignSystem.Spacing.md
        case .large: return DesignSystem.Spacing.lg
        }
    }

    private var verticalPadding: CGFloat {
        switch size {
        case .small: return DesignSystem.Spacing.xs
        case .medium: return DesignSystem.Spacing.sm
        case .large: return DesignSystem.Spacing.md
        }
    }

    private var foregroundColor: Color {
        switch variant {
        case .primary: return DesignSystem.Colors.textInverse
        case .secondary: return DesignSystem.Colors.accent
        case .tertiary: return DesignSystem.Colors.textPrimary
        case .destructive: return .white
        case .ghost: return DesignSystem.Colors.accent
        }
    }

    private var backgroundColor: Color {
        switch variant {
        case .primary: return DesignSystem.Colors.accent
        case .secondary: return DesignSystem.Colors.surface
        case .tertiary: return DesignSystem.Colors.backgroundSecondary
        case .destructive: return DesignSystem.Colors.destructiveFill
        case .ghost: return Color.clear
        }
    }

    private var borderColor: Color {
        switch variant {
        case .primary: return Color.clear
        case .secondary: return DesignSystem.Colors.border
        case .tertiary: return Color.clear
        case .destructive: return Color.clear
        case .ghost: return DesignSystem.Colors.border
        }
    }

    private var borderWidth: CGFloat {
        switch variant {
        case .primary: return 0
        case .secondary: return 0.5
        case .tertiary: return 0
        case .destructive: return 0
        case .ghost: return 0.5
        }
    }
}

// MARK: - Minimalist Card Style
struct MinimalistCardStyle: ViewModifier {
    let variant: CardVariant

    enum CardVariant {
        case elevated
        case outlined
        case filled
    }

    func body(content: Content) -> some View {
        content
            .background(backgroundColor)
            .cornerRadius(DesignSystem.CornerRadius.sm)
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.sm)
                    .stroke(borderColor, lineWidth: borderWidth)
            )
            .shadow(
                color: shadowColor,
                radius: shadowRadius,
                x: 0,
                y: shadowOffset
            )
    }

    private var backgroundColor: Color {
        switch variant {
        case .elevated: return DesignSystem.Colors.surface
        case .outlined: return DesignSystem.Colors.surface
        case .filled: return DesignSystem.Colors.backgroundSecondary
        }
    }

    private var borderColor: Color {
        switch variant {
        case .elevated: return Color.clear
        case .outlined: return DesignSystem.Colors.border
        case .filled: return Color.clear
        }
    }

    private var borderWidth: CGFloat {
        switch variant {
        case .elevated: return 0
        case .outlined: return 0.5
        case .filled: return 0
        }
    }

    private var shadowColor: Color {
        switch variant {
        case .elevated: return DesignSystem.Shadows.medium
        case .outlined: return Color.clear
        case .filled: return Color.clear
        }
    }

    private var shadowRadius: CGFloat {
        switch variant {
        case .elevated: return 4
        case .outlined: return 0
        case .filled: return 0
        }
    }

    private var shadowOffset: CGFloat {
        switch variant {
        case .elevated: return 2
        case .outlined: return 0
        case .filled: return 0
        }
    }
}

// MARK: - Minimalist Input Field Style
struct MinimalistInputFieldStyle: TextFieldStyle {
    let state: InputState

    enum InputState {
        case normal
        case focused
        case error
        case disabled
    }

    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .padding(.horizontal, DesignSystem.Spacing.sm)
            .padding(.vertical, DesignSystem.Spacing.sm)
            .background(backgroundColor)
            .cornerRadius(DesignSystem.CornerRadius.sm)
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.sm)
                    .stroke(borderColor, lineWidth: borderWidth)
            )
    }

    private var backgroundColor: Color {
        switch state {
        case .normal: return DesignSystem.Colors.surface
        case .focused: return DesignSystem.Colors.surface
        case .error: return DesignSystem.Colors.surface
        case .disabled: return DesignSystem.Colors.backgroundSecondary
        }
    }

    private var borderColor: Color {
        switch state {
        case .normal: return DesignSystem.Colors.border
        case .focused: return DesignSystem.Colors.accent
        case .error: return DesignSystem.Colors.error
        case .disabled: return DesignSystem.Colors.border
        }
    }

    private var borderWidth: CGFloat {
        switch state {
        case .normal: return 0.5
        case .focused: return 1
        case .error: return 1
        case .disabled: return 0.5
        }
    }
}

// MARK: - View Extensions
extension View {
    func minimalistCard(_ variant: MinimalistCardStyle.CardVariant = .outlined) -> some View {
        modifier(MinimalistCardStyle(variant: variant))
    }

    func minimalistButton(
        variant: MinimalistButtonStyle.ButtonVariant = .primary,
        size: MinimalistButtonStyle.ButtonSize = .medium
    ) -> some View {
        buttonStyle(MinimalistButtonStyle(variant: variant, size: size))
    }
}

// MARK: - Refresh Control
struct RefreshControl: View {
    @Binding var isRefreshing: Bool
    let onRefresh: () -> Void

    var body: some View {
        if isRefreshing {
            HStack(spacing: DesignSystem.Spacing.sm) {
                ProgressView()
                    .scaleEffect(0.8)
                Text("Refreshing…")
                    .font(DesignSystem.Typography.caption)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
            }
            .padding(DesignSystem.Spacing.sm)
        } else {
            Button(action: onRefresh) {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(DesignSystem.Typography.caption)
                    .foregroundColor(DesignSystem.Colors.accent)
            }
            .buttonStyle(.plain)
            .padding(DesignSystem.Spacing.sm)
        }
    }
}

enum InkSlateSearchDrawerMode {
    case automatic
    case always
}

// MARK: - Editor-style sheet sections (matches Notes new/edit layout)
struct InkSlateFormCard<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var content: () -> Content
    @Environment(\.inkSlateAppearanceVersion) private var appearanceVersion

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            Text(title)
                .font(DesignSystem.Typography.caption)
                .foregroundColor(DesignSystem.Colors.textTertiary)
                .textCase(.uppercase)
                .tracking(0.6)
            if let subtitle {
                Text(subtitle)
                    .font(DesignSystem.Typography.footnote)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DesignSystem.Spacing.lg)
        .background(DesignSystem.Colors.surface)
        .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous)
                .stroke(DesignSystem.Colors.border, lineWidth: 1)
        )
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.top, DesignSystem.Spacing.md)
    }
}

// MARK: - Video link (TikTok / YouTube / etc.)
struct VideoLinkButton: View {
    let rawURL: String
    @Environment(\.openURL) private var openURL
    @Environment(\.inkSlateAppearanceVersion) private var appearanceVersion

    var body: some View {
        Button {
            guard let url = MediaLink.url(from: rawURL) else { return }
            openURL(url)
        } label: {
            HStack(spacing: DesignSystem.Spacing.md) {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(DesignSystem.Colors.accent)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Video Link")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                    Text(MediaLink.displayHost(from: rawURL) ?? rawURL)
                        .font(DesignSystem.Typography.body)
                        .foregroundColor(DesignSystem.Colors.accent)
                        .lineLimit(1)
                }

                Spacer()

                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
            }
            .padding(DesignSystem.Spacing.md)
            .background(DesignSystem.Colors.surface)
            .cornerRadius(DesignSystem.CornerRadius.lg)
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                    .stroke(DesignSystem.Colors.border, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .disabled(MediaLink.url(from: rawURL) == nil)
        .accessibilityLabel("Open video link")
    }
}

// MARK: - Cross-platform navigation (iOS-only modifiers no-op on macOS)
extension View {
    @ViewBuilder
    func inlineNavigationTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
    @ViewBuilder
    func navigationBarHiddenIfPossible(_ hidden: Bool) -> some View {
        #if os(iOS)
        self.navigationBarHidden(hidden)
        #else
        self
        #endif
    }

    @ViewBuilder
    func toolbarBackgroundForNavigationBar(_ color: Color) -> some View {
        #if os(iOS)
        self.toolbarBackground(color, for: .navigationBar)
        #else
        self
        #endif
    }

    @ViewBuilder
    func inkSlateSearchable(
        text: Binding<String>,
        prompt: String,
        drawerDisplayMode: InkSlateSearchDrawerMode = .automatic
    ) -> some View {
        #if os(iOS)
        let mode: SearchFieldPlacement.NavigationBarDrawerDisplayMode = drawerDisplayMode == .always ? .always : .automatic
        self.searchable(text: text, placement: .navigationBarDrawer(displayMode: mode), prompt: prompt)
        #else
        self.searchable(text: text, prompt: prompt)
        #endif
    }
    @ViewBuilder
    func fullScreenCoverIfAvailable<Content: View>(isPresented: Binding<Bool>, content: @escaping () -> Content) -> some View {
        #if os(iOS)
        self.fullScreenCover(isPresented: isPresented, content: content)
        #else
        self.sheet(isPresented: isPresented) {
            content().macAdaptiveSheetFrame()
        }
        #endif
    }

    @ViewBuilder
    func fullScreenCoverIfAvailable<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        #if os(iOS)
        self.fullScreenCover(item: item, content: content)
        #else
        self.sheet(item: item) { value in
            content(value).macAdaptiveSheetFrame()
        }
        #endif
    }

    /// macOS sheets default to a small form size; use page-style dimensions for editors and flows.
    @ViewBuilder
    func macAdaptiveSheetFrame(
        minWidth: CGFloat = 880,
        idealWidth: CGFloat = 1040,
        minHeight: CGFloat = 600,
        idealHeight: CGFloat = 720
    ) -> some View {
        #if os(macOS)
        self
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .frame(
                minWidth: minWidth,
                idealWidth: idealWidth,
                maxWidth: .infinity,
                minHeight: minHeight,
                idealHeight: idealHeight,
                maxHeight: .infinity
            )
            .presentationSizing(.page)
        #else
        self
        #endif
    }

    @ViewBuilder
    func inkSlateSheet<Content: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) {
            content().macAdaptiveSheetFrame()
        }
    }

    @ViewBuilder
    func inkSlateSheet<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        sheet(item: item, onDismiss: onDismiss) { value in
            content(value).macAdaptiveSheetFrame()
        }
    }

    /// Fills sheet / form containers on Mac so fields are not stuck in a narrow leading column.
    @ViewBuilder
    func inkSlateFormContainer() -> some View {
        #if os(macOS)
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        #else
        self
        #endif
    }

    /// Notes-style editor sheet chrome: full background + expandable content area.
    @ViewBuilder
    func inkSlateEditorSheetChrome() -> some View {
        ZStack {
            DesignSystem.Colors.background.ignoresSafeArea()
            self
        }
        .inkSlateFormContainer()
    }

    /// Full-width list modules in the Mac main window (Settings, Profile, etc.).
    @ViewBuilder
    func inkSlateMacListLayout() -> some View {
        #if os(macOS)
        frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(DesignSystem.Colors.background)
        #else
        self
        #endif
    }

    @ViewBuilder
    func inkSlateSheetDetents(_ detents: Set<PresentationDetent>) -> some View {
        #if os(iOS)
        presentationDetents(detents)
        #else
        self
        #endif
    }

    @ViewBuilder
    func keyboardDismissToolbar() -> some View {
        #if canImport(UIKit)
        self.toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder),
                        to: nil,
                        from: nil,
                        for: nil
                    )
                }
                .fontWeight(.semibold)
            }
        }
        #else
        self
        #endif
    }
}

// MARK: - Haptic Feedback
func lightHaptic() {
    #if canImport(UIKit)
    let impactFeedback = UIImpactFeedbackGenerator(style: .light)
    impactFeedback.impactOccurred()
    #elseif canImport(AppKit)
    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    #endif
}

func mediumHaptic() {
    #if canImport(UIKit)
    let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
    impactFeedback.impactOccurred()
    #elseif canImport(AppKit)
    NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    #endif
}

func heavyHaptic() {
    #if canImport(UIKit)
    let impactFeedback = UIImpactFeedbackGenerator(style: .heavy)
    impactFeedback.impactOccurred()
    #elseif canImport(AppKit)
    NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    #endif
}
