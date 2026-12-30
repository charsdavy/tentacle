import SwiftUI
import TentacleKit
import MultiPlatformKit
import UniformTypeIdentifiers
import QuickLookThumbnailing

extension TerminalSurface {
    var bracketed: Bool { terminal.terminalInputStateSnapshot()?.bracketedPasteMode == true }

    func reviewPaste(_ raw: String) {
        guard !raw.isEmpty else { return }
        if model.reviewPastes || TerminalPaste.requiresReview(raw) || !model.isWriter {
            if !model.composeDraft.isEmpty { model.composeDraft.append("\n") }
            model.composeDraft.append(TerminalPaste.plain(raw))
            compose()
        } else {
            model.input(TerminalPaste.encode(raw, bracketed: bracketed, send: false))
        }
    }

    public func compose() {
        let theme = appliedTheme ?? .light
        #if os(macOS)
        guard let window, window.attachedSheet == nil else { return }
        let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: 380),
                            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        sheet.backgroundColor = theme.background.platformColor
        sheet.title = L10n.string(.composeText)
        sheet.contentViewController = NSHostingController(rootView: TerminalComposer(surface: self) { [weak sheet, weak self] in
            guard let sheet else { return }
            sheet.sheetParent?.endSheet(sheet)
            self?.window?.makeFirstResponder(self?.terminal)
        }.environment(\.terminalTheme, theme))
        sheet.setContentSize(NSSize(width: 580, height: 380))
        window.beginSheet(sheet)
        #else
        var node: UIResponder? = self
        while let current = node, !(current is UIViewController) { node = current.next }
        guard let presenter = node as? UIViewController, presenter.presentedViewController == nil else { return }
        terminal.resignFirstResponder()
        // The terminal accessory disappears while the editor takes focus.
        // UIKit's layout guide tracks the final keyboard frame after rotation.
        let sheet = UIViewController()
        sheet.view.backgroundColor = theme.background.platformColor
        let editor = UIHostingController(rootView: TerminalComposer(surface: self) { [weak presenter] in
            presenter?.dismiss(animated: true)
        }.environment(\.terminalTheme, theme).ignoresSafeArea(.keyboard))
        sheet.addChild(editor)
        sheet.view.addSubview(editor.view)
        editor.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            editor.view.leadingAnchor.constraint(equalTo: sheet.view.safeAreaLayoutGuide.leadingAnchor),
            editor.view.trailingAnchor.constraint(equalTo: sheet.view.safeAreaLayoutGuide.trailingAnchor),
            editor.view.topAnchor.constraint(equalTo: sheet.view.safeAreaLayoutGuide.topAnchor),
            editor.view.bottomAnchor.constraint(equalTo: sheet.view.keyboardLayoutGuide.topAnchor)
        ])
        editor.didMove(toParent: sheet)
        sheet.isModalInPresentation = true
        sheet.modalPresentationStyle = UIDevice.current.userInterfaceIdiom == .phone ? .fullScreen : .formSheet
        presenter.present(sheet, animated: true)
        #endif
    }
}

private struct TerminalComposer: View {
    @Environment(\.terminalTheme) private var theme
    let surface: TerminalSurface
    let close: () -> Void
    @State private var error = ""
    @State private var picking = false
    @State private var pending = false
    @State private var review = false
    private var files: [TerminalAttachment] {
        get { model.draftAttachments }
        nonmutating set { model.draftAttachments = newValue }
    }
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var height
    private var compact: Bool { height == .compact }
    private var topActions: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    #else
    private let compact = false
    private let topActions = false
    #endif
    @FocusState private var editing: Bool
    private var model: TerminalModel { surface.model }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 12) {
            HStack {
                if compact {
                    Menu {
                        Toggle(L10n.string(.composePreview), isOn: $review)
                    } label: { Image(systemName: "ellipsis.circle") }
                } else {
                    Text(L10n.string(.composeText)).font(.headline)
                }
                Text(model.inputDestination).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(L10n.string(.commonClose), action: close).keyboardShortcut(.cancelAction)
            }
            if topActions { actions }
            TextEditor(text: Binding(get: { model.composeDraft }, set: { model.composeDraft = $0 }))
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled().focused($editing).scrollContentBackground(.hidden)
                .padding(compact ? 1 : 6).frame(minHeight: 58).background(theme.surfaceBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(.secondary.opacity(0.3)))
            if !files.isEmpty && !compact {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(files, id: \.requestID) { file in
                            Button {
                                files.removeAll { $0.requestID == file.requestID }
                                file.clean()
                            } label: {
                                HStack {
                                    FileThumbnail(url: file.url)
                                    Text(file.url.lastPathComponent).lineLimit(1).frame(maxWidth: 125)
                                    Image(systemName: "xmark.circle")
                                }
                            }.buttonStyle(.borderless)
                        }
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            if !surface.bracketed && model.composeDraft.contains(where: \.isNewline) {
                Text(L10n.string(.composePlain)).font(.caption).foregroundStyle(.orange)
            }
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.red) }
            if !compact {
                Toggle(L10n.string(.composePreview), isOn: $review).font(.caption)
            }
            if !topActions { actions }
        }
        .onChange(of: review) { _, value in model.reviewPastes = value }
        .padding(compact ? 6 : 16)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 290)
        #endif
        .foregroundStyle(theme.foreground.swiftUIColor)
        .tint(theme.symbolColor(theme.accent).swiftUIColor)
        .background(theme.background.swiftUIColor.ignoresSafeArea())
        .disabled(pending)
        .interactiveDismissDisabled(pending)
        .onAppear { editing = true; review = model.reviewPastes }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            do {
                let urls = try result.get()
                guard urls.count + files.count <= 10 else { error = L10n.string(.attachLimit); return }
                for url in urls {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    files.append(try .stage(url))
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private var actions: some View {
        HStack {
            Button { picking = true } label: { Image(systemName: "paperclip").foregroundStyle(theme.symbolColor(theme.accent).swiftUIColor) }
                .accessibilityLabel(L10n.string(.attachFiles))
            if compact && !files.isEmpty {
                Menu("\(files.count)") {
                    ForEach(files, id: \.requestID) { file in
                        Button(file.url.lastPathComponent, role: .destructive) {
                            files.removeAll { $0.requestID == file.requestID }
                            file.clean()
                        }
                    }
                }
            }
            if pending { ProgressView().controlSize(.small) }
            Spacer()
            if model.composeDraft.utf8.count > 900_000 {
                Button(L10n.string(.composeFile)) {
                    guard files.count < 10 else { error = L10n.string(.attachLimit); return }
                    do { files.append(try .stage(text: model.composeDraft)); model.composeDraft = "" }
                    catch { self.error = error.localizedDescription }
                }
            } else {
                Button(L10n.string(.attachInsert)) { submit(false) }
                Button(L10n.string(.composeSend)) { submit(true) }
                    .keyboardShortcut(.return, modifiers: .command)
                    #if os(macOS)
                    .buttonStyle(TerminalPrimaryButtonStyle())
                    #else
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(TerminalTheme.labelColor(on: theme.symbolColor(theme.accent)).swiftUIColor)
                    #endif
            }
        }
    }

    private func submit(_ send: Bool) {
        guard !pending, !model.composeDraft.isEmpty || !files.isEmpty else { return }
        guard model.isWriter, model.isConnected, model.isFocused else {
            error = L10n.string(.composeRetry)
            return
        }
        let target = model.inputTarget
        let bracketed = surface.bracketed
        pending = true
        Task {
            defer { pending = false }
            do {
                var parts = [model.composeDraft]
                for file in files { parts.append(try await model.resolveAttachment(file)) }
                let text = parts.filter { !$0.isEmpty }.joined(separator: " ")
                let data = TerminalPaste.encode(text, bracketed: bracketed, send: send)
                guard surface.bracketed == bracketed, await model.submitPaste(data, target: target) else {
                    error = L10n.string(.composeRetry)
                    return
                }
                model.composeDraft = ""
                files.forEach { $0.clean() }
                files = []
                close()
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct FileThumbnail: View {
    let url: URL
    @State private var thumbnail: CGImage?
    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 2).resizable().scaledToFit()
            } else { Image(systemName: "doc") }
        }.frame(width: 32, height: 32)
        .task(id: url) {
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 32, height: 32), scale: 2, representationTypes: .thumbnail)
            thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
        }
    }
}
