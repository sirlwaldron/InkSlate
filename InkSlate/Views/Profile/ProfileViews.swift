import SwiftUI
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Profile Main View
struct ProfileMainView: View {
    @State private var showingAbout = false
    @State private var showingCustomization = false
    @EnvironmentObject private var profileService: ProfileService

    var body: some View {
        ScrollView {
            VStack(spacing: DesignSystem.Spacing.xl) {
                VStack(spacing: DesignSystem.Spacing.lg) {
                    ZStack {
                        Circle()
                            .fill(DesignSystem.Colors.accent.opacity(0.1))
                            .frame(width: 100, height: 100)

                        if let userImage = profileService.userImage {
                            Image(platformImage: userImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 100, height: 100)
                                .clipShape(Circle())
                        } else {
                            Image(systemName: profileService.userIcon)
                                .font(.system(size: 60))
                                .foregroundColor(DesignSystem.Colors.accent)
                        }
                    }

                    Text(profileService.userName)
                        .font(DesignSystem.Typography.title1)
                        .fontWeight(.semibold)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                }

                VStack(spacing: DesignSystem.Spacing.md) {
                    Button(action: { showingCustomization = true }) {
                        HStack {
                            Image(systemName: "person.circle")
                                .font(.system(size: 16, weight: .medium))
                            Text("Customize Profile")
                                .font(DesignSystem.Typography.body)
                                .fontWeight(.medium)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14, weight: .medium))
                        }
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .padding(DesignSystem.Spacing.lg)
                        .background(DesignSystem.Colors.surface)
                        .minimalistCard(.outlined)
                    }
                    .buttonStyle(PlainButtonStyle())

                    Button(action: { showingAbout = true }) {
                        HStack {
                            Image(systemName: "info.circle")
                                .font(.system(size: 16, weight: .medium))
                            Text("About")
                                .font(DesignSystem.Typography.body)
                                .fontWeight(.medium)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14, weight: .medium))
                        }
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .padding(DesignSystem.Spacing.lg)
                        .background(DesignSystem.Colors.surface)
                        .minimalistCard(.outlined)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                .frame(maxWidth: .infinity)
            }
            .padding(DesignSystem.Spacing.lg)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DesignSystem.Colors.background)
        .navigationTitle("Profile")
        .inlineNavigationTitle()
        .inkSlateSheet(isPresented: $showingAbout) {
            AboutView()
        }
        .inkSlateSheet(isPresented: $showingCustomization) {
            ProfileCustomizationView(profileService: profileService)
        }
    }
}

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "-"
        let build = info?["CFBundleVersion"] as? String
        if let build, !build.isEmpty { return "\(short) (\(build))" }
        return short
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.xl) {
                    VStack(spacing: DesignSystem.Spacing.lg) {
                        ZStack {
                            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                                .fill(DesignSystem.Colors.accent.opacity(0.1))
                                .frame(width: 80, height: 80)

                            Image(systemName: "app.fill")
                                .font(.system(size: 40))
                                .foregroundColor(DesignSystem.Colors.accent)
                        }

                        VStack(spacing: DesignSystem.Spacing.sm) {
                            Text("InkSlate")
                                .font(DesignSystem.Typography.title1)
                                .fontWeight(.bold)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            Text("Version \(appVersion)")
                                .font(DesignSystem.Typography.body)
                                .foregroundColor(DesignSystem.Colors.textSecondary)
                        }
                    }
                    .padding(.top, DesignSystem.Spacing.lg)

                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                        Text("About InkSlate")
                            .font(DesignSystem.Typography.title3)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        Text("InkSlate is your personal productivity companion for notes, tasks, journals, budgets, and more. Your content is stored in Core Data on this device, and when you are signed into iCloud with CloudKit enabled for InkSlate, selected data can sync across your Apple devices.")
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(spacing: DesignSystem.Spacing.sm) {
                        Text("Made with ❤️")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textTertiary)

                        Text("© 2026 InkSlate. All rights reserved.")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textTertiary)
                    }
                    .padding(.top, DesignSystem.Spacing.xxl)
                }
                .padding(DesignSystem.Spacing.lg)
                .frame(maxWidth: .infinity)
            }
            .background(DesignSystem.Colors.background)
            .navigationTitle("About")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .foregroundColor(DesignSystem.Colors.accent)
                }
            }
            .inkSlateFormContainer()
        }
    }
}

// MARK: - Profile Customization View
struct ProfileCustomizationView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var profileService: ProfileService

    @State private var tempUserName: String = ""
    @State private var tempUserIcon: String = ""
    @State private var selectedImage: PlatformImage?
    /// The photo that was already saved when the sheet opened; Save only re-encodes/uploads a photo the user actually picked.
    @State private var initialPhoto: PlatformImage?
    @State private var pendingRemoveProfilePhoto = false
    @State private var stagedHomeBackgroundImage: PlatformImage?
    @State private var initialHomeBackgroundImage: PlatformImage?
    @State private var stagedHomeBackgroundScale: Double = 1.0
    @State private var stagedHomeBackgroundOffsetX: Double = 0
    @State private var stagedHomeBackgroundOffsetY: Double = 0
    @State private var pendingRemoveHomeBackground = false
    @State private var hasEditedHomeBackgroundTransform = false
    @State private var hasLoadedInitialState = false
    #if !os(macOS)
    @State private var showingImagePicker = false
    @State private var showingHomeBackgroundPicker = false
    @State private var pendingHomeBackgroundImage: PlatformImage?
    #endif
    @State private var homeBackgroundEditSession: HomeBackgroundEditSession?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignSystem.Spacing.xl) {
                    VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                        Text("Customize Profile")
                            .font(DesignSystem.Typography.title1)
                            .fontWeight(.bold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        Text("Personalize your InkSlate experience")
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(spacing: DesignSystem.Spacing.lg) {
                        Text("Preview")
                            .font(DesignSystem.Typography.callout)
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(DesignSystem.Colors.accent)
                                    .frame(width: 50, height: 50)

                                if let selectedImage = selectedImage {
                                    Image(platformImage: selectedImage)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 50, height: 50)
                                        .clipShape(Circle())
                                } else {
                                    Image(systemName: tempUserIcon.isEmpty ? profileService.userIcon : tempUserIcon)
                                        .font(.system(size: 22, weight: .medium))
                                        .foregroundColor(DesignSystem.Colors.textInverse)
                                }
                            }

                            Text(tempUserName.isEmpty ? profileService.userName : tempUserName)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            Spacer()
                        }
                        .padding(DesignSystem.Spacing.lg)
                        .background(
                            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                                .fill(DesignSystem.Colors.surface)
                                .shadow(color: DesignSystem.Shadows.medium, radius: 4, x: 0, y: 2)
                        )
                    }

                    VStack(spacing: DesignSystem.Spacing.lg) {
                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            Text("Name")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            TextField("Enter your name", text: $tempUserName)
                                .font(DesignSystem.Typography.body)
                                .padding(DesignSystem.Spacing.md)
                                .background(
                                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                                        .fill(DesignSystem.Colors.backgroundTertiary)
                                )
                        }

                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            Text("Icon")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 12) {
                                ForEach(profileService.availableIcons, id: \.self) { icon in
                                    Button {
                                        tempUserIcon = icon
                                    } label: {
                                        ZStack {
                                            Circle()
                                                .fill(DesignSystem.Colors.backgroundTertiary)
                                                .frame(width: 44, height: 44)
                                                .overlay(
                                                    Circle()
                                                        .stroke(
                                                            (tempUserIcon.isEmpty ? profileService.userIcon : tempUserIcon) == icon
                                                                ? DesignSystem.Colors.accent
                                                                : DesignSystem.Colors.border,
                                                            lineWidth: 2
                                                        )
                                                )
                                            Image(systemName: icon)
                                                .font(.system(size: 20, weight: .semibold))
                                                .foregroundColor(DesignSystem.Colors.accent)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                            Text("Profile Photo")
                                .font(DesignSystem.Typography.callout)
                                .fontWeight(.medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)

                            Button(action: {
                                #if os(macOS)
                                openMacImagePanel(title: "Choose a profile photo") { image in
                                    selectedImage = image
                                    pendingRemoveProfilePhoto = false
                                }
                                #else
                                showingImagePicker = true
                                #endif
                            }) {
                                HStack {
                                    Image(systemName: "photo")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundColor(DesignSystem.Colors.accent)

                                    Text(selectedImage == nil ? "Choose Photo" : "Change Photo")
                                        .font(DesignSystem.Typography.body)
                                        .fontWeight(.medium)
                                        .foregroundColor(DesignSystem.Colors.textPrimary)

                                    Spacer()

                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundColor(DesignSystem.Colors.textSecondary)
                                }
                                .padding(DesignSystem.Spacing.md)
                                .background(
                                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                                        .fill(DesignSystem.Colors.backgroundTertiary)
                                )
                            }
                            .buttonStyle(PlainButtonStyle())

                            Button(role: .destructive) {
                                selectedImage = nil
                                pendingRemoveProfilePhoto = true
                            } label: {
                                HStack {
                                    Image(systemName: "trash")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundColor(DesignSystem.Colors.error)

                                    Text("Remove Photo")
                                        .font(DesignSystem.Typography.body)
                                        .fontWeight(.medium)
                                        .foregroundColor(DesignSystem.Colors.error)

                                    Spacer()
                                }
                                .padding(DesignSystem.Spacing.md)
                                .background(
                                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                                        .fill(DesignSystem.Colors.error.opacity(0.08))
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(selectedImage == nil)
                        }

                        homeBackgroundSection
                    }
                }
                .padding(DesignSystem.Spacing.xl)
            }
            .background(DesignSystem.Colors.background)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                }

                ToolbarItem(placement: .primaryAction) {
                    Button("Save") {
                        saveChanges()
                    }
                    .fontWeight(.semibold)
                    .foregroundColor(DesignSystem.Colors.accent)
                }
            }
            .inkSlateFormContainer()
        }
        #if !os(macOS)
        .inkSlateSheet(isPresented: $showingImagePicker) {
            ProfileImagePicker(
                selectedImage: Binding(
                    get: { selectedImage },
                    set: { newValue in
                        selectedImage = newValue
                        if newValue != nil {
                            pendingRemoveProfilePhoto = false
                        }
                    }
                ),
                allowsEditing: true
            )
        }
        .inkSlateSheet(isPresented: $showingHomeBackgroundPicker, onDismiss: {
            guard let picked = pendingHomeBackgroundImage else { return }
            pendingHomeBackgroundImage = nil
            homeBackgroundEditSession = HomeBackgroundEditSession(
                image: picked,
                isNewPick: true,
                initialScale: 1,
                initialOffset: .zero
            )
        }) {
            ProfileImagePicker(
                selectedImage: $pendingHomeBackgroundImage,
                allowsEditing: false
            )
        }
        #endif
        .fullScreenCoverIfAvailable(item: $homeBackgroundEditSession) { session in
            HomeBackgroundEditorView(
                image: session.image,
                initialScale: session.initialScale,
                initialOffset: session.initialOffset
            ) { scale, offset in
                if session.isNewPick {
                    stagedHomeBackgroundImage = session.image
                    pendingRemoveHomeBackground = false
                }
                stagedHomeBackgroundScale = scale
                stagedHomeBackgroundOffsetX = offset.width
                stagedHomeBackgroundOffsetY = offset.height
                hasEditedHomeBackgroundTransform = true
            }
        }
        .onAppear {
            guard !hasLoadedInitialState else { return }
            hasLoadedInitialState = true
            tempUserName = profileService.userName
            tempUserIcon = profileService.userIcon
            selectedImage = profileService.userImage
            initialPhoto = profileService.userImage
            stagedHomeBackgroundImage = profileService.homeBackgroundImage
            initialHomeBackgroundImage = profileService.homeBackgroundImage
            stagedHomeBackgroundScale = profileService.homeBackgroundScale
            stagedHomeBackgroundOffsetX = profileService.homeBackgroundOffsetX
            stagedHomeBackgroundOffsetY = profileService.homeBackgroundOffsetY
        }
    }

    #if os(macOS)
    private func openMacImagePanel(title: String, onPick: @escaping (PlatformImage) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.allowedContentTypes = [.image, .png, .jpeg, .heic, .heif, .webP]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task.detached(priority: .userInitiated) {
                guard let data = try? Data(contentsOf: url),
                      let image = platformImage(from: data) else { return }
                await MainActor.run {
                    onPick(image)
                }
            }
        }
    }
    #endif

    private var homeBackgroundSection: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            Text("Home Background")
                .font(DesignSystem.Typography.callout)
                .fontWeight(.medium)
                .foregroundColor(DesignSystem.Colors.textPrimary)

            Text("Only applies to the Home screen")
                .font(DesignSystem.Typography.subheadline)
                .foregroundColor(DesignSystem.Colors.textSecondary)

            if let background = stagedHomeBackgroundImage {
                HomeBackgroundPreviewCard(
                    image: background,
                    scale: stagedHomeBackgroundScale,
                    offsetX: stagedHomeBackgroundOffsetX,
                    offsetY: stagedHomeBackgroundOffsetY
                )
            }

            Button {
                #if os(macOS)
                openMacImagePanel(title: "Choose a home background") { image in
                    homeBackgroundEditSession = HomeBackgroundEditSession(
                        image: image,
                        isNewPick: true,
                        initialScale: 1,
                        initialOffset: .zero
                    )
                }
                #else
                pendingHomeBackgroundImage = nil
                showingHomeBackgroundPicker = true
                #endif
            } label: {
                HStack {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(DesignSystem.Colors.accent)

                    Text(stagedHomeBackgroundImage == nil ? "Choose Background" : "Change Background")
                        .font(DesignSystem.Typography.body)
                        .fontWeight(.medium)
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                .padding(DesignSystem.Spacing.md)
                .background(
                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                        .fill(DesignSystem.Colors.backgroundTertiary)
                )
            }
            .buttonStyle(.plain)

            if let background = stagedHomeBackgroundImage {
                Button {
                    homeBackgroundEditSession = HomeBackgroundEditSession(
                        image: background,
                        isNewPick: false,
                        initialScale: stagedHomeBackgroundScale,
                        initialOffset: CGSize(
                            width: stagedHomeBackgroundOffsetX,
                            height: stagedHomeBackgroundOffsetY
                        )
                    )
                } label: {
                    HStack {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(DesignSystem.Colors.accent)

                        Text("Resize & Position")
                            .font(DesignSystem.Typography.body)
                            .fontWeight(.medium)
                            .foregroundColor(DesignSystem.Colors.textPrimary)

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                    }
                    .padding(DesignSystem.Spacing.md)
                    .background(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                            .fill(DesignSystem.Colors.backgroundTertiary)
                    )
                }
                .buttonStyle(.plain)

                Button(role: .destructive) {
                    stagedHomeBackgroundImage = nil
                    stagedHomeBackgroundScale = 1.0
                    stagedHomeBackgroundOffsetX = 0
                    stagedHomeBackgroundOffsetY = 0
                    pendingRemoveHomeBackground = true
                    hasEditedHomeBackgroundTransform = false
                } label: {
                    HStack {
                        Image(systemName: "trash")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(DesignSystem.Colors.error)

                        Text("Remove Background")
                            .font(DesignSystem.Typography.body)
                            .fontWeight(.medium)
                            .foregroundColor(DesignSystem.Colors.error)

                        Spacer()
                    }
                    .padding(DesignSystem.Spacing.md)
                    .background(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                            .fill(DesignSystem.Colors.error.opacity(0.08))
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func saveChanges() {
        // Only commit staged photo/background changes on Save so Cancel truly discards edits.
        if pendingRemoveProfilePhoto && selectedImage == nil {
            profileService.removeProfileImage()
        } else if let selectedImage = selectedImage, selectedImage !== initialPhoto {
            profileService.updateProfileImage(selectedImage)
        }

        if pendingRemoveHomeBackground && stagedHomeBackgroundImage == nil {
            profileService.removeHomeBackgroundImage()
        } else {
            if let background = stagedHomeBackgroundImage, background !== initialHomeBackgroundImage {
                profileService.updateHomeBackgroundImage(background)
            }
            if hasEditedHomeBackgroundTransform && stagedHomeBackgroundImage != nil {
                profileService.updateHomeBackgroundTransform(
                    scale: stagedHomeBackgroundScale,
                    offsetX: stagedHomeBackgroundOffsetX,
                    offsetY: stagedHomeBackgroundOffsetY
                )
            }
        }

        let trimmedName = tempUserName.trimmingCharacters(in: .whitespacesAndNewlines)
        profileService.updateProfile(
            name: trimmedName.isEmpty ? profileService.userName : trimmedName,
            icon: tempUserIcon.isEmpty ? profileService.userIcon : tempUserIcon
        )
        dismiss()
    }
}

// MARK: - Home Background Edit Session

private struct HomeBackgroundEditSession: Identifiable {
    let id = UUID()
    let image: PlatformImage
    let isNewPick: Bool
    let initialScale: Double
    let initialOffset: CGSize
}

// MARK: - Home Background Preview

private struct HomeBackgroundPreviewCard: View {
    let image: PlatformImage
    let scale: Double
    let offsetX: Double
    let offsetY: Double

    var body: some View {
        GeometryReader { proxy in
            Image(platformImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height)
                .scaleEffect(scale)
                .offset(x: offsetX * proxy.size.width, y: offsetY * proxy.size.height)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
        }
        .frame(height: 140)
        .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md))
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.md)
                .stroke(DesignSystem.Colors.border, lineWidth: 1)
        )
    }
}

// MARK: - Home Background Editor

private struct HomeBackgroundEditorView: View {
    let image: PlatformImage
    let initialScale: Double
    let initialOffset: CGSize
    let onSave: (Double, CGSize) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var scale: Double
    @State private var offset: CGSize
    @State private var dragStart: CGSize = .zero
    @State private var pinchStart: Double = 1
    @State private var displayImage: PlatformImage?

    init(
        image: PlatformImage,
        initialScale: Double,
        initialOffset: CGSize,
        onSave: @escaping (Double, CGSize) -> Void
    ) {
        self.image = image
        self.initialScale = initialScale
        self.initialOffset = initialOffset
        self.onSave = onSave
        let clampedScale = max(1, min(initialScale, 4))
        _scale = State(initialValue: clampedScale)
        _offset = State(initialValue: initialOffset)
        _dragStart = State(initialValue: initialOffset)
        _pinchStart = State(initialValue: clampedScale)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                DesignSystem.Colors.background.ignoresSafeArea()

                VStack(spacing: 0) {
                    Text("Pinch to resize · Drag to move")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, DesignSystem.Spacing.lg)
                        .padding(.top, DesignSystem.Spacing.md)
                        .padding(.bottom, DesignSystem.Spacing.sm)

                    // Offsets are stored as fractions of this frame so the crop looks the same on any screen size.
                    GeometryReader { geo in
                        let width = max(geo.size.width, 1)
                        let height = max(geo.size.height, 1)
                        let containerSize = CGSize(width: width, height: height)
                        let activeImageSize = displayImage?.size ?? image.size

                        ZStack {
                            Color.black.opacity(0.08)

                            if let displayImage {
                                Image(platformImage: displayImage)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: width, height: height)
                                    .scaleEffect(scale)
                                    .offset(x: offset.width * width, y: offset.height * height)
                                    .frame(width: width, height: height)
                                    .clipped()
                            } else {
                                ProgressView()
                            }
                        }
                        .frame(width: width, height: height)
                        .contentShape(Rectangle())
                        .gesture(
                            SimultaneousGesture(
                                DragGesture()
                                    .onChanged { value in
                                        let proposed = CGSize(
                                            width: dragStart.width + value.translation.width / width,
                                            height: dragStart.height + value.translation.height / height
                                        )
                                        offset = clampedOffset(
                                            proposed,
                                            scale: scale,
                                            containerSize: containerSize,
                                            imageSize: activeImageSize
                                        )
                                    }
                                    .onEnded { _ in
                                        offset = clampedOffset(
                                            offset,
                                            scale: scale,
                                            containerSize: containerSize,
                                            imageSize: activeImageSize
                                        )
                                        dragStart = offset
                                    },
                                MagnifyGesture()
                                    .onChanged { value in
                                        scale = min(4, max(1, pinchStart * Double(value.magnification)))
                                        offset = clampedOffset(
                                            offset,
                                            scale: scale,
                                            containerSize: containerSize,
                                            imageSize: activeImageSize
                                        )
                                    }
                                    .onEnded { _ in
                                        pinchStart = scale
                                        offset = clampedOffset(
                                            offset,
                                            scale: scale,
                                            containerSize: containerSize,
                                            imageSize: activeImageSize
                                        )
                                        dragStart = offset
                                    }
                            )
                        )
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg, style: .continuous))
                    .padding(.horizontal, DesignSystem.Spacing.lg)

                    Button("Reset") {
                        withAnimation(.easeOut(duration: 0.2)) {
                            scale = 1
                            pinchStart = 1
                            offset = .zero
                            dragStart = .zero
                        }
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(DesignSystem.Colors.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, DesignSystem.Spacing.lg)
                }
            }
            .navigationTitle("Home Background")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Save") {
                        onSave(scale, offset)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .foregroundColor(DesignSystem.Colors.accent)
                }
            }
        }
        .task(id: ObjectIdentifier(image as AnyObject)) {
            displayImage = await Task.detached(priority: .userInitiated) {
                downsampleHomeBackgroundForEditor(image)
            }.value
        }
    }

    /// Clamps fractional offset so the scaled `.scaledToFill()` background image always covers
    /// the entire container without exposing blank margins off-screen.
    private func clampedOffset(
        _ proposed: CGSize,
        scale: Double,
        containerSize: CGSize,
        imageSize: CGSize
    ) -> CGSize {
        guard containerSize.width > 0, containerSize.height > 0,
              imageSize.width > 0, imageSize.height > 0 else {
            return .zero
        }
        let fillScale = max(containerSize.width / imageSize.width, containerSize.height / imageSize.height)
        let cgScale = CGFloat(scale)
        let renderedWidth = imageSize.width * fillScale * cgScale
        let renderedHeight = imageSize.height * fillScale * cgScale
        let maxOffsetX = max(0, (renderedWidth - containerSize.width) / (2 * containerSize.width))
        let maxOffsetY = max(0, (renderedHeight - containerSize.height) / (2 * containerSize.height))
        return CGSize(
            width: min(max(proposed.width, -maxOffsetX), maxOffsetX),
            height: min(max(proposed.height, -maxOffsetY), maxOffsetY)
        )
    }
}

#if canImport(UIKit)
private func downsampleHomeBackgroundForEditor(_ image: UIImage) -> UIImage {
    guard image.size.width > 0 && image.size.height > 0 else { return image }
    let maxDimension: CGFloat = 1200
    let longest = max(image.size.width, image.size.height)
    guard longest > maxDimension else { return image }
    let scale = maxDimension / longest
    let target = CGSize(
        width: max(1, floor(image.size.width * scale)),
        height: max(1, floor(image.size.height * scale))
    )
    let format = UIGraphicsImageRendererFormat()
    format.opaque = true
    format.scale = 1
    return UIGraphicsImageRenderer(size: target, format: format).image { _ in
        image.draw(in: CGRect(origin: .zero, size: target))
    }
}
#elseif canImport(AppKit)
private func downsampleHomeBackgroundForEditor(_ image: NSImage) -> NSImage {
    guard image.size.width > 0 && image.size.height > 0 else { return image }
    let maxDimension: CGFloat = 1200
    let longest = max(image.size.width, image.size.height)
    guard longest > maxDimension else { return image }
    let scale = maxDimension / longest
    let targetWidth = max(1, Int(floor(image.size.width * scale)))
    let targetHeight = max(1, Int(floor(image.size.height * scale)))
    let targetSize = NSSize(width: targetWidth, height: targetHeight)

    var proposedRect = NSRect(origin: .zero, size: image.size)
    guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
        return image
    }
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let context = CGContext(
        data: nil,
        width: targetWidth,
        height: targetHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        return image
    }
    context.interpolationQuality = .high
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
    guard let resizedCG = context.makeImage() else {
        return image
    }
    return NSImage(cgImage: resizedCG, size: targetSize)
}
#endif

// MARK: - Profile Image Picker
#if canImport(UIKit)
struct ProfileImagePicker: UIViewControllerRepresentable {
    @Binding var selectedImage: PlatformImage?
    var allowsEditing: Bool = true
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.delegate = context.coordinator
        picker.sourceType = .photoLibrary
        picker.allowsEditing = allowsEditing
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: ProfileImagePicker
        init(_ parent: ProfileImagePicker) { self.parent = parent }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any]) {
            if parent.allowsEditing, let editedImage = info[.editedImage] as? UIImage {
                parent.selectedImage = editedImage
            } else if let originalImage = info[.originalImage] as? UIImage {
                parent.selectedImage = originalImage
            }
            parent.dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
#elseif canImport(AppKit)
struct ProfileImagePicker: View {
    @Binding var selectedImage: PlatformImage?
    var allowsEditing: Bool = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Text(allowsEditing ? "Choose a profile image" : "Choose a home background")
            Button("Choose Image…") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.image, .png, .jpeg, .heic, .heif, .webP]
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url,
                   let data = try? Data(contentsOf: url),
                   let image = platformImage(from: data) {
                    selectedImage = image
                }
                dismiss()
            }
            Button("Cancel") { dismiss() }
        }
        .padding()
        .frame(minWidth: 280, minHeight: 120)
    }
}
#endif
