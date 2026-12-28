import AppKit
import DigUpKit
import SwiftUI

struct SearchPanelView: View {
    @Bindable var controller: SearchPanelController

    var body: some View {
        VStack(spacing: 0) {
            header
            if controller.phase != .empty {
                Divider()
                content
                    .frame(maxHeight: .infinity)
                Divider()
                footer
            }
        }
        .frame(width: SearchPanelController.width)
        .frame(maxHeight: .infinity, alignment: .top)
        // Glass alone is too see-through over busy backgrounds.
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: 11) {
            // A search of code shows it: the field's magnifier becomes code's mark.
            Image(systemName: controller.isCode ? FileKind.code.symbol : "magnifyingglass")
                .font(.system(size: controller.isCode ? Typography.iconMedium : Typography.titleSize, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24)
                .help(controller.isCode ? "Searching your code" : "")
            SearchField(text: $controller.query, fontSize: Typography.titleSize,
                        placeholder: controller.model.hasCode
                            ? "Search files, or type code:…"
                            : "Search files…") {
                controller.didMakeField($0)
            }
            if controller.phase == .words, controller.encoder == .starting {
                ProgressView().controlSize(.small)
            }
            if let activity = controller.model.activityBadge {
                Text(activity)
                    .font(Typography.captionMedium.monospacedDigit())
                    .foregroundStyle(Brand.warningText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Brand.warningBackground))
                    .help(controller.model.statusLine)
            }
        }
        .padding(.horizontal, LayoutMetrics.horizontalMargin)
        .frame(height: SearchPanelController.fieldHeight)
    }

    @ViewBuilder private var content: some View {
        if controller.phase == .codeHint || controller.phase == .codeOff {
            CodePromptView(isOff: controller.phase == .codeOff,
                           examples: CodePromptView.panelExamples,
                           chooseFolders: { controller.setUpCodeSearch() },
                           tryExample: { controller.tryExample($0) })
        } else if controller.results.isEmpty {
            if controller.phase == .words {
                HStack(spacing: 0) {
                    VStack(spacing: 2) {
                        ResultRowSkeleton(titleWidth: 160, subtitleWidth: 110)
                        ResultRowSkeleton(titleWidth: 135, subtitleWidth: 95)
                        ResultRowSkeleton(titleWidth: 175, subtitleWidth: 120)
                        ResultRowSkeleton(titleWidth: 145, subtitleWidth: 100)
                        ResultRowSkeleton(titleWidth: 165, subtitleWidth: 115)
                        ResultRowSkeleton(titleWidth: 130, subtitleWidth: 90)
                        Spacer(minLength: 0)
                    }
                    .padding(8)
                    .frame(width: SearchPanelController.listWidth)
                    Divider()
                    PreviewSkeleton(imageSize: CGSize(width: 410, height: 214))
                        .padding(16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            } else if !controller.isCode, !controller.model.hasFolders {
                EmptyStateView(symbol: "folder",
                               title: controller.model.hasCode ? "No file folders chosen" : "No folders chosen yet",
                               message: controller.model.hasCode
                                   ? "Type code: to search your code, or add folders for other files."
                                   : "DigUp only searches the folders you pick.",
                               actionTitle: "Choose folders…",
                               action: { controller.chooseFolders() })
            } else if controller.isCode {
                EmptyStateView(symbol: FileKind.code.symbol,
                               title: "No results in your code",
                               message: "Try describing what the code does or a symbol name.")
            } else {
                EmptyStateView(symbol: "magnifyingglass",
                               title: "No results",
                               message: "Try what you would see or hear, or words from the file.")
            }
        } else {
            HStack(spacing: 0) {
                ResultList(controller: controller)
                    .frame(width: SearchPanelController.listWidth)
                Divider()
                Group {
                    if let row = controller.selectedRow {
                        VStack(alignment: .leading, spacing: 10) {
                            ScrollView {
                                PreviewPane(row: row, imageSize: CGSize(width: 410, height: 214),
                                            open: { controller.openSelected() },
                                            openSibling: { controller.open(path: $0, isCode: row.kind == .code) })
                            }
                            .scrollIndicators(.automatic)
                            PreviewActions(row: row, open: { controller.openSelected() },
                                           reveal: { controller.revealSelected() }, controlSize: .small)
                        }
                    } else if controller.selection == SearchPanelController.weakerToggle {
                        WeakerExplainer(count: controller.results.weaker.count, expanded: controller.showWeaker)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text(statusText)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(keysText)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .font(Typography.caption.monospacedDigit())
        .padding(.horizontal, LayoutMetrics.horizontalMargin)
        .frame(height: 30)
    }

    /// The keys, saying where ↩ and Space go for a page or moment: "↩ Open at 0:06   Space Quick Look at 0:06",
    /// and for code, at which line: "↩ Open in Zed at line 12".
    private var keysText: String {
        let row = controller.selectedRow
        if let row, row.kind == .code {
            let line = row.segment == .lines ? " at line \(row.codeLine)" : ""
            return "↩ \(row.openTitle)\(line)   ⌘↩ Reveal   Space Quick Look   ⌘C Copy file"
        }
        let place = row?.jump.map { " at \($0)" } ?? ""
        return "↩ \(row?.openTitle ?? "Open file")   ⌘↩ Reveal   Space Quick Look\(place)   ⌘C Copy file"
    }

    private var statusText: String {
        if let note = controller.note { return note }
        switch controller.phase {
        case .words:
            return controller.encoder == .starting ? "Matching words; meaning search is warming up…" : "Matching words…"
        case .wordsOnly:
            return controller.model.meaningUnavailable ?? "Words only: meaning search is unavailable"
        case .codeHint, .codeOff:
            return controller.phase == .codeOff ? "Code search is off" : "Searching your code"
        case .meaning, .empty:
            if controller.isCode, let indexing = controller.model.status.code.indexing, indexing.total > 0 {
                return "Still indexing code (\(percentText(done: indexing.done, total: indexing.total))): some files are not in yet"
            }
            if !controller.isCode, let caveat = controller.model.resultsCaveat { return caveat }
            let count = controller.results.ranked.count
            let weaker = controller.results.weaker.count
            return (count == 1 ? "1 result" : "\(count.formatted()) results") + (controller.isCode ? " in your code" : "")
                + (weaker > 0 ? ", \(weaker.formatted()) weaker" : "")
        }
    }
}

private struct ResultList: View {
    let controller: SearchPanelController

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(controller.results.groups) { group in
                        GroupHeader(title: group.kind.title)
                        ForEach(group.rows) { row in
                            PanelRowItem(row: row, selected: row.id == controller.selection, controller: controller)
                                .id(row.id)
                        }
                        if group.total > group.rows.count {
                            Button {
                                controller.openInWindow(group.kind)
                            } label: {
                                Text("Show all \(group.total.formatted()) \(group.kind.title.lowercased())…")
                                    .font(Typography.captionMedium.monospacedDigit())
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .rowHover(cornerRadius: 10)
                            }
                            .buttonStyle(.plain)
                            .help("Open them in the DigUp window (⌘O shows everything)")
                        }
                    }
                    if !controller.results.weaker.isEmpty {
                        WeakerMatchesRow(count: controller.results.weaker.count, expanded: controller.showWeaker,
                                         selected: controller.selection == SearchPanelController.weakerToggle,
                                         cornerRadius: 10) {
                            controller.toggleWeaker()
                        }
                        .id(SearchPanelController.weakerToggle)
                        .padding(.top, 6)
                        if controller.showWeaker {
                            ForEach(controller.results.weaker) { row in
                                PanelRowItem(row: row, selected: row.id == controller.selection, controller: controller)
                                    .id(row.id)
                                    .opacity(0.85)
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .onChange(of: controller.selection) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }
}

struct GroupHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(Typography.captionSemibold)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 10)
            .padding(.bottom, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct PanelRowItem: View {
    let row: ResultRow
    let selected: Bool
    let controller: SearchPanelController
    @State private var hovering = false

    var body: some View {
        PanelRow(row: row, selected: selected, hovering: hovering)
            .overlay(FileDragArea(url: row.url, openTitle: row.openTitle,
                                  onClick: { controller.select(row) },
                                  onOpen: {
                                      controller.select(row)
                                      controller.openSelected()
                                  },
                                  onReveal: {
                                      controller.select(row)
                                      controller.revealSelected()
                                  },
                                  onHover: { hovering = $0 }))
    }
}

/// A result in the panel's list: thumbnail, name with the page or moment, and the matched words (or the folder).
private struct PanelRow: View {
    let row: ResultRow
    let selected: Bool
    let hovering: Bool

    var body: some View {
        HStack(spacing: 10) {
            // Code's thumbnail would be a page of tiny text: its file type's icon says more.
            ThumbnailView(url: row.url, side: 36, iconOnly: row.kind == .code, cornerRadius: 5,
                          modified: row.modified.timeIntervalSince1970)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.title)
                        .font(Typography.bodySemibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let place = row.place {
                        PlaceBadge(text: place, icon: row.placeSymbol)
                    }
                    if row.duplicateCount > 0 {
                        SimilarCountBadge(count: row.duplicateCount)
                    }
                }
                if let excerpt = row.excerpt, row.matchedWords, row.kind != .code {
                    Text(highlighted(excerpt, size: Typography.captionSize))
                        .font(Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(row.folder)
                        .font(Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(selected ? Color.accentColor.opacity(0.24)
                  : hovering ? Color.primary.opacity(0.06) : Color.clear))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.kind.title), \(row.name), \(row.reason)\(row.duplicateCount > 0 ? ", +\(row.duplicateCount) similar" : "")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct WeakerExplainer: View {
    let count: Int
    let expanded: Bool

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: Typography.iconLarge, weight: .light))
                .foregroundStyle(.tertiary)
            Text(expanded ? "Weaker matches" : "\(count.formatted()) weaker \(count == 1 ? "match" : "matches")")
                .font(Typography.heading.monospacedDigit())
            Text("Lower-confidence matches. Press Return to \(expanded ? "hide" : "show") them.")
                .font(Typography.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ThumbnailView: View {
    static let side: CGFloat = 36
    let url: URL
    var side: CGFloat = ThumbnailView.side
    /// The file type's icon, not a picture of the file.
    var iconOnly = false
    var cornerRadius: CGFloat? = nil
    var modified: TimeInterval? = nil
    @State private var image: NSImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        let radius = cornerRadius ?? (side > 60 ? 8 : 5)
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(nsImage: FileIcons.icon(forPath: url.path))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(2)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .task(id: "\(url.path)|\(Int(side))|\(scale)|\(modified ?? 0)|\(iconOnly)") {
            guard !iconOnly else {
                image = nil
                return
            }
            image = Thumbnails.shared.cached(url, side: side, scale: scale, modified: modified)
            if image == nil {
                let loaded = await Thumbnails.shared.load(url, side: side, scale: scale, modified: modified)
                guard !Task.isCancelled else { return }
                image = loaded
            }
        }
    }
}

/// The search field. AppKit, so the panel and the window can focus it and see its text selection (for ⌘C) directly;
/// the arrows, ↩ and Esc never reach it, because their key monitors take those first.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    var fontSize: CGFloat = Typography.titleSize
    let placeholder: String
    var onMake: (NSTextField) -> Void = { _ in }
    /// The field got the cursor (true) or lost it (false).
    var onFocus: (Bool) -> Void = { _ in }

    func makeNSView(context: Context) -> NSTextField {
        let field = FocusReportingField()
        field.onFocus = onFocus
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: fontSize)
        field.placeholderString = placeholder
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.setAccessibilityLabel("Search")
        onMake(field)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = $text
        (field as? FocusReportingField)?.onFocus = onFocus
        // While an input method composes (Korean, Japanese, Chinese), the field is ahead of `text` until the syllable
        // is committed, and writing `text` back would cut the composition short ("사어ㅂ" typed for "사업").
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true, field.stringValue != text {
            field.stringValue = text
        }
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }
    }
}

/// A text field that says when it gets the cursor and when it gives it up (its editing ends).
final class FocusReportingField: NSTextField {
    var onFocus: (Bool) -> Void = { _ in }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFocus(true) }
        return became
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocus(false)
    }
}

/// Click to select, double-click to open, drag to copy the file into Finder, Mail, a chat… (an AppKit dragging
/// source, `FileDragView`), with hover tracking for the row underneath.
struct FileDragArea: NSViewRepresentable {
    let url: URL
    /// "Open at 0:06": what double-click and the menu's first item do.
    var openTitle = "Open file"
    let onClick: () -> Void
    let onOpen: () -> Void
    var onReveal: (() -> Void)? = nil
    var onHover: (@MainActor (Bool) -> Void)? = nil

    func makeNSView(context: Context) -> FileDragView { FileDragView() }

    func updateNSView(_ view: FileDragView, context: Context) {
        view.url = url
        view.openTitle = openTitle
        view.onClick = onClick
        view.onOpen = onOpen
        view.onReveal = onReveal
        view.onHover = onHover
    }
}

final class FileDragView: NSView, NSDraggingSource {
    var url: URL?
    var openTitle = "Open file"
    var onClick: () -> Void = {}
    var onOpen: () -> Void = {}
    var onReveal: (() -> Void)?
    var onHover: (@MainActor (Bool) -> Void)?
    private var mouseDownEvent: NSEvent?
    private var trackingArea: NSTrackingArea?
    private var hovering = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, hovering {
            hovering = false
            let callback = onHover
            DispatchQueue.main.async {
                MainActor.assumeIsolated { callback?(false) }
            }
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !hovering else { return }
        hovering = true
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard hovering else { return }
        hovering = false
        onHover?(false)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            mouseDownEvent = nil
            onOpen()
        } else {
            mouseDownEvent = event
            onClick()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down = mouseDownEvent, let url else { return }
        let dx = event.locationInWindow.x - down.locationInWindow.x
        let dy = event.locationInWindow.y - down.locationInWindow.y
        guard dx * dx + dy * dy > 9 else { return }
        mouseDownEvent = nil
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let point = convert(down.locationInWindow, from: nil)
        let side: CGFloat = 44
        let scale = window?.backingScaleFactor ?? 2
        let image = Thumbnails.shared.cached(url, side: ThumbnailView.side, scale: scale)
            ?? FileIcons.icon(forPath: url.path)
        item.setDraggingFrame(NSRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side),
                              contents: image)
        beginDraggingSession(with: [item], event: down, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownEvent = nil
    }

    /// Right-click: select it, and offer what you'd do with a file.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let url else { return nil }
        onClick()
        let menu = NSMenu()
        menu.addItem(ActionMenuItem(openTitle) { [onOpen] in onOpen() })
        menu.addItem(ActionMenuItem("Show in Finder") { [onReveal] in
            if let onReveal { onReveal() } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Copy File") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([url as NSURL])
        })
        menu.addItem(ActionMenuItem("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.path, forType: .string)
        })
        return menu
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Copy, never move: dropping a result into a Finder folder must not take it away from where it lives.
        context == .outsideApplication ? [.copy, .generic] : []
    }
}
