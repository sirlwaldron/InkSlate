import SwiftUI

// MARK: - Modern Task Text Field

struct ModernTaskTextField: View {
    @Binding var text: String
    let placeholder: String
    @Binding var isFocused: Bool
    let isMultiline: Bool

    @FocusState private var internalFocus: Bool

    init(
        text: Binding<String>,
        placeholder: String,
        isFocused: Binding<Bool>,
        isMultiline: Bool
    ) {
        self._text = text
        self.placeholder = placeholder
        self._isFocused = isFocused
        self.isMultiline = isMultiline
    }

    private var showsFocusRing: Bool {
        internalFocus || isFocused
    }

    var body: some View {
        Group {
            if isMultiline {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $text)
                        .font(DesignSystem.Typography.body)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .padding(.horizontal, DesignSystem.Spacing.md)
                        .padding(.vertical, DesignSystem.Spacing.md)
                        .frame(maxWidth: .infinity, minHeight: 80, alignment: .topLeading)
                        .background(Color.clear)
                        .scrollContentBackground(.hidden)
                        .focused($internalFocus)
                        .accessibilityLabel(placeholder)

                    if text.isEmpty {
                        Text(placeholder)
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textTertiary)
                            #if os(iOS)
                            .padding(.leading, DesignSystem.Spacing.md + 5)
                            .padding(.trailing, DesignSystem.Spacing.md + 5)
                            .padding(.top, DesignSystem.Spacing.md + 8)
                            #else
                            .padding(.leading, DesignSystem.Spacing.md + 5)
                            .padding(.trailing, DesignSystem.Spacing.md + 5)
                            .padding(.top, DesignSystem.Spacing.md)
                            #endif
                            .multilineTextAlignment(.leading)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: 80)
            } else {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(DesignSystem.Typography.body)
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                    .padding(.vertical, DesignSystem.Spacing.lg)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .focused($internalFocus)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                .fill(DesignSystem.Colors.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                        .stroke(
                            showsFocusRing ? DesignSystem.Colors.accent : DesignSystem.Colors.border,
                            lineWidth: showsFocusRing ? 1.5 : 0.5
                        )
                )
        )
        .onAppear {
            if isFocused != internalFocus {
                internalFocus = isFocused
            }
        }
        .onChange(of: internalFocus) { _, newValue in
            if isFocused != newValue {
                isFocused = newValue
            }
        }
        .onChange(of: isFocused) { _, newValue in
            if internalFocus != newValue {
                internalFocus = newValue
            }
        }
    }
}

// MARK: - Keyboard focus variant

struct FocusableModernTaskTextField<Field: Hashable>: View {
    @Binding var text: String
    let placeholder: String
    let isMultiline: Bool
    let focusTag: Field
    @FocusState.Binding var focusedField: Field?

    init(
        text: Binding<String>,
        placeholder: String,
        isMultiline: Bool,
        focusTag: Field,
        focusedField: FocusState<Field?>.Binding
    ) {
        self._text = text
        self.placeholder = placeholder
        self.isMultiline = isMultiline
        self.focusTag = focusTag
        self._focusedField = focusedField
    }

    private var ringFocused: Bool { focusedField == focusTag }

    var body: some View {
        Group {
            if isMultiline {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $text)
                        .font(DesignSystem.Typography.body)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .padding(.horizontal, DesignSystem.Spacing.md)
                        .padding(.vertical, DesignSystem.Spacing.md)
                        .frame(maxWidth: .infinity, minHeight: 80, alignment: .topLeading)
                        .background(Color.clear)
                        .scrollContentBackground(.hidden)
                        .focused($focusedField, equals: focusTag)
                        .accessibilityLabel(placeholder)

                    if text.isEmpty {
                        Text(placeholder)
                            .font(DesignSystem.Typography.body)
                            .foregroundColor(DesignSystem.Colors.textTertiary)
                            #if os(iOS)
                            .padding(.leading, DesignSystem.Spacing.md + 5)
                            .padding(.trailing, DesignSystem.Spacing.md + 5)
                            .padding(.top, DesignSystem.Spacing.md + 8)
                            #else
                            .padding(.leading, DesignSystem.Spacing.md + 5)
                            .padding(.trailing, DesignSystem.Spacing.md + 5)
                            .padding(.top, DesignSystem.Spacing.md)
                            #endif
                            .multilineTextAlignment(.leading)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: 80)
            } else {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(DesignSystem.Typography.body)
                    .foregroundColor(DesignSystem.Colors.textPrimary)
                    .padding(.horizontal, DesignSystem.Spacing.lg)
                    .padding(.vertical, DesignSystem.Spacing.lg)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .focused($focusedField, equals: focusTag)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                .fill(DesignSystem.Colors.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.lg)
                        .stroke(
                            ringFocused ? DesignSystem.Colors.accent : DesignSystem.Colors.border,
                            lineWidth: ringFocused ? 1.5 : 0.5
                        )
                )
        )
    }
}
