import AppKit
import SwiftUI
import WheelhouseKit
import WheelhouseUI

/// The list itself: an `NSTableView` with day headers as group rows (it can hold 2,000 entries).
struct LogbookTable: NSViewRepresentable {
    let rows: [LogbookRow]
    var onOpen: (LogbookEntry) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = OpenTableView()
        table.headerView = nil
        table.style = .inset
        table.floatsGroupRows = true
        table.usesAlternatingRowBackgroundColors = false
        let column = NSTableColumn(identifier: .init("entry"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.openClicked)
        table.onReturn = { [weak coordinator = context.coordinator] in coordinator?.openSelected() }
        table.setAccessibilityLabel("Changes, newest first")
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        context.coordinator.table = table
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let changed = coordinator.parent.rows != rows
        let selected = coordinator.selectedID
        coordinator.parent = self
        guard changed || coordinator.table?.numberOfRows != rows.count else { return }
        coordinator.table?.reloadData()
        coordinator.table?.sizeLastColumnToFit()
        if let selected, let index = rows.firstIndex(where: { if case .entry(let e) = $0 { e.id == selected } else { false } }) {
            coordinator.table?.selectRowIndexes([index], byExtendingSelection: false)
        }
    }

    final class OpenTableView: NSTableView {
        var onReturn: (() -> Void)?
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 36 || event.keyCode == 76 { onReturn?() } else { super.keyDown(with: event) }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: LogbookTable
        weak var table: NSTableView?

        init(_ parent: LogbookTable) { self.parent = parent }

        private func entry(at row: Int) -> LogbookEntry? {
            guard parent.rows.indices.contains(row), case .entry(let entry) = parent.rows[row] else { return nil }
            return entry
        }

        var selectedID: String? { table.flatMap { entry(at: $0.selectedRow)?.id } }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.rows.count }
        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { entry(at: row) == nil }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { entry(at: row) != nil }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard let entry = entry(at: row) else { return 24 }
            let lines = 1 + (entry.detail.isEmpty ? 0 : 1) + (entry.cause == nil ? 0 : 1)
            return CGFloat(lines) * 17 + 10
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard parent.rows.indices.contains(row) else { return nil }
            switch parent.rows[row] {
            case .day(let title):
                let label = NSTextField(labelWithString: title)
                label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
                label.textColor = .secondaryLabelColor
                return label
            case .entry(let entry):
                let id = NSUserInterfaceItemIdentifier("logbook.cell")
                let cell = tableView.makeView(withIdentifier: id, owner: nil) as? LogbookCell ?? LogbookCell(identifier: id)
                cell.show(entry)
                return cell
            }
        }

        @objc func openClicked() {
            if let row = table?.clickedRow, let entry = entry(at: row) { parent.onOpen(entry) }
        }

        @objc func openItem(_ item: NSMenuItem) {
            if let entry = item.representedObject as? LogbookEntry { parent.onOpen(entry) }
        }

        func openSelected() {
            if let row = table?.selectedRow, let entry = entry(at: row) { parent.onOpen(entry) }
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let row = table?.clickedRow, let entry = entry(at: row) else { return }
            for (title, action) in [("Open", #selector(openItem)), ("Copy", #selector(copyItem))] {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = self
                // The list can be rebuilt while the menu is open: the item keeps the entry it was made for.
                item.representedObject = entry
            }
        }

        @objc func copyItem(_ item: NSMenuItem) {
            guard let entry = item.representedObject as? LogbookEntry else { return }
            let lines = [entry.time.formatted(.iso8601), entry.title, entry.object?.namespace.map { "Namespace \($0)" }, entry.detail, entry.cause]
            Pasteboard.copy(lines.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
        }
    }
}

/// Time, symbol, then title, detail and possible cause, with the kind (and "Warning" in words) on the right.
private final class LogbookCell: NSTableCellView {
    private let time = NSTextField(labelWithString: "")
    private let symbol = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let cause = NSTextField(labelWithString: "")
    private let kind = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        time.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        time.textColor = .secondaryLabelColor
        detail.font = small
        detail.textColor = .secondaryLabelColor
        cause.font = small
        kind.font = small
        kind.alignment = .right
        for field in [title, detail, cause] {
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let text = NSStackView(views: [title, detail, cause])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        for view in [time, symbol, text, kind] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            time.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), time.widthAnchor.constraint(equalToConstant: 64),
            time.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            symbol.leadingAnchor.constraint(equalTo: time.trailingAnchor, constant: 6), symbol.widthAnchor.constraint(equalToConstant: 18),
            symbol.firstBaselineAnchor.constraint(equalTo: time.firstBaselineAnchor),
            text.leadingAnchor.constraint(equalTo: symbol.trailingAnchor, constant: 8), text.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            text.trailingAnchor.constraint(equalTo: kind.leadingAnchor, constant: -8),
            kind.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4), kind.widthAnchor.constraint(equalToConstant: 140),
            kind.firstBaselineAnchor.constraint(equalTo: time.firstBaselineAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ entry: LogbookEntry) {
        let warning = entry.severity == .warning
        time.stringValue = entry.time.formatted(date: .omitted, time: .shortened)
        symbol.image = NSImage(systemSymbolName: warning ? "exclamationmark.triangle.fill" : Self.symbol(entry.kind), accessibilityDescription: warning ? "Warning" : entry.kind.title)
        symbol.contentTintColor = warning ? NSColor(Palette.warningText) : .secondaryLabelColor
        title.stringValue = entry.count > 1 ? "\(entry.title) (×\(entry.count))" : entry.title
        let namespace = entry.object?.namespace.map { "\($0) · " } ?? ""
        detail.stringValue = entry.detail.isEmpty ? "" : namespace + entry.detail
        detail.isHidden = entry.detail.isEmpty
        cause.stringValue = entry.cause ?? ""
        cause.isHidden = entry.cause == nil
        kind.stringValue = warning ? "Warning · \(entry.kind.title)" : entry.kind.title
        kind.textColor = warning ? NSColor(Palette.warningText) : .secondaryLabelColor
        toolTip = [entry.title, namespace + entry.detail, entry.cause].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func symbol(_ kind: LogbookKind) -> String {
        switch kind {
        case .rollout: "arrow.triangle.2.circlepath"
        case .helm: "shippingbox"
        case .gitops: "arrow.triangle.branch"
        case .configEdit: "pencil"
        case .event: "bolt"
        case .node: "server.rack"
        case .restart: "arrow.counterclockwise"
        case .wheelhouse: "helm"
        }
    }
}
