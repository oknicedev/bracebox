import AppKit

/// Files dropped on a document window open (in tabs, as File › Open would); folders show in the
/// sidebar; with ⌥ held, a dropped file is compared with the current one instead.
enum FileDrop {
    static func urls(_ pb: NSPasteboard) -> [URL] {
        (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    static func hasFiles(_ pb: NSPasteboard) -> Bool {
        pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    /// For tests: the last files handed to File › Open by a drop.
    static var lastOpened: [URL] = []

    static func handle(_ urls: [URL], in window: NSWindow?, compare: Bool) -> Bool {
        guard !urls.isEmpty else { return false }
        let wc = window?.windowController as? DocWindowController
        if compare, let wc, let u = urls.first, !isFolder(u) {
            wc.compare(with: u)
            return true
        }
        var files: [URL] = []
        for u in urls {
            if isFolder(u) {
                wc?.showFolderInSidebar(u)
            } else {
                files.append(u)
            }
        }
        lastOpened = files
        files.forEach(open)
        return true
    }

    /// The self-test sets this: it runs the bare executable, which has no document types, so a
    /// real open would only put up a "cannot open files in the JSON format" alert. Also keeps
    /// expected errors (like a refused rename) from showing alerts during the test.
    static var dryRun = false

    /// File › Open for one file, with any error shown.
    static func open(_ u: URL) {
        guard !dryRun else { return }
        NSDocumentController.shared.openDocument(withContentsOf: u, display: true) { _, _, error in
            if let error, (error as NSError).code != NSUserCancelledError { NSApp.presentError(error) }
        }
    }

    static func isFolder(_ u: URL) -> Bool {
        let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        return v?.isDirectory == true && v?.isPackage != true
    }
}

/// The window's content: catches file drops anywhere not handled by a subview.
final class DropView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        FileDrop.hasFiles(sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        FileDrop.handle(FileDrop.urls(sender.draggingPasteboard), in: window, compare: NSEvent.modifierFlags.contains(.option))
    }
}

/// The Text mode editor: dropped files open rather than having their paths typed in. Dropped
/// text still inserts as usual.
final class DropTextView: NSTextView {
    private func isFileDrag(_ s: NSDraggingInfo) -> Bool { FileDrop.hasFiles(s.draggingPasteboard) }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isFileDrag(sender) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        isFileDrag(sender) ? .copy : super.draggingUpdated(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isFileDrag(sender) ? true : super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard isFileDrag(sender) else { return super.performDragOperation(sender) }
        return FileDrop.handle(FileDrop.urls(sender.draggingPasteboard), in: window, compare: NSEvent.modifierFlags.contains(.option))
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let s = sender, isFileDrag(s) { return }
        super.concludeDragOperation(sender)
    }
}
