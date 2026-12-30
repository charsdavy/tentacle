import SwiftUI
import MultiPlatformKit
import TentacleKit

extension CommandKey {
    public var keyboardShortcut: KeyboardShortcut? {
        guard let value = key.first else { return nil }
        var flags: EventModifiers = .command
        if shift { flags.insert(.shift) }
        if control { flags.insert(.control) }
        if option { flags.insert(.option) }
        return KeyboardShortcut(KeyEquivalent(value), modifiers: flags)
    }

    #if os(iOS)
    public var uiModifiers: UIKeyModifierFlags {
        var flags: UIKeyModifierFlags = .command
        if shift { flags.insert(.shift) }
        if control { flags.insert(.control) }
        if option { flags.insert(.alternate) }
        return flags
    }
    #endif
}

public struct ShortcutSettings: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.terminalTheme) private var theme
    @State private var recording: WorkbenchCommand?
    @State private var conflict = false
    @FocusState private var focused: Bool
    private let registry = CommandRegistry.shared
    public init() {}

    public var body: some View {
        VStack {
            HStack {
                Text(L10n.string(.settingsAboutShortcutsSection)).font(.headline)
                Spacer()
                Button(L10n.string(.shortcutReset)) {
                    registry.reset()
                    recording = nil
                    conflict = false
                }
                Button(L10n.string(.commonDone)) { dismiss() }
            }.padding()
            if let recording {
                Text(conflict ? L10n.string(.shortcutConflict) : L10n.string(.shortcutRecord))
                    .foregroundStyle(conflict ? .red : .primary)
                    .focusable().focused($focused)
                    .onKeyPress(phases: .down) { press in
                        if press.key == .escape { self.recording = nil; return .handled }
                        let flags = press.modifiers
                        guard flags.contains(.command) else { return .ignored }
                        let key = CommandKey(String(press.key.character), shift: flags.contains(.shift),
                                             option: flags.contains(.option), control: flags.contains(.control))
                        conflict = !registry.assign(key, to: recording)
                        if !conflict { self.recording = nil }
                        return .handled
                    }
                    .task(id: recording) { focused = true }
            }
            List(registry.commands, id: \.self) { action in
                HStack {
                    Text(action.title)
                    Spacer()
                    Button(recording == action ? "…" : registry.binding(action)?.label ?? "—") {
                        conflict = false
                        recording = recording == action ? nil : action
                    }.buttonStyle(.bordered).monospaced()
                    Button { registry.assign(nil, to: action); recording = nil } label: {
                        Image(systemName: "minus.circle")
                    }.buttonStyle(.borderless).accessibilityLabel(L10n.string(.commonClear))
                }.listRowBackground(theme.surfaceBackground.swiftUIColor)
            }
            .scrollContentBackground(.hidden)
        }
        .foregroundStyle(theme.foreground.swiftUIColor)
        .background(theme.background.swiftUIColor)
        .tint(theme.symbolColor(theme.accent).swiftUIColor)
        .presentationBackground(theme.background.swiftUIColor)
        #if os(macOS)
        .frame(width: 480, height: 480)
        #endif
    }
}

#if os(iOS)
extension CommandRegistry {
    public func keyCommands(_ actions: [WorkbenchCommand], selector: Selector) -> [UIKeyCommand] {
        actions.compactMap { action in
            guard let key = binding(action) else { return nil }
            let command = UIKeyCommand(title: action.title, image: nil, action: selector,
                                       input: key.key, modifierFlags: key.uiModifiers, propertyList: action.rawValue)
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }
}

public struct MobileCommandPalette: View {
    public struct Item: Identifiable {
        public let id, name: String
        private let subtitle: String
        @MainActor public var detail: String {
            if id.hasPrefix("cmd/"), let action = WorkbenchCommand(rawValue: String(id.dropFirst(4))) {
                return CommandRegistry.shared.binding(action)?.label ?? ""
            }
            return subtitle
        }
        let perform: () -> Void
        public init(_ id: String, _ name: String, _ detail: String, perform: @escaping () -> Void) {
            self.id = id
            self.name = name
            self.subtitle = detail
            self.perform = perform
        }
    }
    let items: [Item]
    let close: (@escaping () -> Void) -> Void
    public init(items: [Item], close: @escaping (@escaping () -> Void) -> Void) {
        self.items = items
        self.close = close
    }
    @Environment(\.terminalTheme) private var theme
    @State private var search = ""
    @State private var settings = false
    @AppStorage("palette.last.mobile") private var last = ""
    var results: [Item] {
        let ordered = items.filter { $0.id == last } + items.filter { $0.id != last }
        return PaletteQuery(search).rank(ordered, id: { $0.id }, title: { $0.name }, detail: { $0.detail })
    }

    public var body: some View {
        NavigationStack {
            List(results) { item in
                Button {
                    last = item.id
                    close(item.perform)
                } label: {
                    VStack(alignment: .leading) {
                        Text(item.name).foregroundStyle(theme.foreground.swiftUIColor)
                        if !item.detail.isEmpty { Text(item.detail).font(.caption).foregroundStyle(theme.foreground.swiftUIColor.opacity(0.78)).lineLimit(1) }
                    }
                }
                .listRowBackground(theme.surfaceBackground.swiftUIColor)
            }
            .scrollContentBackground(.hidden)
            .background(theme.background.swiftUIColor)
            .toolbarBackground(theme.background.swiftUIColor, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .navigationTitle(L10n.string(.commandPalette)).navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: Text(L10n.string(.commandSearch)))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.string(.commonClose)) { close({}) } }
                ToolbarItem(placement: .confirmationAction) {
                    Button { settings = true } label: { Image(systemName: "keyboard") }
                        .accessibilityLabel(L10n.string(.settingsAboutShortcutsSection))
                }
            }
            .sheet(isPresented: $settings) { ShortcutSettings() }
        }
        .tint(theme.symbolColor(theme.accent).swiftUIColor)
    }
}
#endif
