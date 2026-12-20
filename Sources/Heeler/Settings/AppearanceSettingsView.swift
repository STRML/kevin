import SwiftUI

/// Settings › Appearance: the theme, which terminals, Chat and the app all
/// wear, then the terminal's and Chat's own font and text size, each surface
/// in its section. Pushed from the settings root, which owns the
/// NavigationStack.
struct AppearanceSettingsView: View {
    let terminal: TerminalSettings
    let appearance: AppAppearanceSettings

    var body: some View {
        Form {
            ThemeSection(terminal: terminal, appearance: appearance)
            AppIconSection()
            TerminalAppearanceSection(terminal: terminal)
            ChatAppearanceSection()
        }
        .readableColumnPage()
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Which appearance is in force, and the theme each appearance wears, each
/// slot opening a picker with its own live preview.
private struct ThemeSection: View {
    let terminal: TerminalSettings
    let appearance: AppAppearanceSettings

    var body: some View {
        Section {
            modePicker
            themePickerLink(for: .light)
            themePickerLink(for: .dark)
        } header: {
            Text("Theme")
        }
    }

    /// A menu picker, not a pushed screen: three options do not earn a
    /// navigation level.
    private var modePicker: some View {
        Picker(
            selection: Binding(
                get: { appearance.selection },
                set: { appearance.select($0) })
        ) {
            ForEach(AppAppearanceOption.allCases) { @Sendable option in
                Text(option.title).tag(option)
            }
        } label: {
            Text("Mode")
        }
    }

    private func themePickerLink(for scheme: ColorScheme) -> some View {
        NavigationLink {
            TerminalThemePickerView(terminal: terminal, scheme: scheme)
        } label: {
            HStack(spacing: 12) {
                TerminalThemeSwatchCard(
                    option: terminal.themes.selection(for: scheme),
                    scheme: scheme, compact: true
                )
                .frame(width: 54, height: 38)
                .accessibilityHidden(true)
                Text(scheme == .dark ? String(localized: "Dark Mode") : String(localized: "Light Mode"))
                Spacer(minLength: 12)
                Text(terminal.themes.selection(for: scheme).title)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityValue(terminal.themes.selection(for: scheme).title)
    }
}

/// User-selectable Home Screen app icons. `nil` selects the primary
/// `AppIcon.icon` (Obsidian); alternate names match `.appiconset` bundles
/// in `AppIcons.xcassets`.
enum AppIconOption: String, CaseIterable, Identifiable, Sendable {
    case obsidian
    case crt
    case k
    case legacy

    var id: String { rawValue }

    var alternateIconName: String? {
        switch self {
        case .obsidian: nil
        case .crt: "AppIconCRT"
        case .k: "AppIconK"
        case .legacy: "AppIconLegacy"
        }
    }

    var title: String {
        switch self {
        case .obsidian: String(localized: "Obsidian")
        case .crt: String(localized: "Sage CRT")
        case .k: String(localized: "Hidden K")
        case .legacy: String(localized: "Legacy")
        }
    }

    var subtitle: String {
        switch self {
        case .obsidian: String(localized: "Liquid glass terminal")
        case .crt: String(localized: "Retro pocket CRT")
        case .k: String(localized: "Electric blue monogram")
        case .legacy: String(localized: "Original Kevin dog")
        }
    }

    var previewImageName: String {
        switch self {
        case .obsidian: "AppIconPreviewObsidian"
        case .crt: "AppIconPreviewCRT"
        case .k: "AppIconPreviewK"
        case .legacy: "AppIconPreviewLegacy"
        }
    }

    static func current(for alternateIconName: String?) -> AppIconOption {
        allCases.first { $0.alternateIconName == alternateIconName } ?? .obsidian
    }
}

private struct AppIconSection: View {
    @State private var selected: AppIconOption = .current(for: UIApplication.shared.alternateIconName)
    @State private var errorMessage: String?

    var body: some View {
        Section {
            ForEach(AppIconOption.allCases) { option in
                Button {
                    select(option)
                } label: {
                    HStack(spacing: 12) {
                        Image(option.previewImageName)
                            .resizable()
                            .aspectRatio(1, contentMode: .fill)
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                            )
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.title)
                                .foregroundStyle(.primary)
                            Text(option.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        if selected == option {
                            Image(systemName: "checkmark")
                                .fontWeight(.semibold)
                                .foregroundStyle(.tint)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.appearance.appIcon.\(option.rawValue)")
                .accessibilityAddTraits(selected == option ? .isSelected : [])
            }
        } header: {
            Text("App Icon")
        } footer: {
            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
            }
        }
    }

    private func select(_ option: AppIconOption) {
        guard option != selected else { return }
        guard UIApplication.shared.supportsAlternateIcons else { return }
        errorMessage = nil
        UIApplication.shared.setAlternateIconName(option.alternateIconName) { error in
            Task { @MainActor in
                if let error {
                    errorMessage = error.localizedDescription
                } else {
                    selected = option
                }
            }
        }
    }
}

/// The terminal's font and text size.
private struct TerminalAppearanceSection: View {
    let terminal: TerminalSettings
    @AppStorage(TerminalClickConfirmation.defaultsKey) private var confirmsTaps = true
    @AppStorage(TerminalNativeScroll.defaultsKey) private var slidesPixels = true

    var body: some View {
        Section {
            Picker(
                "Font",
                selection: Binding(
                    get: { terminal.fonts.selection },
                    set: { terminal.fonts.select($0) })
            ) {
                ForEach(terminal.fonts.availableOptions) { @Sendable option in
                    Text(option.title).tag(option)
                }
            }
            TerminalTextSizeControl(zoom: terminal.zoom)
            Toggle("Confirm taps in terminal", isOn: $confirmsTaps)
                .accessibilityIdentifier("settings.terminal.confirmTaps")
            Toggle("Smooth pixel scrolling", isOn: $slidesPixels)
                .accessibilityIdentifier("settings.terminal.pixelScrolling")
        } header: {
            Text("Terminal")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text("Pinching a terminal to zoom changes its text size too, and it sticks.")
                Text("Smooth pixel scrolling uses a native iOS scroll view over local terminal history for 120 Hz inertia and rubber-banding. Turn off to step in whole rows.")
            }
        }
    }
}

/// Where Fold Finished Turns is kept. Off by default so assistant prose stays
/// inline while tool runs and reasoning still collapse cleanly.
enum ChatFoldSettings {
    static let defaultsKey = "chat.fold-finished-turns"
    static let defaultValue = false
}

/// The conversation's font and text size with a sample in them, and Fold
/// Finished Turns, which is how a turn reads once it ends.
private struct ChatAppearanceSection: View {
    @AppStorage(ChatTextSettings.fontKey) private var font = ChatFontOption.system
    @AppStorage(ChatFoldSettings.defaultsKey) private var foldsFinishedTurns = ChatFoldSettings.defaultValue

    var body: some View {
        Section {
            Picker("Font", selection: $font) {
                ForEach(ChatFontOption.allCases) { @Sendable option in
                    Text(option.title).tag(option)
                }
            }
            .accessibilityIdentifier("settings.chat.font")
            ChatTextSizeControl()
            AgentDensityPicker()
            Toggle("Fold Finished Turns", isOn: $foldsFinishedTurns)
                .accessibilityIdentifier("settings.chat.foldFinishedTurns")
        } header: {
            Text("Chat")
        } footer: {
            Text(
                String(localized: "Code stays monospaced, and the text size follows the system's from there. A finished turn's steps fold behind one line above its answer; a turn stays open while it runs or while its background work does."))
        }
    }
}

private struct ChatTextSizeControl: View {
    @AppStorage(ChatTextSettings.sizeOffsetKey) private var stored = ChatTextSettings.defaultPercent
    @AppStorage(ChatTextSettings.fontKey) private var font = ChatFontOption.system
    @Environment(\.dynamicTypeSize) private var category

    private var percent: Int { ChatTextSettings.percent(stored: stored) }

    var body: some View {
        Stepper(value: Binding(get: { percent }, set: { stored = $0 }), in: ChatTextSettings.percentRange, step: 5) {
            LabeledContent("Chat text size") { Text(Double(percent) / 100, format: .percent).monospacedDigit() }
        }
        .accessibilityValue(Text(Double(percent) / 100, format: .percent))
        .accessibilityIdentifier("settings.chat.textSize")
        Text("Agents reply here as they would in Chat.")
            .font(ChatSemanticFonts(size: category, percent: percent).body)
            .fontDesign(font.design)
            .accessibilityIdentifier("settings.chat.textSample")
        Button("Reset Chat text size") { stored = ChatTextSettings.defaultPercent }
            .disabled(percent == ChatTextSettings.defaultPercent)
    }
}

private struct TerminalTextSizeControl: View {
    let zoom: TerminalZoomSettings
    var body: some View {
        Stepper(value: Binding(get: { zoom.fontSize }, set: { zoom.setFontSize($0) }),
                in: TerminalZoomSettings.range, step: 1) {
            LabeledContent("Terminal text size") { Text(Double(zoom.percent) / 100, format: .percent).monospacedDigit() }
        }
        .accessibilityValue(Text(Double(zoom.percent) / 100, format: .percent))
        Button("Reset Terminal text size") { zoom.setFontSize(TerminalZoomSettings.defaultFontSize) }
            .disabled(zoom.fontSize == TerminalZoomSettings.defaultFontSize)
    }
}

private struct AgentDensityPicker: View {
    @AppStorage(AgentDisplayDensity.key) private var density = AgentDisplayDensity.defaultValue
    var body: some View {
        Picker("Density", selection: $density) {
            ForEach(AgentDisplayDensity.allCases, id: \.self) { value in
                Text(verbatim: value.title).tag(value)
            }
        }
    }
}

struct AgentDisplaySheet: View {
    let terminal: TerminalSettings
    let openSettings: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            Form {
                Section { ChatTextSizeControl() }
                Section {
                    TerminalTextSizeControl(zoom: terminal.zoom)
                    TerminalThemePreview(theme: terminal.themes.terminalTheme(for: colorScheme),
                                         fontSize: terminal.zoom.fontSize)
                        .frame(height: 86)
                }
                Section { AgentDensityPicker() }
                if let openSettings {
                    Section { Button("All Settings", systemImage: "gearshape", action: openSettings) }
                }
            }
            .navigationTitle("Display")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}
