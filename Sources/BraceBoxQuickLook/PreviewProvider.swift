import Foundation
import QuickLookUI
import UniformTypeIdentifiers
import os

/// Quick Look (Space in Finder) for todo lists: the checklist as BraceBox shows it, read-only.
/// Its own process, sandboxed; it reads only the file being previewed. TodoList.swift and
/// TodoHTML.swift are the app's own (linked here), so both read a list the same way.
@objc(BraceBoxTodoPreview)
final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    private static let log = Logger(subsystem: "dev.oknice.bracebox.quicklook", category: "preview")

    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let url = request.fileURL
        // A few megabytes are thousands of items; beyond that the preview shows the first lines.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 4 << 20) ?? Data()
        let page = TodoHTML.page(TodoHTML.text(data), title: url.lastPathComponent)
        Self.log.debug("Previewing \(data.count) bytes as \(page.utf8.count) bytes of HTML")
        return QLPreviewReply(dataOfContentType: .html, contentSize: CGSize(width: 720, height: 820)) { _ in Data(page.utf8) }
    }
}
