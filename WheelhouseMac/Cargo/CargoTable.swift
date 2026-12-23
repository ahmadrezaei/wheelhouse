import SwiftUI
import AppKit
import UniformTypeIdentifiers
import WheelhouseKit

/// The file table (up to 5,000 rows): name, size, modified, mode. Files can be dropped onto it, and rows dragged out as file promises.
struct CargoTable: NSViewRepresentable {
    let path: String
    let entries: [RemoteEntry]
    let canUpload: Bool
    var onSelect: ([RemoteEntry]) -> Void
    var onOpen: (RemoteEntry) -> Void
    var onDownload: ([RemoteEntry]) -> Void
    /// The dropped files, and the folder row they landed on (nil = the shown folder).
    var onDrop: ([URL], RemoteEntry?) -> Void
    /// What a drag of `entry` to `destination` downloads; taken while the drag starts, so a later navigation can't change it.
    var promise: (RemoteEntry, URL) -> CargoModel.PendingDownload?
    var fetch: @MainActor (CargoModel.PendingDownload) async throws -> Void

    static let columns: [(id: String, title: String, width: CGFloat)] = [("name", "Name", 320), ("size", "Size", 90), ("modified", "Modified", 130), ("mode", "Mode", 100)]

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        for column in Self.columns {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.id))
            c.title = column.title
            c.width = column.width
            c.sortDescriptorPrototype = NSSortDescriptor(key: column.id, ascending: true)
            table.addTableColumn(c)
        }
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.style = .fullWidth
        table.setAccessibilityLabel("Files")
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.openClicked)
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        context.coordinator.table = table
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.apply(self)
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        private var parent: CargoTable
        private var shown: [RemoteEntry] = []
        private var source: [RemoteEntry] = []
        private var path = ""
        weak var table: NSTableView?

        init(_ parent: CargoTable) { self.parent = parent }

        func apply(_ new: CargoTable) {
            let changed = new.entries != source || new.path != path
            parent = new
            guard changed else { return }
            source = new.entries
            path = new.path
            resort()
        }

        /// Folders first, then by the chosen column.
        static func sorted(_ entries: [RemoteEntry], by key: String, ascending: Bool) -> [RemoteEntry] {
            entries.sorted { a, b in
                if (a.kind == .directory) != (b.kind == .directory) { return a.kind == .directory }
                let order: Bool? = switch key {
                case "size": a.size == b.size ? nil : a.size < b.size
                case "modified": a.modified == b.modified ? nil : a.modified < b.modified
                case "mode": a.mode == b.mode ? nil : a.mode < b.mode
                default: nil
                }
                if let order { return ascending ? order : !order }
                let names = a.name.localizedStandardCompare(b.name)
                return ascending || key != "name" ? names == .orderedAscending : names == .orderedDescending
            }
        }

        private func resort() {
            let descriptor = table?.sortDescriptors.first
            shown = Self.sorted(source, by: descriptor?.key ?? "name", ascending: descriptor?.ascending ?? true)
            table?.reloadData()
            report()
        }

        private var selected: [RemoteEntry] { table?.selectedRowIndexes.compactMap { shown.indices.contains($0) ? shown[$0] : nil } ?? [] }
        private func report() {
            let entries = selected.filter { $0.kind == .file || $0.kind == .directory }
            Task { @MainActor [parent] in parent.onSelect(entries) }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) { resort() }

        func tableViewSelectionDidChange(_ notification: Notification) { report() }

        static func symbol(_ kind: RemoteEntry.Kind) -> (name: String, label: String) {
            switch kind {
            case .directory: ("folder.fill", "Folder")
            case .file: ("doc", "File")
            case .link: ("arrow.turn.up.right", "Link")
            case .other: ("gearshape", "Special file")
            }
        }

        static func text(_ entry: RemoteEntry, column: String) -> String {
            switch column {
            case "name": entry.linkTarget.map { "\(entry.name) \u{2192} \($0)" } ?? entry.name
            case "size": entry.kind == .file ? ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file) : "\u{2014}"
            case "modified": entry.modified
            default: entry.mode
            }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let column = tableColumn?.identifier, shown.indices.contains(row) else { return nil }
            let entry = shown[row]
            let cell = tableView.makeView(withIdentifier: column, owner: self) as? NSTableCellView ?? Self.makeCell(column)
            // Names come from the container: newlines and other control characters are shown as spaces.
            let text = String(String.UnicodeScalarView(Self.text(entry, column: column.rawValue).unicodeScalars.map { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format ? " " : $0 }))
            cell.textField?.stringValue = text
            if column.rawValue == "name" {
                let symbol = Self.symbol(entry.kind)
                cell.imageView?.image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: symbol.label)
            }
            return cell
        }

        private static func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = id
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingMiddle
            label.translatesAutoresizingMaskIntoConstraints = false
            if id.rawValue != "name" { label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular) }
            cell.addSubview(label)
            cell.textField = label
            var leading = cell.leadingAnchor
            if id.rawValue == "name" {
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image)
                cell.imageView = image
                NSLayoutConstraint.activate([image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), image.widthAnchor.constraint(equalToConstant: 18),
                                             image.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
                leading = image.trailingAnchor
            }
            NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: leading, constant: 4), label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                                         label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }

        @objc func openClicked() {
            guard let row = table?.clickedRow, shown.indices.contains(row) else { return }
            parent.onOpen(shown[row])
        }

        // MARK: Menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, shown.indices.contains(table.clickedRow) else { return }
            if !table.selectedRowIndexes.contains(table.clickedRow) { table.selectRowIndexes([table.clickedRow], byExtendingSelection: false) }
            let entry = shown[table.clickedRow]
            var items: [(String, Selector)] = []
            if entry.kind == .directory || entry.kind == .link { items.append(("Open", #selector(openClicked))) }
            if selected.contains(where: { $0.kind == .file || $0.kind == .directory }) { items.append(("Download\u{2026}", #selector(downloadSelected))) }
            items.append(("Copy Name", #selector(copyName)))
            for (title, action) in items {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
        }

        @objc private func downloadSelected() { parent.onDownload(selected.filter { $0.kind == .file || $0.kind == .directory }) }
        @objc private func copyName() {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(selected.map(\.name).joined(separator: "\n"), forType: .string)
        }

        // MARK: Drag out

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard shown.indices.contains(row), shown[row].kind == .file || shown[row].kind == .directory else { return nil }
            let entry = shown[row]
            // The remote path is fixed now; the destination arrives when the drop happens.
            guard let template = parent.promise(entry, URL(fileURLWithPath: "/")) else { return nil }
            let fetch = parent.fetch
            let promise = FilePromise(name: entry.name) { url in
                var item = template
                item.destination = url
                try await fetch(item)
            }
            let provider = NSFilePromiseProvider(fileType: (entry.kind == .directory ? UTType.folder : UTType.data).identifier, delegate: promise)
            // The delegate is held weakly: the provider keeps its own, however many rows are dragged.
            provider.userInfo = promise
            return provider
        }

        // MARK: Drop

        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            guard parent.canUpload, info.draggingSource as? NSTableView !== tableView,
                  info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else { return [] }
            // Onto a folder row, or into the shown folder.
            if operation != .on || !shown.indices.contains(row) || shown[row].kind != .directory { tableView.setDropRow(-1, dropOperation: .on) }
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            guard parent.canUpload, !urls.isEmpty else { return false }
            parent.onDrop(urls, shown.indices.contains(row) ? shown[row] : nil)
            return true
        }
    }
}

/// One dragged row. The Finder asks for the file after the drop, on the queue below.
private final class FilePromise: NSObject, NSFilePromiseProviderDelegate, Sendable {
    private let name: String
    private let write: @MainActor @Sendable (URL) async throws -> Void
    private let queue = OperationQueue()

    init(name: String, write: @escaping @MainActor @Sendable (URL) async throws -> Void) {
        self.name = name
        self.write = write
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        // The name is the container's; a Finder name can't hold a slash.
        name.replacingOccurrences(of: ":", with: "-")
    }

    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { queue }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping @Sendable (Error?) -> Void) {
        let write = write
        Task { @MainActor in
            do { try await write(url); completionHandler(nil) } catch { completionHandler(error) }
        }
    }
}
