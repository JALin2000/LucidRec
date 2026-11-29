import SwiftUI
import AppKit

final class NotesCanvasTextView: NSTextView {
    var minimumCanvasHeight: CGFloat = 0 {
        didSet {
            maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            minSize = NSSize(width: 0, height: minimumCanvasHeight)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(NSSize(width: newSize.width, height: max(newSize.height, minimumCanvasHeight)))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .iBeam)
    }
}

/// The text view grows inside the page's one scrolling surface. There is no
/// second inner scroll view to consume wheel events before the tabs are pinned.
struct GrowingNotesEditor: NSViewRepresentable {
    @Environment(\.locale) private var locale
    @Binding var text: String
    var textSize: Double
    var minimumHeight: CGFloat
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NotesCanvasTextView {
        let view = NotesCanvasTextView()
        view.isRichText = false; view.isEditable = true; view.isSelectable = true
        view.isVerticallyResizable = true; view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.drawsBackground = false
        view.backgroundColor = .clear
        view.minimumCanvasHeight = minimumHeight
        view.textContainerInset = NSSize(width: 19, height: 19)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.delegate = context.coordinator
        view.allowsUndo = true
        view.setAccessibilityLabel(tr("我的笔记", "My notes"))
        return view
    }
    func updateNSView(_ view: NotesCanvasTextView, context: Context) {
        let _ = locale
        context.coordinator.parent = self
        view.minimumCanvasHeight = minimumHeight
        if view.frame.height < minimumHeight {
            view.setFrameSize(NSSize(width: view.frame.width, height: minimumHeight))
        }
        if view.string != text {
            let selection = view.selectedRange()
            view.string = text
            view.setSelectedRange(NSRange(location: min(selection.location, (text as NSString).length), length: 0))
        }
        view.font = NSFont.systemFont(ofSize: textSize)
        // Keep semantic colors in the text storage so AppKit draws them using
        // the current effective appearance, including while editing.
        if view.textColor != .labelColor { view.textColor = .labelColor }
        view.insertionPointColor = .labelColor
        view.setAccessibilityLabel(tr("我的笔记", "My notes"))
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NotesCanvasTextView, context: Context) -> CGSize? {
        nsView.minimumCanvasHeight = minimumHeight
        let width = proposal.width ?? 600
        let horizontalInset = nsView.textContainerInset.width * 2
        let verticalInset = nsView.textContainerInset.height * 2
        nsView.textContainer?.containerSize = NSSize(width: max(20, width - horizontalInset), height: .greatestFiniteMagnitude)
        if let container = nsView.textContainer { nsView.layoutManager?.ensureLayout(for: container) }
        let used = nsView.textContainer.flatMap { nsView.layoutManager?.usedRect(for: $0).height } ?? 0
        return CGSize(width: width, height: max(minimumHeight, ceil(used) + verticalInset + 8))
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: GrowingNotesEditor
        init(_ parent: GrowingNotesEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
            view.invalidateIntrinsicContentSize()
        }
    }
}
