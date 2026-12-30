import Foundation
import SwiftUI
import MultiPlatformKit
import TentacleKit
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

@MainActor final class AttachmentPanel: NSObject {
    weak var surface: TerminalSurface?
    private var job: Task<Void, Never>?
    private var banner: PlatformView?
    private var files: [TerminalAttachment] = []
    private var generation = UUID()
    private var original: TerminalModel.InputTarget?
    private var resolved = ""
    var textPaste: ((String) -> Void)?

    func paste() {
        do {
            #if os(macOS)
            let board = NSPasteboard.general
            if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                start(urls.map { TerminalAttachment(url: $0) })
                return
            }
            if let png = board.data(forType: .png) ?? board.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) {
                start([try .stage(png: png)])
                return
            }
            let text = board.string(forType: .string)
            #else
            let board = UIPasteboard.general
            if board.hasImages, let png = board.image?.pngData() {
                start([try .stage(png: png)])
                return
            }
            let text = board.string
            #endif
            if let text { textPaste?(text) }
        } catch { show(error.localizedDescription) }
    }

    func start(_ items: [TerminalAttachment], target: TerminalModel.InputTarget? = nil) {
        guard let surface, files.isEmpty, !items.isEmpty, items.count <= 10 else {
            items.forEach { $0.clean() }
            if files.isEmpty { show(L10n.string(.attachLimit)) }
            return
        }
        files = items
        original = target ?? surface.model.inputTarget
        upload()
    }

    private func upload() {
        guard let model = surface?.model else { return }
        let current = generation
        job = Task { [weak self, files] in
            do {
                var paths = [String]()
                for (index, file) in files.enumerated() {
                    try Task.checkCancellation()
                    self?.show("↑ \(index + 1)/\(files.count)  " + file.url.lastPathComponent)
                    paths.append(try await model.resolveAttachment(file))
                }
                guard let self, current == generation, !Task.isCancelled else { return }
                resolved = paths.joined(separator: " ") + " "
                insert(original)
            } catch {
                guard let self, current == generation, !Task.isCancelled else { return }
                show(error.localizedDescription, L10n.string(.commonRetry)) { [weak self] in self?.upload() }
            }
        }
    }

    private func insert(_ target: TerminalModel.InputTarget?) {
        guard let model = surface?.model else { return }
        if let target, model.insert(Data(resolved.utf8), into: target) {
            cancel()
        } else {
            show(L10n.string(.attachTarget), L10n.string(.attachInsert)) { [weak self] in
                guard let self, model.isFocused else { return }
                if !model.isWriter { model.prepareForInput(); return }
                self.insert(model.inputTarget)
            }
        }
    }

    func cancel() {
        generation = UUID()
        job?.cancel()
        job = nil
        files.forEach { $0.clean() }
        files.removeAll()
        resolved = ""
        banner?.removeFromSuperview()
        banner = nil
    }

    func show(_ text: String, _ action: String? = nil, perform: @escaping () -> Void = {}) {
        guard let surface else { return }
        banner?.removeFromSuperview()
        let row = HStack {
            Text(text).font(.callout).lineLimit(2).truncationMode(.middle)
            if let action { Button(action, action: perform).fixedSize() }
            Button { [weak self] in self?.cancel() } label: { Image(systemName: "xmark.circle.fill") }
                .accessibilityLabel(L10n.string(.commonCancel))
        }.buttonStyle(.borderless).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        #if os(macOS)
        let view = NSHostingView(rootView: row)
        #else
        let view = UIHostingConfiguration { row }.margins(.all, 0).makeContentView()
        #endif
        view.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: surface.topAnchor, constant: 6),
            view.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
            view.widthAnchor.constraint(lessThanOrEqualTo: surface.widthAnchor, constant: -12)
        ])
        banner = view
    }
}

#if os(iOS)
extension AttachmentPanel: UIDocumentPickerDelegate, PHPickerViewControllerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate, UIDropInteractionDelegate {
    func menu(_ vc: UIViewController) -> UIMenu {
        var actions = [
            UIAction(title: L10n.string(.composeText), image: UIImage(systemName: "square.and.pencil")) { [weak self] _ in
                self?.surface?.compose()
            },
            UIAction(title: L10n.string(.attachFiles), image: UIImage(systemName: "folder")) { [weak self, weak vc] _ in
                let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
                picker.allowsMultipleSelection = true
                picker.delegate = self
                vc?.present(picker, animated: true)
            },
            UIAction(title: L10n.string(.attachPhoto), image: UIImage(systemName: "photo")) { [weak self, weak vc] _ in
                var config = PHPickerConfiguration()
                config.selectionLimit = 10
                config.selection = .ordered
                config.filter = .images
                let picker = PHPickerViewController(configuration: config)
                picker.delegate = self
                vc?.present(picker, animated: true)
            }
        ]
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            actions.append(UIAction(title: L10n.string(.attachCamera), image: UIImage(systemName: "camera")) { [weak self, weak vc] _ in
                let picker = UIImagePickerController()
                picker.sourceType = .camera
                picker.delegate = self
                vc?.present(picker, animated: true)
            })
        }
        actions.append(UIAction(title: L10n.string(.keyPaste), image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in self?.paste() })
        return UIMenu(children: actions)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        start(urls.map { TerminalAttachment(url: $0) })
    }
    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        guard let data = (info[.originalImage] as? UIImage)?.pngData() else { return }
        do { start([try .stage(png: data)]) } catch { show(error.localizedDescription) }
    }
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        load(results.map(\.itemProvider))
    }
    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        session.hasItemsConforming(toTypeIdentifiers: [UTType.data.identifier])
    }
    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: .copy)
    }
    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        load(session.items.map(\.itemProvider))
    }
    private func load(_ providers: [NSItemProvider]) {
        guard !providers.isEmpty else { return }
        guard providers.count <= 10 else { show(L10n.string(.attachLimit)); return }
        let target = surface?.model.inputTarget
        Task {
            var items: [TerminalAttachment] = []
            do {
                for p in providers {
                    guard let type = p.registeredTypeIdentifiers.first else { throw CocoaError(.fileReadUnsupportedScheme) }
                    let file: TerminalAttachment = try await withCheckedThrowingContinuation { continuation in
                        p.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                            continuation.resume(with: Result {
                                guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                                return try TerminalAttachment.stage(url)
                            })
                        }
                    }
                    items.append(file)
                }
                start(items, target: target)
            } catch {
                items.forEach { $0.clean() }
                show(error.localizedDescription)
            }
        }
    }
}
#endif
