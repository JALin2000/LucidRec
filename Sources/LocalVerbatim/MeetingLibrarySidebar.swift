import SwiftUI
import UniformTypeIdentifiers

struct MeetingLibrarySidebar<MeetingRow: View>: View {
    @Environment(\.locale) private var locale
    @ObservedObject var store: MeetingStore
    let dropTarget: LibraryDropTarget?
    @Binding var expanded: Set<String>
    let deleteMeeting: (Meeting) -> Void
    @ViewBuilder let meetingRow: (Meeting) -> MeetingRow

    @State private var folderEditor: FolderEditor?
    @State private var folderToDelete: String?

    private enum Entry: Identifiable {
        case folder(String, depth: Int)
        case meeting(Meeting, depth: Int)

        var id: String {
            switch self {
            case .folder(let path, _): return "folder:\(path)"
            case .meeting(let meeting, _): return "meeting:\(meeting.id)"
            }
        }
    }

    var body: some View {
        let _ = locale
        VStack(spacing: 0) {
            libraryHeader
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(entries) { entry in
                        switch entry {
                        case .folder(let path, let depth):
                            folderRow(path).padding(.leading, indentation(depth))
                        case .meeting(let meeting, let depth):
                            meetingItem(meeting).padding(.leading, indentation(depth))
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
            }
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: LibraryDropBounds.self, value: .init(
                        viewport: geometry.frame(in: .named(LibraryDropBounds.coordinateSpace))))
                }
                .allowsHitTesting(false)
            }
        }
        .onChange(of: store.selected?.folderPath, initial: true) { _, path in
            if let path { expanded.expandLibraryFolder(path) }
        }
        .onChange(of: store.folders) { _, paths in expanded.formIntersection(paths) }
        .sheet(item: $folderEditor) { editor in
            FolderNameSheet(editor: editor) { name in
                let destination: String?
                if let source = editor.source {
                    destination = store.renameFolder(at: source, to: name)
                    if let destination { expanded.followLibraryFolderMove(from: source, to: destination) }
                } else {
                    destination = store.createFolder(name: name, parentPath: editor.parent)
                }
                if let destination {
                    expanded.expandLibraryFolder(destination)
                    return nil
                }
                return store.errorMessage ?? tr("文件夹暂不可编辑。", "This folder is currently unavailable for editing.")
            }
            .environment(\.locale, AppSettings.shared.locale)
            .preferredColorScheme(AppSettings.shared.colorScheme)
        }
        .alert(tr("删除这个文件夹？", "Delete this folder?"), isPresented: Binding(
            get: { folderToDelete != nil }, set: { if !$0 { folderToDelete = nil } }
        ), presenting: folderToDelete) { path in
            Button(tr("移到废纸篓", "Move to Trash"), role: .destructive) { store.deleteFolder(path) }
            Button(tr("取消", "Cancel"), role: .cancel) {}
        } message: { path in
            Text(tr("“\(path)”及其子文件夹、会议和录音将一起移到系统废纸篓。",
                    "“\(path)” and its subfolders, meetings, and recordings will move to Trash."))
        }
    }

    private var libraryHeader: some View {
        HStack {
            Text(tr("会议记录", "Meetings")).uiFont(11, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            Button { folderEditor = FolderEditor() } label: {
                Image(systemName: "folder.badge.plus")
            }
            .buttonStyle(RefinedCapsuleButtonStyle(fill: .clear, foreground: .secondary, hoverFill: AppPalette.cardSubtle,
                                                  horizontal: 7, vertical: 4))
            .disabled(!store.canStart)
            .accessibilityLabel(tr("新建文件夹", "New folder"))
            .help(tr("新建文件夹", "New folder"))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 3)
        .background(dropTarget == .rootHeader ? AppPalette.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 7))
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: LibraryDropBounds.self, value: .init(
                    rootHeader: geometry.frame(in: .named(LibraryDropBounds.coordinateSpace))))
            }
            .allowsHitTesting(false)
        }
        .help(tr("将会议或文件夹拖到此处可移至根目录", "Drop meetings or folders here to move them to the root"))
        .padding(.top, 14)
        .padding(.bottom, 3)
    }

    private var entries: [Entry] {
        if !store.query.isEmpty {
            return store.visibleMeetings.map { .meeting($0, depth: 0) }
        }

        let meetingsByParent = Dictionary(grouping: store.meetings) { $0.folderPath ?? "" }
        let foldersByParent = Dictionary(grouping: store.folders) { path in
            path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
        }
        var entries: [Entry] = []
        var stack: [Entry] = []

        func pushChildren(of path: String, depth: Int) {
            for meeting in (meetingsByParent[path] ?? []).reversed() { stack.append(.meeting(meeting, depth: depth)) }
            for folder in (foldersByParent[path] ?? []).reversed() { stack.append(.folder(folder, depth: depth)) }
        }

        pushChildren(of: "", depth: 0)
        while let entry = stack.popLast() {
            entries.append(entry)
            if case let .folder(path, depth) = entry, expanded.contains(path) {
                pushChildren(of: path, depth: depth + 1)
            }
        }
        return entries
    }

    private func indentation(_ depth: Int) -> CGFloat { CGFloat(min(depth, 5)) * 9 }

    private func folderRow(_ path: String) -> some View {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        let row = LibraryFolderRow(name: name, path: path, expanded: expanded.contains(path),
                                   targeted: dropTarget == .folder(path),
                                   toggle: { if !expanded.insert(path).inserted { expanded.remove(path) } })
            .contextMenu { folderMenu(path) }
        return row.draggable("folder:\(path)")
    }

    private func meetingItem(_ meeting: Meeting) -> some View {
        let row = meetingRow(meeting)
            .contextMenu { meetingMenu(meeting) }
        return row.draggable("meeting:\(meeting.id)")
    }

    private func folderMenu(_ path: String) -> some View {
        let canModify = store.canModifyFolder(path)
        return Group {
            Button { folderEditor = FolderEditor(parent: path) } label: {
                Label(tr("新建子文件夹…", "New subfolder…"), systemImage: "folder.badge.plus")
            }
            .disabled(!store.canStart)
            Button { store.newMeeting(inFolder: path) } label: {
                Label(tr("在此文件夹新建会议", "New meeting here"), systemImage: "plus")
            }
            .disabled(!store.canStart)
            Button { store.revealOrganizationFolder(path) } label: {
                Label(tr("在 Finder 中查看", "Show in Finder"), systemImage: "folder")
            }
            Divider()
            Button { folderEditor = FolderEditor(source: path) } label: {
                Label(tr("重命名文件夹…", "Rename folder…"), systemImage: "pencil")
            }
            .disabled(!canModify)
            destinationMenu(title: tr("移动到…", "Move to…"),
                            paths: store.folders.filter { !MeetingStore.folder($0, isInside: path) },
                            current: path.lastIndex(of: "/").map { String(path[..<$0]) }) { destination in
                moveLibraryFolder(path, into: destination, store: store, expanded: &expanded)
            }
            .disabled(!canModify)
            Button(role: .destructive) { folderToDelete = path } label: {
                Label(tr("删除文件夹…", "Delete folder…"), systemImage: "trash")
            }
            .disabled(!canModify)
        }
    }

    private func meetingMenu(_ meeting: Meeting) -> some View {
        Group {
            Button { store.revealMeetingFolder(meeting.id) } label: {
                Label(tr("在 Finder 中查看源文件", "Show source files in Finder"), systemImage: "folder")
            }
            destinationMenu(title: tr("移动到文件夹", "Move to folder"), paths: store.folders, current: meeting.folderPath) { path in
                if store.moveMeeting(meeting.id, toFolder: path), let path { expanded.expandLibraryFolder(path) }
            }
            .disabled(!store.canMoveMeeting(meeting))
            Divider()
            Button(role: .destructive) { deleteMeeting(meeting) } label: {
                Label(tr("删除会议及录音…", "Delete meeting and audio…"), systemImage: "trash")
            }
            .disabled(!store.canDeleteMeeting(meeting.id))
        }
    }

    private func destinationMenu(title: String, paths: [String], current: String?, move: @escaping (String?) -> Void) -> some View {
        Menu {
            Button(tr("根目录（未分类）", "Root (unfiled)")) { move(nil) }.disabled(current == nil)
            if !paths.isEmpty { Divider() }
            ForEach(paths, id: \.self) { path in
                Button(path) { move(path) }.disabled(path == current)
            }
        } label: {
            Label(title, systemImage: "folder")
        }
    }

}

@MainActor @discardableResult
func moveLibraryFolder(_ source: String, into parent: String?, store: MeetingStore, expanded: inout Set<String>) -> Bool {
    guard store.moveFolder(source, toParent: parent), let name = source.split(separator: "/").last else { return false }
    let destination = parent.map { "\($0)/\(name)" } ?? String(name)
    expanded.followLibraryFolderMove(from: source, to: destination)
    return true
}

extension Set where Element == String {
    @MainActor
    mutating func followLibraryFolderMove(from source: String, to destination: String) {
        self = Set(map { path in
            MeetingStore.folder(path, isInside: source) ? destination + path.dropFirst(source.count) : path
        })
        if let index = destination.lastIndex(of: "/") { expandLibraryFolder(String(destination[..<index])) }
    }

    mutating func expandLibraryFolder(_ path: String) {
        var prefix = ""
        for component in path.split(separator: "/") {
            prefix = prefix.isEmpty ? String(component) : prefix + "/" + component
            insert(prefix)
        }
    }
}

/// Route both drag kinds in one coordinate space. Nested destinations can
/// otherwise compete for the same Finder item.
struct LibraryWindowDrop: DropDelegate {
    let geometry: LibraryDropGeometry
    let importsEnabled: Bool
    let highlight: (LibraryDropTarget?) -> Void
    let acceptFiles: ([URL], String?) -> Void
    let acceptMove: (String, String?) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        !info.hasItemsConforming(to: [.fileURL]) || importsEnabled
    }
    func dropEntered(info: DropInfo) {
        highlight(geometry.highlightTarget(destination(for: info), isEntered: true))
    }
    func dropExited(info: DropInfo) {
        geometry.endDrag()
        highlight(nil)
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        let target = destination(for: info)
        highlight(geometry.highlightTarget(target, isEntered: false))
        // A new drag can reach the window before highlight suppression expires.
        return DropProposal(operation: target == nil ? .forbidden : .copy)
    }
    func performDrop(info: DropInfo) -> Bool {
        geometry.markDropped()
        highlight(nil)
        DispatchQueue.main.async { highlight(nil) }
        guard let target = destination(for: info) else { return false }
        let folder = target.folderPath
        if info.hasItemsConforming(to: [.fileURL]) {
            return loadFiles(info.itemProviders(for: [.fileURL]), into: folder)
        }
        let providers = info.itemProviders(for: [.utf8PlainText])
        guard providers.count == 1, let provider = providers.first,
              provider.canLoadObject(ofClass: NSString.self) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let item = object as? String else { return }
            DispatchQueue.main.async {
                acceptMove(item, folder)
            }
        }
        return true
    }

    private func destination(for info: DropInfo) -> LibraryDropTarget? {
        guard validateDrop(info: info) else { return nil }
        return geometry.bounds.target(at: info.location, acceptsMain: info.hasItemsConforming(to: [.fileURL]))
    }

    private func loadFiles(_ files: [NSItemProvider], into folder: String?) -> Bool {
        guard !files.isEmpty else { return false }
        let group = DispatchGroup()
        var ordered = [URL?](repeating: nil, count: files.count)
        // Start loading within the drop callback and keep Finder's file order
        // even when the providers finish in a different order.
        for (index, provider) in files.enumerated() {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                DispatchQueue.main.async {
                    ordered[index] = url
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            acceptFiles(ordered.compactMap { $0 }, folder)
        }
        return true
    }
}

private struct LibraryFolderRow: View {
    @Environment(\.locale) private var locale
    let name: String
    let path: String
    let expanded: Bool
    let targeted: Bool
    let toggle: () -> Void
    @State private var hovered = false

    var body: some View {
        let _ = locale
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .uiFont(8, weight: .semibold).frame(width: 9).accessibilityHidden(true)
                Image(systemName: expanded ? "folder.fill" : "folder").accessibilityHidden(true)
                Text(name).lineLimit(1)
                Spacer(minLength: 0)
            }
            .uiFont(11, weight: .medium)
            .foregroundStyle(targeted ? AppPalette.accent : Color.secondary)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .refinedSurface(targeted ? AppPalette.accentSoft : hovered ? AppPalette.cardSubtle : .clear,
                            radius: 7, border: targeted ? AppPalette.accentBorder : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityValue(expanded ? tr("已展开", "Expanded") : tr("已收起", "Collapsed"))
        .help(path)
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: LibraryDropBounds.self, value: .init(folders: [
                    path: geometry.frame(in: .named(LibraryDropBounds.coordinateSpace))
                ]))
            }
            .allowsHitTesting(false)
        }
    }
}

private struct FolderEditor: Identifiable {
    let id = UUID()
    var parent: String?
    var source: String?

    var title: String {
        if source != nil { return tr("重命名文件夹", "Rename folder") }
        return parent == nil ? tr("新建文件夹", "New folder") : tr("新建子文件夹", "New subfolder")
    }
}

private struct FolderNameSheet: View {
    @Environment(\.locale) private var locale
    let editor: FolderEditor
    let save: (String) -> String?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var name = ""
    @State private var error: String?

    var body: some View {
        let _ = locale
        VStack(alignment: .leading, spacing: 14) {
            Text(editor.title).uiFont(16, weight: .semibold)
            if let parent = editor.parent { Text(parent).uiFont(11).foregroundStyle(.secondary) }
            TextField(tr("文件夹名称", "Folder name"), text: $name)
                .textFieldStyle(.roundedBorder).focused($nameFocused)
            if let error { Text(error).uiFont(11).foregroundStyle(AppPalette.warning) }
            HStack {
                Spacer()
                Button(tr("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(editor.source == nil ? tr("创建", "Create") : tr("保存", "Save")) {
                    if let failure = save(name) { error = failure } else { dismiss() }
                }
                .buttonStyle(.borderedProminent).tint(AppPalette.accentAction)
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22).frame(width: 390)
        .onAppear {
            name = editor.source?.split(separator: "/").last.map(String.init) ?? ""
            nameFocused = true
        }
    }
}

struct MeetingRowMetadata: View {
    @Environment(\.locale) private var locale
    let meeting: Meeting
    let showFolder: Bool
    var body: some View {
        let _ = locale
        VStack(alignment: .leading, spacing: 2) {
            Text(formattedStartDateTime(meeting.recordingStartedAt ?? meeting.created))
            Text(formattedDurationLabel(meeting.duration))
        }
        .uiFont(10).monospacedDigit().foregroundStyle(.secondary)
        .lineLimit(1)
        if showFolder, let path = meeting.folderPath {
            RefinedBadge(title: path, icon: "folder").lineLimit(1).truncationMode(.middle).help(path)
        }
    }
}

struct RecordingsRootButton: View {
    @Environment(\.locale) private var locale
    let store: MeetingStore

    var body: some View {
        let _ = locale
        Button { store.revealRecordingsRoot() } label: {
            Label(tr("查看所有录音文件", "Open recordings folder"), systemImage: "folder")
                .fixedSize()
        }
        .buttonStyle(RefinedCapsuleButtonStyle(fill: .clear, foreground: .secondary, hoverFill: AppPalette.cardSubtle,
                                              horizontal: 7, vertical: 5))
    }
}
