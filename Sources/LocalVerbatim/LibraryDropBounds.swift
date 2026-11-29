import SwiftUI

enum LibraryDropTarget: Equatable {
    case main, rootHeader, folder(String)

    var folderPath: String? {
        if case .folder(let path) = self { return path }
        return nil
    }
}

struct LibraryDropBounds: PreferenceKey {
    static let coordinateSpace = "libraryDrop"
    static let defaultValue = Value()

    struct Value: Equatable {
        var viewport: CGRect?
        var rootHeader: CGRect?
        var folders: [String: CGRect] = [:]

        func target(at point: CGPoint, acceptsMain: Bool) -> LibraryDropTarget? {
            if rootHeader?.contains(point) == true { return .rootHeader }
            // Lazy rows may still have geometry when scrolled out of sight.
            if viewport?.contains(point) == true,
               let folder = folders.first(where: { $0.value.contains(point) })?.key {
                return .folder(folder)
            }
            return acceptsMain ? .main : nil
        }
    }

    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        if let viewport = next.viewport { value.viewport = viewport }
        if let rootHeader = next.rootHeader { value.rootHeader = rootHeader }
        value.folders.merge(next.folders) { _, next in next }
    }
}

// Keep scroll-driven geometry out of the view's observed state.
final class LibraryDropGeometry {
    var bounds = LibraryDropBounds.Value()
    private var dragIsInside = false
    private var suppressHighlightsUntil: TimeInterval = 0

    func markDropped(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        endDrag()
        suppressHighlightsUntil = time + 0.5
    }

    func endDrag() {
        dragIsInside = false
    }

    func highlightTarget(_ target: LibraryDropTarget?, isEntered: Bool,
                         time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> LibraryDropTarget? {
        // SwiftUI can re-enter during drop teardown as the window lays out again.
        guard time >= suppressHighlightsUntil else { return nil }
        if isEntered { dragIsInside = true }
        return dragIsInside ? target : nil
    }
}
