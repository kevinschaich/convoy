import UIKit
import UniformTypeIdentifiers

/// Files dragged from another app onto the picture go to the Mac and are dropped where they are let go.
/// While they are held over it, the Mac holds a drag of its own there, so the app under them shows
/// where they would land.
final class FileDropHandler: NSObject, UIDropInteractionDelegate {
    private let session: ViewerSession
    private weak var view: StreamView?
    private var dropID: String?
    private var lastPlace = (x: -1.0, y: -1.0)

    init(session: ViewerSession, view: StreamView) {
        self.session = session
        self.view = view
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle drop: UIDropSession) -> Bool {
        // Not a file this app is itself offering from the Mac, and only things that are files.
        drop.localDragSession == nil && drop.hasItemsConforming(toTypeIdentifiers: [UTType.data.identifier])
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter drop: UIDropSession) {
        guard let view else { return }
        let id = UUID().uuidString
        dropID = id
        lastPlace = view.place(of: drop.location(in: view))
        let names = drop.items.map { $0.itemProvider.suggestedName ?? "File" }
        session.handle(.entered(id: id, names: names, x: lastPlace.x, y: lastPlace.y))
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate drop: UIDropSession) -> UIDropProposal {
        if let view, let dropID {
            let place = view.place(of: drop.location(in: view))
            if place != lastPlace {
                lastPlace = place
                session.handle(.moved(id: dropID, x: place.x, y: place.y))
            }
        }
        return UIDropProposal(operation: .copy)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit drop: UIDropSession) {
        if let dropID { session.handle(.left(id: dropID)) }
        dropID = nil
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop drop: UIDropSession) {
        guard let view, let id = dropID else { return }
        dropID = nil
        let place = view.place(of: drop.location(in: view))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drop-" + id)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Each file is copied out of its app first: the copy it lends lasts only while it is being read.
        let group = DispatchGroup()
        let copies = Copies()
        for (index, item) in drop.items.enumerated() {
            let provider = item.itemProvider
            guard let type = provider.registeredContentTypes.first(where: { $0.conforms(to: .data) }) else { continue }
            group.enter()
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
                defer { group.leave() }
                guard let url else { return }
                var name = provider.suggestedName ?? url.deletingPathExtension().lastPathComponent
                if (name as NSString).pathExtension.isEmpty, !url.pathExtension.isEmpty { name += "." + url.pathExtension }
                let copy = folder.appendingPathComponent("\(index)").appendingPathComponent(name)
                try? FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard (try? FileManager.default.copyItem(at: url, to: copy)) != nil else { return }
                copies.add(copy, at: index)
            }
        }
        group.notify(queue: .main) { [weak self] in
            let ordered = copies.inOrder
            guard let self, !ordered.isEmpty else {
                self?.session.handle(.left(id: id))
                try? FileManager.default.removeItem(at: folder)
                return
            }
            self.session.handle(.dropped(id: id, files: ordered, x: place.x, y: place.y)) {
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd drop: UIDropSession) {
        if let dropID { session.handle(.left(id: dropID)) }
        dropID = nil
    }
}

/// The copies of dropped files, as each finishes, on whichever queue it finishes on.
private final class Copies: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [Int: URL] = [:]

    func add(_ file: URL, at index: Int) {
        lock.lock()
        files[index] = file
        lock.unlock()
    }

    var inOrder: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return files.keys.sorted().compactMap { files[$0] }
    }
}

/// Files dragged on the Mac and carried out of the picture: a card for them, which can be dragged
/// into another app or tapped to save them in Files. Each is fetched from the Mac only when taken.
final class OfferedFilesCard: UIVisualEffectView, UIDragInteractionDelegate {
    var onPresent: ((UIViewController) -> Void)?
    private let session: ViewerSession
    private var files: [RemoteFile] = []
    private let titleLabel = UILabel()
    private var hideWork: DispatchWorkItem?

    init(session: ViewerSession) {
        self.session = session
        super.init(effect: Glass.surface)
        Glass.shape(self, radius: 20)
        isHidden = true

        let icon = UIImageView(image: UIImage(systemName: "doc.fill"))
        icon.tintColor = .white
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 22)
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .white
        let hint = UILabel()
        hint.text = "Drag into another app, or tap to save"
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = UIColor(white: 1, alpha: 0.6)
        let text = UIStackView(arrangedSubviews: [titleLabel, hint])
        text.axis = .vertical
        text.spacing = 2
        var closeConfiguration = UIButton.Configuration.plain()
        closeConfiguration.image = UIImage(systemName: "xmark.circle.fill")
        closeConfiguration.baseForegroundColor = UIColor(white: 1, alpha: 0.5)
        let close = UIButton(configuration: closeConfiguration, primaryAction: UIAction { [weak self] _ in self?.dismiss() })
        close.accessibilityLabel = "Dismiss"
        let row = UIStackView(arrangedSubviews: [icon, text, close])
        row.spacing = 12
        row.alignment = .center
        row.isLayoutMarginsRelativeArrangement = true
        row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            row.topAnchor.constraint(equalTo: contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
        let drag = UIDragInteraction(delegate: self)
        drag.isEnabled = true
        addInteraction(drag)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(save)))
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    func offer(_ files: [RemoteFile]) {
        self.files = files
        titleLabel.text = files.count == 1 ? files[0].name : "\(files.count) files"
        isHidden = false
        alpha = 1
        // It stays a minute, long enough to take the files somewhere.
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.dismiss() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: work)
    }

    private func dismiss() {
        hideWork?.cancel()
        UIView.animate(withDuration: 0.2, animations: { self.alpha = 0 }, completion: { _ in self.isHidden = true })
    }

    private func place(for file: RemoteFile) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("taken-" + UUID().uuidString)
            .appendingPathComponent(file.name)
    }

    private func fetch(_ file: RemoteFile, completion: @escaping (URL?) -> Void) {
        let destination = place(for: file)
        try? FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        session.fetch(file, to: destination) { arrived in completion(arrived ? destination : nil) }
    }

    func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning drag: UIDragSession) -> [UIDragItem] {
        files.map { file in
            let provider = NSItemProvider()
            provider.suggestedName = file.name
            let type = UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data
            // Asked for on any queue, when the file is dropped somewhere.
            provider.registerFileRepresentation(for: type, visibility: .all, openInPlace: false) { [weak self] completion in
                DispatchQueue.main.async {
                    guard let self else {
                        completion(nil, false, CocoaError(.fileReadUnknown))
                        return
                    }
                    self.fetch(file) { url in completion(url, false, url == nil ? CocoaError(.fileReadUnknown) : nil) }
                }
                return nil
            }
            return UIDragItem(itemProvider: provider)
        }
    }

    /// Fetches every file and offers to save them in Files.
    @objc private func save() {
        let wanted = files
        var arrived: [URL] = []
        let group = DispatchGroup()
        for file in wanted {
            group.enter()
            fetch(file) { url in
                DispatchQueue.main.async {
                    if let url { arrived.append(url) }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard !arrived.isEmpty else { return }
            self?.onPresent?(UIDocumentPickerViewController(forExporting: arrived, asCopy: true))
        }
    }
}
