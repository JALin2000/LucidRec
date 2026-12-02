import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

@MainActor
final class MeetingStore: ObservableObject {
    @Published var meetings: [Meeting] = []
    @Published private(set) var folders: [String] = []
    @Published private(set) var hintsEditedAfterOriginal: Set<String> = []
    @Published var selectedID: String?
    @Published var recordingID: String?
    @Published var elapsed: Double = 0
    @Published var starting = false
    @Published private(set) var activeCaptureSources: CaptureSourceMode?
    @Published var stopping = false
    @Published var errorMessage: String?
    @Published var query = ""
    @Published var playing = false
    @Published private(set) var playingSegmentID: String?
    @Published var tab = "transcript"
    @Published var transcriptVersion = "original" {
        didSet {
            if transcriptVersion != oldValue && playingSegmentID != nil { stopPlayback() }
        }
    }
    @Published var preferences = MeetingPreferences()
    @Published var vocabularyDraft = ""
    @Published private var vocabularyEdit: VocabularyEdit?
    @Published var showSettings = false
    @Published var settingsCategory: SettingsCategory = .general
    @Published var showSetup = false
    @Published private(set) var importingAudio = false
    @Published private(set) var switchingModel = false
    @Published var migrating = false
    @Published private var migrationStatus: MigrationStatus?
    @Published var libraryUnavailable = false
    var onRecordingStarted: (() -> Void)?
    var onRecordingStopped: (() -> Void)?
    var onTranscriptReady: (() -> Void)?
    let diagnostics = AudioDiagnostics()
    let modelManager = ModelManager()
    let capture = AudioCapture()
    let engine = TranscriptionEngine()
    private struct VisibleTranscript {
        let meetingID: String
        let version: String
        let reduceFillers: Bool
        let segments: [TranscriptSegment]
        let rows: [(segment: TranscriptSegment, text: String)]
    }
    private var visibleTranscript: VisibleTranscript?
    private var timer: Timer?
    private var startTime: Date?
    private var recordingBaseDuration: Double = 0
    private var activity: NSObjectProtocol?
    private var subscriptions: Set<AnyCancellable> = []
    private var players: [AVAudioPlayer] = []
    private var playbackTimer: Timer?
    private var playbackEndTime: Double?
    private var startTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var shuttingDown = false
    private var migrationTask: Task<Void, Never>?
    private var importTask: Task<Void, Never>?
    private struct MediaImport {
        let url: URL
        let folderPath: String?
    }
    private var pendingImports: [MediaImport] = []
    private var planningTasks: [String: Task<Void, Never>] = [:]
    private var planningAttempts: [String: UUID] = [:]
    private var pendingFolderRenames: Set<String> = []
    private var folderRenameTask: Task<Void, Never>?
    private var preferencesURL: URL { AppPaths.dataRoot.appendingPathComponent("preferences.json") }
    private let trashMeetingFolder: (URL) throws -> Void

    init(trashMeetingFolder: @escaping (URL) throws -> Void = { folder in
        try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
    }) {
        self.trashMeetingFolder = trashMeetingFolder
        showSetup = !AppSettings.shared.options.onboardingComplete
        do { (meetings, folders) = try readLibrary() }
        catch { libraryUnavailable = true; errorMessage = tr("无法读取会议目录：", "Cannot read the recording library: ") + error.localizedDescription }
        loadPreferences()
        selectedID = meetings.first?.id
        transcriptVersion = selected?.preferredTranscriptVersion ?? "original"
        if meetings.isEmpty && !libraryUnavailable { newMeeting() }
        engine.onResult = { [weak self] job, text, language, parts in
            self?.accept(job, text: text, language: language, parts: parts)
        }
        engine.onError = { [weak self] message in self?.errorMessage = message }
        engine.onJobStarted = { [weak self] job in
            guard let self, let runID = job.refinementID,
                  let index = self.meetings.firstIndex(where: { $0.id == job.meetingID }), self.meetings[index].refinement?.id == runID,
                  self.meetings[index].refinement?.isActive == true else { return }
            self.meetings[index].refinement?.state = "running"
            self.persist(self.meetings[index])
        }
        engine.onJobFailure = { [weak self] job, message in
            guard let self, job.isRefinement,
                  self.meetings.first(where: { $0.id == job.meetingID })?.refinement?.id == job.refinementID else { return }
            self.failRefinement(job.meetingID, message: message)
        }
        engine.onFatalError = { [weak self] message in
            guard let self, !self.shuttingDown else { return }
            // Capture owns the audio archives and keeps delivering chunks while ASR is paused.
            for meeting in self.meetings where ["queued", "running"].contains(meeting.refinement?.state ?? "") {
                self.failRefinement(meeting.id, message: message)
            }
        }
        capture.$error.compactMap { $0 }.sink { [weak self] message in self?.errorMessage = Self.captureMessage(message) }.store(in: &subscriptions)
        capture.$isRecording.dropFirst().sink { [weak self] running in
            guard let self, !running, self.recordingID != nil, !self.stopping, !self.starting else { return }
            Task { await self.stopRecording() }
        }.store(in: &subscriptions)
        modelManager.onReady = { [weak self] in
            guard let self, !self.shuttingDown else { return }
            self.resumePendingWork()
            if self.recording || self.engine.pendingCount > 0 { self.engine.start() }
        }
        diagnostics.$running.dropFirst().removeDuplicates().sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &subscriptions)
        modelManager.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        Task { @MainActor [weak self] in self?.resumePendingWork() }
        engine.$pendingCount.sink { [weak self] count in
            guard let self, count == 0 else { return }
            for index in self.meetings.indices where self.meetings[index].status == "processing" && self.meetings[index].outstanding.isEmpty {
                self.meetings[index].status = "complete"
                self.persist(self.meetings[index])
            }
            // @Published sends before its stored value changes. Defer until
            // the engine has actually become idle before moving queued paths.
            Task { @MainActor [weak self] in self?.organizePendingFolders() }
        }.store(in: &subscriptions)
    }

    private func readLibrary() throws -> (meetings: [Meeting], folders: [String]) {
        let fm = FileManager.default
        let root = AppPaths.recordings
        if AppSettings.shared.options.recordingsPath != nil && !fm.fileExists(atPath: root.path) {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: tr("录音库不可用，请连接存储设备或在设置中检查路径。", "The recording library is unavailable. Reconnect the drive or check Storage settings.")])
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var loaded: [Meeting] = []
        var discovered: [String] = []
        var seenIDs = Set<String>()
        var parents = [(url: root, path: String?.none)]
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let decoder = JSONDecoder()

        while let parent = parents.popLast() {
            for folder in try fm.contentsOfDirectory(at: parent.url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) {
                let name = folder.lastPathComponent
                guard MeetingFiles.safeRelativeFolderPath(name) != nil,
                      let values = try? folder.resourceValues(forKeys: keys),
                      values.isDirectory == true, values.isSymbolicLink != true else { continue }
                guard MeetingFiles.isMeetingDirectory(folder) else {
                    let path = parent.path.map { $0 + "/" + name } ?? name
                    discovered.append(path)
                    parents.append((folder, path))
                    continue
                }
                let file = MeetingFiles.readableMetadata(in: folder)
                guard !MeetingFiles.isSymbolicLink(MeetingFiles.working(in: folder)), !MeetingFiles.isSymbolicLink(file),
                      let data = try? Data(contentsOf: file), var meeting = try? decoder.decode(Meeting.self, from: data) else { continue }
                meeting.directoryName = name
                meeting.folderPath = parent.path
                guard seenIDs.insert(meeting.id).inserted else {
                    errorMessage = tr("发现重复会议 ID，未合并或覆盖文件。", "Duplicate meeting ID found; files were not merged or overwritten.")
                    continue
                }
                do { try MeetingFiles.organize(&meeting) }
                catch { errorMessage = tr("会议文件整理未完成，已有文件保留：", "Meeting file organization is incomplete; existing files are retained: ") + error.localizedDescription }
                if ["starting", "recording", "processing", "recovered"].contains(meeting.status) {
                    meeting.status = "recovered"
                    do { meeting = try RecordingRecovery.recover(meeting) }
                    catch { errorMessage = "恢复会议录音时出错：\(error.localizedDescription)" }
                }
                MeetingFiles.rebase(&meeting)
                if var run = meeting.refinement, ["planning", "queued", "running"].contains(run.state) {
                    run.state = run.chunks.isEmpty ? "waiting" : "queued"
                    meeting.refinement = run
                }
                try MeetingFiles.save(meeting)
                loaded.append(meeting)
            }
        }
        return (loaded.sorted { $0.created > $1.created }, sortedFolders(discovered))
    }

    func reloadLibrary() {
        guard !recording, !starting, !stopping, !migrating, !importingAudio, engine.pendingCount == 0, planningTasks.isEmpty else { return }
        do {
            errorMessage = nil
            let loaded = try readLibrary()
            stopPlayback(); meetings = loaded.meetings; folders = loaded.folders; libraryUnavailable = false
            hintsEditedAfterOriginal.formIntersection(loaded.meetings.map(\.id))
            if !meetings.contains(where: { $0.id == selectedID }) { selectedID = meetings.first?.id }
            transcriptVersion = selected?.preferredTranscriptVersion ?? "original"
            if meetings.isEmpty { newMeeting() }
            resumePendingWork()
        } catch { libraryUnavailable = true; errorMessage = tr("无法读取会议目录：", "Cannot read the recording library: ") + error.localizedDescription }
    }

    var selected: Meeting? { meetings.first { $0.id == selectedID } }
    var visibleMeetings: [Meeting] { query.isEmpty ? meetings : meetings.filter { $0.title.localizedCaseInsensitiveContains(query) } }
    var recording: Bool { recordingID != nil }
    var canStart: Bool { !recording && !starting && !stopping && !shuttingDown && !migrating && !switchingModel && !importingAudio && !libraryUnavailable && !diagnostics.running }
    var visibleSegments: [TranscriptSegment] { selected?.ordered(version: transcriptVersion) ?? [] }

    func visibleTranscriptRows(reduceFillers: Bool) -> [(segment: TranscriptSegment, text: String)] {
        guard let meeting = selected else {
            visibleTranscript = nil
            return []
        }
        let segments = meeting.unsortedSegments(version: transcriptVersion)
        // Array equality short-circuits for shared storage and checks every row
        // when content changes, including edits that keep the same count and IDs.
        if let snapshot = visibleTranscript,
           snapshot.meetingID == meeting.id, snapshot.version == transcriptVersion,
           snapshot.reduceFillers == reduceFillers, snapshot.segments == segments {
            return snapshot.rows
        }
        let rows = meeting.visibleSegments(version: transcriptVersion, reduceFillers: reduceFillers)
        visibleTranscript = VisibleTranscript(meetingID: meeting.id, version: transcriptVersion,
                                              reduceFillers: reduceFillers, segments: segments, rows: rows)
        return rows
    }

    func newMeeting(inFolder folderPath: String? = nil) {
        guard canStart, organizationFolderURL(folderPath) != nil else { return }
        commitVocabularyDraft()
        stopPlayback()
        if let draft = meetings.first(where: { $0.status == "draft" && $0.folderPath == folderPath }) {
            select(draft.id)
            return
        }
        let meeting = makeMeeting(title: tr("会议 · ", "Meeting · ") + formattedDate(Date()), folderPath: folderPath)
        guard persist(meeting, creating: true) else { return }
        meetings.insert(meeting, at: 0)
        selectedID = meeting.id
        tab = "transcript"
        transcriptVersion = "original"
    }

    private func makeMeeting(title: String, folderPath: String? = nil) -> Meeting {
        var meeting = Meeting()
        meeting.title = title
        meeting.folderPath = folderPath
        meeting.language = AppSettings.shared.options.defaultLanguage
        if let hints = preferences.lastUsedHints {
            meeting.templateID = hints.templateID
            meeting.vocabulary = hints.vocabulary
            meeting.recognitionContext = hints.context
        }
        meeting.autoRefineRequested = AppSettings.shared.options.autoRefine
        MeetingFiles.assignNewFolder(&meeting)
        return meeting
    }

    func chooseAudioImport() {
        guard canStart else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = AudioImport.allowedContentTypes
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = tr("导入音视频", "Import audio or video")
        panel.message = tr("支持 MP3、M4A、WAV、MP4、MOV 等常用音视频，仅提取音频保存在本机。",
                           "Choose media such as MP3, M4A, WAV, MP4 or MOV. Only the extracted audio is stored on this Mac.")
        if panel.runModal() == .OK { importMediaFiles(panel.urls) }
    }

    func uniqueTitle(_ base: String, inFolder folderPath: String?) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? tr("导入媒体", "Imported media") : trimmed
        let existing = Set(meetings.lazy.filter { $0.folderPath == folderPath }.map {
            $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        var candidate = title
        var suffix = 2
        while existing.contains(candidate.lowercased()) {
            candidate = "\(title) (\(suffix))"
            suffix += 1
        }
        return candidate
    }

    func cancelAudioImport() {
        pendingImports.removeAll()
        importTask?.cancel()
    }

    var canQueueMediaImport: Bool { !shuttingDown && (canStart || importingAudio) }

    @discardableResult
    func importMediaFiles(_ urls: [URL], intoFolder folderPath: String? = nil) -> Bool {
        guard canQueueMediaImport, importTask?.isCancelled != true else { return false }
        let supported = urls.filter(AudioImport.isSupported)
        guard !supported.isEmpty else { errorMessage = AudioImport.unsupportedMessage; return false }
        guard organizationFolderURL(folderPath) != nil else {
            errorMessage = tr("导入文件夹已不可用。", "The import folder is no longer available.")
            return false
        }
        pendingImports.append(contentsOf: supported.map { MediaImport(url: $0, folderPath: folderPath) })
        if importTask == nil {
            importingAudio = true
            errorMessage = nil
            importTask = Task { await processPendingImports() }
        }
        return true
    }

    func importAudio(from url: URL, intoFolder folderPath: String? = nil) async {
        let startedQueue = importTask == nil
        guard !Task.isCancelled, importMediaFiles([url], intoFolder: folderPath), let task = importTask else { return }
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: {
            if startedQueue { task.cancel() }
        })
    }

    private func processPendingImports() async {
        defer {
            pendingImports.removeAll()
            importTask = nil
            importingAudio = false
        }
        while !Task.isCancelled, !pendingImports.isEmpty {
            let batch = pendingImports
            pendingImports.removeAll(keepingCapacity: true)
            for item in batch {
                guard !Task.isCancelled else { return }
                await prepareImport(from: item.url, intoFolder: item.folderPath)
            }
        }
    }

    private func prepareImport(from url: URL, intoFolder folderPath: String?) async {
        commitVocabularyDraft()
        stopPlayback()
        let base = url.deletingPathExtension().lastPathComponent
        var meeting = makeMeeting(title: uniqueTitle(base, inFolder: folderPath), folderPath: folderPath)
        let library = AppPaths.recordings
        let staging = library.appendingPathComponent(".import-\(meeting.id)", isDirectory: true)
        let fm = FileManager.default
        do {
            if AppSettings.shared.options.recordingsPath != nil && !fm.fileExists(atPath: library.path) {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: library.path])
            }
            try StorageMigration.checkWritable(library)
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: staging) }

            let task = Task.detached(priority: .userInitiated) { try await AudioImport.prepare(from: url, in: staging) }
            let audio = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            try Task.checkCancellation()
            guard !shuttingDown else { return }
            guard organizationFolderURL(folderPath) != nil else {
                errorMessage = tr("导入文件夹已不可用。", "The import folder is no longer available.")
                return
            }
            let title = uniqueTitle(base, inFolder: folderPath)
            if meeting.title != title {
                meeting.title = title
                MeetingFiles.assignNewFolder(&meeting)
            }
            meeting.importedAudioFilename = url.lastPathComponent
            meeting.duration = audio.duration
            meeting.chunks = audio.chunks
            meeting.status = meeting.chunks.isEmpty ? "complete" : "processing"
            if meeting.autoRefineRequested == true { meeting.refinement = makeRun(meeting) }
            MeetingFiles.rebase(&meeting)
            try MeetingFiles.save(meeting, in: staging)
            try fm.moveItem(at: staging, to: meeting.folder)
            meetings.insert(meeting, at: 0)
            query = ""
            select(meeting.id)
            autoExport(meeting)
            if modelManager.available {
                enqueueOriginal(meeting)
                kickRefinements()
            } else { showSetup = true }
        } catch is CancellationError {
            // Discard any partially extracted audio in the staging folder.
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = tr("无法导入“\(url.lastPathComponent)”：", "Could not import “\(url.lastPathComponent)”: ") + error.localizedDescription
        }
    }

    func updateTitle(_ value: String) {
        updateSelected { $0.title = value }
        if let selected {
            if selected.status != "draft" { autoExport(selected) }
            pendingFolderRenames.insert(selected.id)
        }
        folderRenameTask?.cancel()
        folderRenameTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 700_000_000) } catch { return }
            self?.organizePendingFolders()
        }
    }
    private func organizePendingFolders() {
        guard !recording, !starting, !stopping, !migrating, !importingAudio, !libraryUnavailable,
              engine.pendingCount == 0, planningTasks.isEmpty, !diagnostics.running else { return }
        for id in Array(pendingFolderRenames) {
            guard let index = meetings.firstIndex(where: { $0.id == id }) else { pendingFolderRenames.remove(id); continue }
            guard !hasOrganizationBlockingWork(meetings[index]) else { continue }
            do {
                stopPlayback()
                try MeetingFiles.organize(&meetings[index])
                guard persist(meetings[index]) else { continue }
                pendingFolderRenames.remove(id)
            } catch { errorMessage = tr("会议文件夹暂未更名，文件仍保留：", "Meeting folder rename is pending; files are retained: ") + error.localizedDescription }
        }
    }
    func updateNotes(_ value: String) { updateSelected { $0.notes = value }; if let selected, selected.status != "draft" { autoExport(selected) } }
    func updateLanguage(_ value: String) { updateHints { $0.language = value } }
    func updateVocabulary(_ value: String) { updateHints { $0.vocabulary = String(value.prefix(2000)) } }
    func updateRecognitionContext(_ value: String) { updateHints { $0.recognitionContext = String(value.prefix(1000)) } }

    private func updateHints(_ body: (inout Meeting) -> Void) {
        guard let index = meetings.firstIndex(where: { $0.id == selectedID }) else { return }
        let previous = meetings[index]
        var meeting = previous
        body(&meeting)
        guard meeting.language != previous.language || meeting.hints != previous.hints else { return }
        guard persist(meeting) else { return }
        meetings[index] = meeting
        if meeting.status == "complete", meeting.refinement == nil {
            hintsEditedAfterOriginal.insert(meeting.id)
        }
        rememberEditedHints()
    }

    func needsRefinementForUpdatedHints(_ meeting: Meeting) -> Bool {
        if let run = meeting.refinement {
            return !run.isActive && (meeting.language != run.language || (meeting.vocabulary ?? "") != run.vocabulary ||
                (meeting.recognitionContext ?? "") != run.context)
        }
        return meeting.status == "complete" && meeting.duration > 0 && hintsEditedAfterOriginal.contains(meeting.id)
    }

    func updateAutoRefine(_ value: Bool) { updateSelected { $0.autoRefineRequested = value } }

    private func updateSelected(_ body: (inout Meeting) -> Void) {
        guard let index = meetings.firstIndex(where: { $0.id == selectedID }) else { return }
        body(&meetings[index])
        persist(meetings[index])
    }

    func select(_ id: String) {
        commitVocabularyDraft()
        vocabularyEdit = nil
        stopPlayback()
        selectedID = id
        tab = "transcript"
        transcriptVersion = selected?.preferredTranscriptVersion ?? "original"
    }

    private var canOrganizeLibrary: Bool {
        !recording && !starting && !stopping && !shuttingDown && !migrating && !importingAudio && !libraryUnavailable
    }

    private func organizationFolderURL(_ path: String?) -> URL? {
        let root = AppPaths.recordings
        guard let path else { return MeetingFiles.isLibraryDirectory(root, allowRoot: true) ? root : nil }
        guard MeetingFiles.safeRelativeFolderPath(path) == path, folders.contains(path) else { return nil }
        let url = root.appendingPathComponent(path, isDirectory: true)
        return MeetingFiles.isLibraryDirectory(url) && !MeetingFiles.isMeetingDirectory(url) ? url : nil
    }

    static func folder(_ path: String, isInside ancestor: String) -> Bool {
        path == ancestor || path.hasPrefix(ancestor + "/")
    }

    private func meetings(inSubtree path: String) -> [Meeting] {
        meetings.filter { meeting in
            meeting.folderPath.map { Self.folder($0, isInside: path) } ?? false
        }
    }

    private func hasOrganizationBlockingWork(_ meeting: Meeting) -> Bool {
        meeting.status == "processing" || meeting.refinement?.isActive == true ||
            planningTasks[meeting.id] != nil || engine.hasPendingWork(for: meeting.id)
    }

    func canModifyFolder(_ path: String) -> Bool {
        canOrganizeLibrary && folders.contains(path) && !meetings(inSubtree: path).contains(where: hasOrganizationBlockingWork)
    }

    func canMoveMeeting(_ meeting: Meeting) -> Bool {
        canOrganizeLibrary && !hasOrganizationBlockingWork(meeting)
    }

    func canMoveMeeting(_ id: String) -> Bool {
        meetings.first(where: { $0.id == id }).map { canMoveMeeting($0) } ?? false
    }

    private func sortedFolders(_ paths: [String]) -> [String] {
        paths.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    @discardableResult
    func createFolder(name: String, parentPath: String? = nil) -> String? {
        guard canOrganizeLibrary, let parent = organizationFolderURL(parentPath) else { return nil }
        let name = MeetingFiles.safeFolderName(name)
        guard !name.isEmpty else {
            errorMessage = tr("请输入有效的文件夹名称。", "Enter a valid folder name.")
            return nil
        }
        let destination = parent.appendingPathComponent(name, isDirectory: true)
        do {
            // mkdir is exclusive; Foundation's createDirectory can succeed when a directory already exists.
            guard mkdir(destination.path, 0o755) == 0 else {
                if errno == EEXIST {
                    errorMessage = tr("这里已有同名文件或文件夹。", "A file or folder with that name already exists here.")
                    return nil
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let path = parentPath.map { $0 + "/" + name } ?? name
            folders = sortedFolders(folders + [path])
            errorMessage = nil
            return path
        } catch {
            errorMessage = tr("无法创建文件夹：", "Could not create the folder: ") + error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func renameFolder(at path: String, to newName: String) -> String? {
        let name = MeetingFiles.safeFolderName(newName)
        guard !name.isEmpty else {
            errorMessage = tr("请输入有效的文件夹名称。", "Enter a valid folder name.")
            return nil
        }
        let parentPath = path.lastIndex(of: "/").map { String(path[..<$0]) }
        return relocateFolder(path, toParent: parentPath, named: name)
    }

    @discardableResult
    func moveFolder(_ sourcePath: String, toParent targetParent: String?) -> Bool {
        guard let name = sourcePath.split(separator: "/").last else { return false }
        return relocateFolder(sourcePath, toParent: targetParent, named: String(name)) != nil
    }

    private func relocateFolder(_ path: String, toParent parentPath: String?, named name: String) -> String? {
        guard canModifyFolder(path), let source = organizationFolderURL(path) else { return nil }
        if let parentPath, Self.folder(parentPath, isInside: path) {
            errorMessage = tr("不能将文件夹移入自身或其子文件夹。", "A folder cannot move into itself or one of its subfolders.")
            return nil
        }
        guard let parent = organizationFolderURL(parentPath) else { return nil }
        let newPath = parentPath.map { $0 + "/" + name } ?? name
        guard newPath != path else { errorMessage = nil; return path }
        do {
            try FileManager.default.moveItem(at: source, to: parent.appendingPathComponent(name, isDirectory: true))
        } catch {
            errorMessage = tr("无法移动或重命名文件夹：", "Could not move or rename the folder: ") + error.localizedDescription
            return nil
        }

        stopPlayback()
        errorMessage = nil
        // The on-disk hierarchy is authoritative if a manifest save fails or the app quits mid-update.
        func relocatedPath(_ oldPath: String) -> String {
            newPath + oldPath.dropFirst(path.count)
        }
        var updated = meetings
        for index in updated.indices {
            guard let oldPath = updated[index].folderPath, Self.folder(oldPath, isInside: path) else { continue }
            updated[index].folderPath = relocatedPath(oldPath)
            MeetingFiles.rebase(&updated[index])
            persist(updated[index])
        }
        meetings = updated
        folders = sortedFolders(folders.map { Self.folder($0, isInside: path) ? relocatedPath($0) : $0 })
        visibleTranscript = nil
        return newPath
    }

    @discardableResult
    func moveMeeting(_ id: String, toFolder targetFolderPath: String?) -> Bool {
        guard let index = meetings.firstIndex(where: { $0.id == id }), canMoveMeeting(meetings[index]),
              let parent = organizationFolderURL(targetFolderPath) else { return false }
        var meeting = meetings[index]
        let source = meeting.folder
        guard MeetingFiles.isLibraryDirectory(source), MeetingFiles.isMeetingDirectory(source) else { return false }
        guard meeting.folderPath != targetFolderPath else { errorMessage = nil; return true }
        let fm = FileManager.default
        var destination = parent.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        if fm.fileExists(atPath: destination.path) || MeetingFiles.isSymbolicLink(destination) {
            destination = parent.appendingPathComponent(MeetingFiles.directoryName(for: meeting, fullID: true), isDirectory: true)
        }
        do {
            try fm.moveItem(at: source, to: destination)
        } catch {
            errorMessage = tr("无法移动会议：", "Could not move the meeting: ") + error.localizedDescription
            return false
        }
        if selectedID == id { stopPlayback() }
        errorMessage = nil
        meeting.directoryName = destination.lastPathComponent
        meeting.folderPath = targetFolderPath
        MeetingFiles.rebase(&meeting)
        meetings[index] = meeting
        visibleTranscript = nil
        persist(meeting)
        return true
    }

    func deleteFolder(_ path: String) {
        guard canModifyFolder(path), let folder = organizationFolderURL(path) else { return }
        let ids = Set(meetings(inSubtree: path).map(\.id))
        if let selectedID, ids.contains(selectedID) { stopPlayback() }
        do {
            try trashMeetingFolder(folder)
        } catch {
            errorMessage = tr("无法将文件夹移到废纸篓：", "Could not move the folder to Trash: ") + error.localizedDescription
            return
        }
        errorMessage = nil
        meetings.removeAll { ids.contains($0.id) }
        folders.removeAll { Self.folder($0, isInside: path) }
        pendingFolderRenames.subtract(ids)
        hintsEditedAfterOriginal.subtract(ids)
        updateSelectionAfterDeletion(ids)
    }

    func revealOrganizationFolder(_ path: String) {
        guard let folder = organizationFolderURL(path) else { return }
        NSWorkspace.shared.open(folder)
    }

    func canDeleteMeeting(_ id: String) -> Bool {
        !starting && !stopping && !shuttingDown && !migrating && !importingAudio && !libraryUnavailable && recordingID != id && meetings.contains { $0.id == id }
    }

    func deleteMeeting(_ id: String) {
        guard canDeleteMeeting(id), let index = meetings.firstIndex(where: { $0.id == id }) else { return }
        let meeting = meetings[index]
        // Move the entire folder, including both archives, live chunks, both
        // transcripts, notes and refinement results. Never delete only the row.
        guard MeetingFiles.isLibraryDirectory(meeting.folder) else {
            errorMessage = "会议目录不正确，未删除任何文件。"
            return
        }
        stopPlayback()
        do { try trashMeetingFolder(meeting.folder) }
        catch {
            errorMessage = "无法将会议和录音移到废纸篓，会议仍保留：\(error.localizedDescription)"
            return
        }
        // No suspension points: remove the manifest from memory before queue
        // notifications or late inference/planning callbacks can persist it.
        meetings.remove(at: index)
        hintsEditedAfterOriginal.remove(id)
        pendingFolderRenames.remove(id)
        planningAttempts.removeValue(forKey: id)
        planningTasks.removeValue(forKey: id)?.cancel()
        engine.cancelMeeting(id)
        updateSelectionAfterDeletion([id])
    }

    private func updateSelectionAfterDeletion(_ ids: Set<String>) {
        if let lastID = preferences.lastMeetingID, ids.contains(lastID) {
            preferences.lastMeetingID = nil
            persistPreferences()
        }
        guard let selectedID, ids.contains(selectedID) else { return }
        vocabularyDraft = ""
        if meetings.isEmpty {
            self.selectedID = nil
            query = ""
            newMeeting()
        } else {
            if visibleMeetings.isEmpty { query = "" }
            select(visibleMeetings.first?.id ?? meetings[0].id)
        }
    }

    func startRecording() async {
        if let startTask { await startTask.value; return }
        guard canStart else { return }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.performStartRecording()
        }
        startTask = task
        await task.value
        startTask = nil
    }

    func startNewRecording() async {
        guard canStart, startTask == nil else { return }
        newMeeting(inFolder: selected?.folderPath)
        guard selected?.status == "draft" else { return }
        await startRecording()
    }

    private func performStartRecording() async {
        guard canStart else { return }
        commitVocabularyDraft()
        if selected == nil || selected?.isImported == true { newMeeting(inFolder: selected?.folderPath) }
        guard let initial = selected, !initial.isImported,
              let index = meetings.firstIndex(where: { $0.id == initial.id }) else { return }
        let isResuming = initial.canResumeRecording
        let previousTranscriptVersion = transcriptVersion
        let previousElapsed = elapsed
        let sources = AppSettings.shared.options.captureSources
        starting = true
        activeCaptureSources = sources
        defer {
            starting = false
            if recordingID == nil {
                activeCaptureSources = nil
                recordingBaseDuration = 0
                engine.setRefinementsPaused(false)
                kickRefinements()
            }
        }
        engine.setRefinementsPaused(true)
        errorMessage = nil
        stopPlayback()

        var candidate = initial
        let baseFrame: Int64
        do {
            if AppSettings.shared.options.recordingsPath != nil && !FileManager.default.fileExists(atPath: AppPaths.recordings.path) {
                throw NSError(domain: "LocalVerbatim.Storage", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("录音库不可用，请检查存储设备。", "The recording library is unavailable. Check the storage device.")])
            }
            try StorageMigration.checkWritable(AppPaths.recordings)
            guard MeetingFiles.isLibraryDirectory(initial.folder) else { throw CocoaError(.fileNoSuchFile) }
            if isResuming {
                if initial.status == "recovered" { candidate = try RecordingRecovery.recover(initial) }
                baseFrame = existingArchiveFrameCount(in: initial.folder)
                if let run = candidate.refinement, run.state == "complete" || !run.segments.isEmpty {
                    var history = candidate.refinementHistory ?? []
                    if !history.contains(where: { $0.id == run.id }) { history.append(run) }
                    candidate.refinementHistory = history
                }
                candidate.refinement = nil
                let existingSources = candidate.captureSources ?? archivedCaptureSources(in: initial.folder)
                candidate.captureSources = existingSources.union(sources)
                if baseFrame > 0 {
                    candidate.takeBoundaries = Array(Set((candidate.takeBoundaries ?? []).filter { $0 > 0 } + [baseFrame])).sorted()
                }
            } else {
                baseFrame = 0
                candidate.captureSources = sources
            }
        } catch {
            errorMessage = Self.captureMessage(error.localizedDescription)
            return
        }

        candidate.status = "starting"
        guard persist(candidate) else { return }
        meetings[index] = candidate
        if isResuming {
            transcriptVersion = "original"
            if let run = initial.refinement {
                planningTasks.removeValue(forKey: initial.id)?.cancel()
                planningAttempts.removeValue(forKey: initial.id)
                engine.cancelRefinement(meetingID: initial.id, runID: run.id, interruptActive: true)
            }
        }
        recordingBaseDuration = Double(baseFrame) / 16_000
        elapsed = recordingBaseDuration

        do {
            try await capture.start(directory: initial.folder, microphoneID: AppSettings.shared.options.microphoneID,
                                    sources: sources, resumeAtFrame: isResuming ? baseFrame : nil) { [weak self] chunk in
                self?.receivedChunk(chunk, meetingID: initial.id)
            }
            recordingID = initial.id
            let started = Date()
            startTime = started
            if meetings[index].recordingStartedAt == nil { meetings[index].recordingStartedAt = started }
            meetings[index].status = "recording"
            rememberHints(meetings[index])
            persist(meetings[index])
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "保存会议录音")
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let startTime = self.startTime else { return }
                    self.elapsed = self.recordingBaseDuration + Date().timeIntervalSince(startTime)
                }
            }
            onRecordingStarted?()
            if !shuttingDown && modelManager.available {
                if meetings[index].outstanding.isEmpty { engine.start() }
                else { enqueueOriginal(meetings[index]) }
            }
        } catch {
            errorMessage = error is CancellationError ? nil : Self.captureMessage(error.localizedDescription)
            let currentFrames = existingArchiveFrameCount(in: initial.folder)
            if currentFrames > baseFrame {
                meetings[index].status = "recovered"
                meetings[index].duration = max(meetings[index].duration, Double(currentFrames) / 16_000)
            } else if isResuming {
                var restored = initial
                // Original ASR can finish earlier jobs while capture is starting.
                restored.completedIDs = meetings[index].completedIDs
                restored.segments = meetings[index].segments
                restored.peakMemoryGB = meetings[index].peakMemoryGB
                if var run = restored.refinement, ["planning", "running"].contains(run.state) {
                    run.state = run.chunks.isEmpty ? "waiting" : "queued"
                    restored.refinement = run
                }
                if restored.status == "processing", restored.completedIDs != initial.completedIDs, restored.outstanding.isEmpty {
                    restored.status = "complete"
                }
                meetings[index] = restored
                if selectedID == initial.id { transcriptVersion = previousTranscriptVersion }
                elapsed = previousElapsed
            } else {
                meetings[index].status = "draft"
                meetings[index].captureSources = nil
            }
            persist(meetings[index])
        }
    }

    private func archiveFrameCount(for source: String, in folder: URL) -> Int64? {
        let file = folder.appendingPathComponent("\(source).wav")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let bytes = (attributes[.size] as? NSNumber)?.int64Value, bytes >= 44 else { return nil }
        return (bytes - 44) / 2
    }

    private func existingArchiveFrameCount(in folder: URL) -> Int64 {
        CaptureSourceMode.both.sources.compactMap { archiveFrameCount(for: $0, in: folder) }.max() ?? 0
    }

    private func archivedCaptureSources(in folder: URL) -> CaptureSourceMode {
        let sources = CaptureSourceMode.both.sources.filter { archiveFrameCount(for: $0, in: folder) != nil }
        return CaptureSourceMode.allCases.first { $0.sources == sources } ?? .both
    }

    private func recordingArchiveDuration(for meeting: Meeting) -> Double {
        let frames = meeting.audioSources.compactMap { archiveFrameCount(for: $0, in: meeting.folder) }.max() ?? 0
        return Double(frames) / 16_000
    }

    func stopRecording() async {
        if let stopTask { await stopTask.value; return }
        if let startTask { await startTask.value }
        if let stopTask { await stopTask.value; return }
        guard recordingID != nil else { return }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.performStopRecording()
        }
        stopTask = task
        await task.value
        stopTask = nil
    }

    private func performStopRecording() async {
        guard let id = recordingID else { return }
        stopping = true
        await capture.stop()
        timer?.invalidate()
        timer = nil
        if let index = meetings.firstIndex(where: { $0.id == id }) {
            let archiveDuration = recordingArchiveDuration(for: meetings[index])
            meetings[index].duration = max(elapsed, meetings[index].chunks.map(\.end).max() ?? 0, archiveDuration)
            meetings[index].status = meetings[index].outstanding.isEmpty ? "complete" : "processing"
            meetings[index].peakMemoryGB = engine.peakGB
            rememberHints(meetings[index])
            if meetings[index].autoRefineRequested == true && meetings[index].refinement == nil {
                meetings[index].refinement = makeRun(meetings[index])
            }
            persist(meetings[index])
            autoExport(meetings[index])
        }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        recordingID = nil
        activeCaptureSources = nil
        startTime = nil
        recordingBaseDuration = 0
        stopping = false
        organizePendingFolders()
        onRecordingStopped?()
        if !shuttingDown {
            engine.setRefinementsPaused(false)
            kickRefinements()
        }
    }

    private func receivedChunk(_ chunk: AudioChunk, meetingID: String) {
        guard let index = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        meetings[index].chunks.append(chunk)
        meetings[index].duration = max(meetings[index].duration, chunk.end)
        persist(meetings[index]) // Commit job to disk BEFORE sending it to ASR.
        engine.enqueue([TranscriptionJob(meetingID: meetingID, chunk: chunk, language: meetings[index].language,
                                         vocabulary: meetings[index].vocabulary ?? "", context: meetings[index].recognitionContext ?? "")])
    }

    private func accept(_ job: TranscriptionJob, text: String, language: String, parts: [TranscriptionPart]) {
        if job.isRefinement { acceptRefinement(job, text: text, language: language, parts: parts); return }
        guard let index = meetings.firstIndex(where: { $0.id == job.meetingID }), !meetings[index].completedIDs.contains(job.chunk.id) else { return }
        let meeting = meetings[index]
        let raw = rawResult(job, text: text, language: language, parts: parts)
        if let data = try? JSONSerialization.data(withJSONObject: raw, options: [.prettyPrinted, .sortedKeys]) {
            do {
                try FileManager.default.createDirectory(at: MeetingFiles.results(in: meeting.folder), withIntermediateDirectories: true)
                try data.write(to: MeetingFiles.results(in: meeting.folder).appendingPathComponent("\(job.chunk.id).result.json"), options: .atomic)
            }
            catch { errorMessage = "无法保存转写原文：\(error.localizedDescription)"; return }
        }
        meetings[index].segments.append(contentsOf: resultSegments(job, text: text, language: language, parts: parts,
                                                                  previousSegments: meeting.segments))
        meetings[index].completedIDs.append(job.chunk.id)
        meetings[index].peakMemoryGB = max(meetings[index].peakMemoryGB ?? 0, engine.peakGB)
        if !["starting", "recording"].contains(meetings[index].status) && meetings[index].outstanding.isEmpty {
            meetings[index].status = "complete"
        }
        persist(meetings[index])
        autoExport(meetings[index])
        if meetings[index].status == "complete" && meetings[index].refinement == nil && meetings[index].autoRefineRequested != true { onTranscriptReady?() }
        kickRefinements()
    }

    func retrySelected() {
        guard !switchingModel else { return }
        guard modelManager.available else { showSetup = true; return }
        guard var meeting = selected, meeting.status != "starting" else { return }
        errorMessage = nil
        if meeting.id != recordingID {
            do {
                meeting = try RecordingRecovery.recover(meeting)
                if let index = meetings.firstIndex(where: { $0.id == meeting.id }) { meetings[index] = meeting }
                persist(meeting)
            } catch { errorMessage = "无法恢复待转写音频：\(error.localizedDescription)"; return }
        }
        enqueueOriginal(meeting)
        kickRefinements()
    }

    private func enqueueOriginal(_ meeting: Meeting) {
        guard !meeting.outstanding.isEmpty else { return }
        engine.enqueue(meeting.outstanding.map { TranscriptionJob(meetingID: meeting.id, chunk: $0, language: meeting.language,
                                                                  vocabulary: meeting.vocabulary ?? "", context: meeting.recognitionContext ?? "") })
        engine.start()
    }

    @discardableResult
    func persist(_ meeting: Meeting, creating: Bool = false) -> Bool {
        guard !libraryUnavailable else { return false }
        do {
            if creating {
                guard !FileManager.default.fileExists(atPath: meeting.folder.path) else {
                    throw CocoaError(.fileWriteFileExists)
                }
            } else {
                guard MeetingFiles.isMeetingDirectory(meeting.folder) else {
                    throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: meeting.folder.path])
                }
            }
            try MeetingFiles.save(meeting)
            return true
        } catch { errorMessage = "会议保存失败：\(error.localizedDescription)"; return false }
    }

    private func autoExport(_ meeting: Meeting) {
        guard MeetingFiles.isLibraryDirectory(meeting.folder), MeetingFiles.isMeetingDirectory(meeting.folder),
              !MeetingFiles.isSymbolicLink(MeetingFiles.transcripts(in: meeting.folder)) else { return }
        do {
            try FileManager.default.createDirectory(at: MeetingFiles.transcripts(in: meeting.folder), withIntermediateDirectories: true)
            for ext in ["txt", "md", "srt"] {
                try meeting.exportText(format: ext).write(to: MeetingFiles.transcript(in: meeting.folder, format: ext), atomically: true, encoding: .utf8)
                if let run = meeting.refinement, !run.segments.isEmpty || run.state == "complete" {
                    try meeting.exportText(format: ext, version: "refined").write(to: MeetingFiles.transcript(in: meeting.folder, format: ext, refined: true), atomically: true, encoding: .utf8)
                }
            }
        } catch { errorMessage = "导出失败：\(error.localizedDescription)" }
    }

    func export(_ format: String) {
        guard let meeting = selected else { return }
        let panel = NSSavePanel()
        let historyNumber = meeting.refinementHistory?.firstIndex { Meeting.historyVersion($0) == transcriptVersion }.map { "-\($0 + 1)" } ?? ""
        let suffix = (meeting.refinementRun(version: transcriptVersion) != nil ? tr("-二次识别", "-second-pass") + historyNumber : tr("-原稿", "-original")) + (AppSettings.shared.options.reduceFillers ? tr("-减少语气词", "-fewer-fillers") : "")
        panel.nameFieldStringValue = "\(meeting.title.replacingOccurrences(of: "/", with: "-"))\(suffix).\(format)"
        panel.allowedContentTypes = [UTType(filenameExtension: format) ?? .plainText]
        if panel.runModal() == .OK, let url = panel.url {
            do { try meeting.exportText(format: format, version: transcriptVersion, reduceFillers: AppSettings.shared.options.reduceFillers).write(to: url, atomically: true, encoding: .utf8) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func copyTranscript() {
        guard let selected else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selected.exportText(format: "txt", version: transcriptVersion, reduceFillers: AppSettings.shared.options.reduceFillers), forType: .string)
    }

    func openSettings(category: SettingsCategory = .general) {
        settingsCategory = category
        showSetup = false
        showSettings = true
    }

    func revealRecordingsRoot() {
        organizePendingFolders()
        NSWorkspace.shared.open(AppPaths.recordings)
    }

    func revealMeetingFolder(_ id: String) {
        organizePendingFolders()
        guard let meeting = meetings.first(where: { $0.id == id }), MeetingFiles.isLibraryDirectory(meeting.folder) else { return }
        NSWorkspace.shared.open(meeting.folder)
    }

    func revealFolder() {
        if let selectedID { revealMeetingFolder(selectedID) }
        else { revealRecordingsRoot() }
    }

    func play(at seconds: Double = 0) {
        play(from: seconds, to: nil, segmentID: nil, focusSource: nil)
    }

    func togglePlayback(for segment: TranscriptSegment) {
        if playing && playingSegmentID == segment.id {
            stopPlayback()
        } else {
            play(from: max(0, segment.start - 0.12), to: segment.end > segment.start ? segment.end + 0.25 : nil,
                 segmentID: segment.id, focusSource: segment.source)
        }
    }

    private func play(from startSeconds: Double, to endSeconds: Double?, segmentID: String?, focusSource: String?) {
        guard let meeting = selected, meeting.status != "starting", meeting.id != recordingID else { return }
        stopPlayback()
        for source in meeting.audioSources {
            let url = meeting.folder.appendingPathComponent("\(source).wav")
            if let player = try? AVAudioPlayer(contentsOf: url), player.duration > startSeconds {
                player.currentTime = startSeconds
                if let focusSource, meeting.audioSources.count > 1 { player.volume = source == focusSource ? 1 : 0.15 }
                player.prepareToPlay()
                players.append(player)
            }
        }
        guard let first = players.first else { errorMessage = "尚无可播放的录音。"; return }
        let start = first.deviceCurrentTime + 0.08
        let firstCheck = ProcessInfo.processInfo.systemUptime + 0.08
        players = players.filter { $0.play(atTime: start) }
        guard !players.isEmpty else { errorMessage = "尚无可播放的录音。"; return }
        playingSegmentID = segmentID
        playbackEndTime = endSeconds
        playing = true
        let timer = Timer(timeInterval: endSeconds == nil ? 0.3 : 0.05, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self, self.playbackTimer === timer,
                      ProcessInfo.processInfo.systemUptime >= firstCheck else { return }
                guard let primary = self.players.first(where: \.isPlaying) else { self.stopPlayback(); return }
                if let end = self.playbackEndTime, primary.currentTime >= end { self.stopPlayback() }
            }
        }
        playbackTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stopPlayback() {
        players.forEach { $0.stop() }
        players.removeAll()
        playbackTimer?.invalidate()
        playbackTimer = nil
        playbackEndTime = nil
        playingSegmentID = nil
        playing = false
    }

    private func loadPreferences() {
        if let data = try? Data(contentsOf: preferencesURL) {
            do { preferences = try JSONDecoder().decode(MeetingPreferences.self, from: data) }
            catch {
                try? data.write(to: preferencesURL.deletingLastPathComponent().appendingPathComponent("preferences-backup-\(UUID().uuidString).json"), options: .withoutOverwriting)
                errorMessage = "模板设置读取失败，已保留原文件副本。"
            }
        }
        if preferences.lastUsedHints == nil,
           let recent = meetings.first(where: { $0.status != "draft" && !$0.chunks.isEmpty }) {
            var hints = recent.hints
            if !hints.vocabulary.isEmpty || !hints.context.isEmpty {
                let template = TermTemplate(name: tr("上次会议", "Last meeting"), vocabulary: hints.vocabulary, context: hints.context)
                preferences.templates.append(template)
                hints.templateID = template.id
            }
            preferences.lastMeetingID = recent.id
            preferences.lastUsedHints = hints
            persistPreferences()
        }
    }

    private func persistPreferences() {
        do {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(preferences).write(to: preferencesURL, options: .atomic)
        } catch { errorMessage = "无法保存术语模板：\(error.localizedDescription)" }
    }

    private func rememberHints(_ meeting: Meeting) {
        preferences.lastMeetingID = meeting.id
        preferences.lastUsedHints = meeting.hints
        persistPreferences()
    }

    private func rememberEditedHints() {
        if let selected, preferences.lastMeetingID == selected.id { rememberHints(selected) }
    }

    func applyTemplate(_ id: String) {
        vocabularyDraft = ""
        vocabularyEdit = nil
        if id.isEmpty { updateHints { $0.templateID = nil }; return }
        guard let template = preferences.templates.first(where: { $0.id == id }) else { return }
        updateHints {
            $0.templateID = template.id; $0.vocabulary = template.vocabulary; $0.recognitionContext = template.context
        }
    }

    func saveCurrentAsTemplate(name: String) {
        commitVocabularyDraft()
        guard let meeting = selected else { return }
        let base = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        guard !base.isEmpty else { return }
        var name = base, number = 2
        while preferences.templates.contains(where: { $0.name == name }) { name = "\(base)（\(number)）"; number += 1 }
        let template = TermTemplate(name: name, vocabulary: meeting.vocabulary ?? "", context: meeting.recognitionContext ?? "")
        preferences.templates.append(template)
        updateSelected { $0.templateID = template.id }
        persistPreferences(); rememberEditedHints()
    }

    func updateCurrentTemplate() {
        commitVocabularyDraft()
        guard let meeting = selected, let id = meeting.templateID,
              let index = preferences.templates.firstIndex(where: { $0.id == id }) else { return }
        preferences.templates[index].vocabulary = meeting.vocabulary ?? ""
        preferences.templates[index].context = meeting.recognitionContext ?? ""
        persistPreferences(); rememberEditedHints()
    }

    private func makeRun(_ meeting: Meeting) -> RefinementRun {
        var run = RefinementRun()
        run.language = meeting.language
        run.vocabulary = meeting.vocabulary ?? ""
        run.context = meeting.recognitionContext ?? ""
        return run
    }

    var canRequestRefinement: Bool {
        guard !starting, !stopping, !shuttingDown, !migrating, !switchingModel, !libraryUnavailable, !diagnostics.running,
              let meeting = selected, meeting.id != recordingID else { return false }
        return meeting.status != "draft" && meeting.duration > 0
    }

    var canRestartRefinement: Bool {
        canRequestRefinement && selected?.refinement?.isActive == false
    }

    func requestRefinement() {
        guard canRequestRefinement else { return }
        guard modelManager.available else { showSetup = true; return }
        if selected?.refinement?.state == "complete" { restartRefinement(); return }
        guard selected?.refinement?.isActive != true else { return }
        commitVocabularyDraft()
        guard let index = meetings.firstIndex(where: { $0.id == selectedID }) else { return }
        var candidate = meetings[index]
        if candidate.refinement == nil { candidate.refinement = makeRun(candidate) }
        else if ["failed", "paused"].contains(candidate.refinement?.state ?? "") {
            // Resume keeps the original hint snapshot, so completed and
            // remaining ranges belong to the same recognition run.
            let resumeState = candidate.refinement?.chunks.isEmpty == true ? "waiting" : "queued"
            candidate.refinement?.state = resumeState
            candidate.refinement?.error = nil
        } else { return }
        guard persist(candidate) else { return }
        meetings[index] = candidate
        hintsEditedAfterOriginal.remove(candidate.id)
        errorMessage = nil
        if !candidate.outstanding.isEmpty { retrySelected() }
        kickRefinements()
    }

    func restartRefinement() {
        guard canRestartRefinement else { return }
        guard modelManager.available else { showSetup = true; return }
        commitVocabularyDraft()
        guard let index = meetings.firstIndex(where: { $0.id == selectedID }), let previous = meetings[index].refinement else { return }
        var candidate = meetings[index]
        var history = candidate.refinementHistory ?? []
        if !history.contains(where: { $0.id == previous.id }) { history.append(previous) }
        candidate.refinementHistory = history
        candidate.refinement = makeRun(candidate) // Current language, terms and background; new run identity.
        // One atomic manifest replacement preserves the previous run before
        // any new job is queued. A failed save leaves the old run selected.
        guard persist(candidate) else { return }
        meetings[index] = candidate
        hintsEditedAfterOriginal.remove(candidate.id)
        errorMessage = nil
        transcriptVersion = candidate.preferredTranscriptVersion
        if !candidate.outstanding.isEmpty { retrySelected() }
        kickRefinements()
    }

    func stopRefinement() {
        guard let id = selectedID, let index = meetings.firstIndex(where: { $0.id == id }),
              let run = meetings[index].refinement, run.isActive else { return }
        // Persist an explicit user stop, distinct from an interrupted app exit.
        // Do not cancel live transcription or work belonging to other meetings.
        meetings[index].refinement?.state = "paused"
        meetings[index].refinement?.error = nil
        planningTasks[id]?.cancel()
        engine.cancelRefinement(meetingID: id, runID: run.id, interruptActive: true)
        persist(meetings[index])
    }

    private func resumePendingWork() {
        guard !shuttingDown, !switchingModel, !libraryUnavailable, modelManager.available else { return }
        var originalJobs: [TranscriptionJob] = []
        for index in meetings.indices {
            let meeting = meetings[index]
            guard !["draft", "starting", "recording"].contains(meeting.status) else { continue }
            if meeting.refinement == nil && meeting.autoRefineRequested == true {
                meetings[index].refinement = makeRun(meeting)
                persist(meetings[index])
            }
            guard meeting.isImported || meetings[index].refinement != nil else { continue }
            if !meeting.outstanding.isEmpty && meetings[index].refinement?.state != "failed" {
                originalJobs += meeting.outstanding.map { TranscriptionJob(meetingID: meeting.id, chunk: $0, language: meeting.language,
                    vocabulary: meeting.vocabulary ?? "", context: meeting.recognitionContext ?? "") }
            }
        }
        if !originalJobs.isEmpty { engine.enqueue(originalJobs); engine.start() }
        kickRefinements()
    }

    private func kickRefinements() {
        guard !shuttingDown, !switchingModel, !recording, !starting, !stopping, modelManager.available else { return }
        for meeting in meetings {
            guard meeting.outstanding.isEmpty, let run = meeting.refinement else { continue }
            if run.state == "waiting", planningTasks[meeting.id] == nil { planRefinement(meetingID: meeting.id, runID: run.id) }
            else if ["queued", "running"].contains(run.state) { enqueueRefinement(meeting.id) }
        }
    }

    private func planRefinement(meetingID: String, runID: String) {
        guard let index = meetings.firstIndex(where: { $0.id == meetingID }), meetings[index].refinement?.id == runID else { return }
        let meeting = meetings[index]
        let folder = meeting.folder
        // A crash during startup can leave the source union on disk before
        // the backend has created a newly enabled archive.
        let savedSources = meeting.audioSources.filter {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("\($0).wav").path)
        }
        let sources = meeting.takeBoundaries != nil && !savedSources.isEmpty ? savedSources : meeting.audioSources
        do {
            let snapshot = MeetingFiles.snapshot(in: folder)
            if !FileManager.default.fileExists(atPath: snapshot.path) {
                try JSONEncoder().encode(meetings[index].segments).write(to: snapshot, options: .withoutOverwriting)
            }
            let runFolder = MeetingFiles.refinement(in: folder, runID: runID)
            try FileManager.default.createDirectory(at: runFolder, withIntermediateDirectories: true)
        } catch { failRefinement(meetingID, message: error.localizedDescription); return }
        meetings[index].refinement?.state = "planning"
        guard persist(meetings[index]) else { return }
        let attempt = UUID()
        planningAttempts[meetingID] = attempt
        planningTasks[meetingID] = Task { @MainActor [weak self] in
            do {
                let planning = Task.detached(priority: .utility) { try RefinementPlanner.plan(folder: folder, sources: sources) }
                let chunks = try await withTaskCancellationHandler(operation: { try await planning.value }, onCancel: { planning.cancel() })
                try Task.checkCancellation()
                guard let self, let index = self.meetings.firstIndex(where: { $0.id == meetingID }),
                      self.meetings[index].refinement?.id == runID,
                      self.planningAttempts[meetingID] == attempt,
                      self.meetings[index].refinement?.state == "planning" else { return }
                self.planningTasks[meetingID] = nil
                self.planningAttempts[meetingID] = nil
                self.meetings[index].refinement?.chunks = chunks
                self.meetings[index].refinement?.state = chunks.isEmpty ? "complete" : "queued"
                if chunks.isEmpty { self.meetings[index].refinement?.finished = Date() }
                guard self.persist(self.meetings[index]) else { return }
                self.autoExport(self.meetings[index])
                if !self.shuttingDown && !self.recording && !self.starting { self.enqueueRefinement(meetingID) }
            } catch {
                guard let self, self.planningAttempts[meetingID] == attempt else { return }
                self.planningTasks[meetingID] = nil
                self.planningAttempts[meetingID] = nil
                if error is CancellationError {
                    self.kickRefinements()
                    self.organizePendingFolders()
                } else { self.failRefinement(meetingID, message: error.localizedDescription) }
            }
        }
    }

    private func enqueueRefinement(_ meetingID: String) {
        guard !shuttingDown, !recording, !starting, let meeting = meetings.first(where: { $0.id == meetingID }),
              let run = meeting.refinement, ["queued", "running"].contains(run.state), !run.outstanding.isEmpty else { return }
        let jobs = run.outstanding.map { TranscriptionJob(meetingID: meetingID, chunk: $0, language: run.language,
            vocabulary: run.vocabulary, context: run.context, refinementID: run.id) }
        engine.enqueue(jobs)
        engine.start()
    }

    private func rawResult(_ job: TranscriptionJob, text: String, language: String, parts: [TranscriptionPart]) -> [String: Any] {
        ["id": job.chunk.id, "source": job.chunk.source, "start": job.chunk.start,
         "end": job.chunk.end, "text": text, "language": language,
         "parts": parts.map { ["start": $0.start, "end": $0.end, "text": $0.text] }]
    }

    private func resultSegments(_ job: TranscriptionJob, text: String, language: String, parts: [TranscriptionPart],
                                previousSegments: [TranscriptSegment]) -> [TranscriptSegment] {
        let chunk = job.chunk
        let timed = parts.isEmpty ? [TranscriptionPart(start: 0, end: chunk.end - chunk.start, text: text)] : parts
        var isFirst = true
        return timed.enumerated().compactMap { index, part in
            var clean = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            let start = min(chunk.end, max(chunk.start, chunk.start + part.start))
            let end = min(chunk.end, max(start, chunk.start + part.end))
            if isFirst {
                isFirst = false
                let previous = previousSegments.filter { $0.source == chunk.source && $0.start <= start }
                    .max { $0.start < $1.start }
                let range = AudioChunk(id: chunk.id, source: chunk.source, start: start, end: end, path: chunk.path)
                clean = trimOverlap(previous: previous, chunk: range, text: clean).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !clean.isEmpty else { return nil }
            let id = timed.count == 1 ? chunk.id : "\(chunk.id)#\(index)"
            return TranscriptSegment(id: id, source: chunk.source, start: start, end: end, text: clean, language: language)
        }
    }

    private func acceptRefinement(_ job: TranscriptionJob, text: String, language: String, parts: [TranscriptionPart]) {
        guard let index = meetings.firstIndex(where: { $0.id == job.meetingID }),
              var run = meetings[index].refinement, run.id == job.refinementID,
              ["queued", "running"].contains(run.state), !run.completedIDs.contains(job.chunk.id) else { return }
        do {
            let folder = MeetingFiles.refinement(in: meetings[index].folder, runID: run.id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: rawResult(job, text: text, language: language, parts: parts), options: [.prettyPrinted, .sortedKeys])
                .write(to: folder.appendingPathComponent("\(job.chunk.id).result.json"), options: .atomic)
        } catch { failRefinement(job.meetingID, message: error.localizedDescription); return }
        run.segments.append(contentsOf: resultSegments(job, text: text, language: language, parts: parts,
                                                      previousSegments: run.segments))
        run.completedIDs.append(job.chunk.id)
        if run.outstanding.isEmpty { run.state = "complete"; run.finished = Date() }
        meetings[index].refinement = run
        meetings[index].peakMemoryGB = max(meetings[index].peakMemoryGB ?? 0, engine.peakGB)
        guard persist(meetings[index]) else { failRefinement(job.meetingID, message: "保存二次识别进度失败"); return }
        autoExport(meetings[index])
        if run.state == "complete" {
            onTranscriptReady?()
            if selectedID == job.meetingID { transcriptVersion = "refined" }
        }
    }

    private func failRefinement(_ id: String, message: String) {
        guard let index = meetings.firstIndex(where: { $0.id == id }), let run = meetings[index].refinement, run.isActive else { return }
        meetings[index].refinement?.state = "failed"
        meetings[index].refinement?.error = message
        if selectedID == id { transcriptVersion = meetings[index].preferredTranscriptVersion }
        engine.cancelRefinement(meetingID: id, runID: run.id)
        persist(meetings[index])
        errorMessage = "二次识别已停止，原稿和录音已保留：\(message)"
    }

    func cancelStarting() {
        guard starting else { return }
        startTask?.cancel()
        capture.cancelPendingStart()
    }

    func setVocabularyDraft(_ value: String) {
        vocabularyDraft = value
        guard let last = value.rangeOfCharacter(from: Vocabulary.separators, options: .backwards) else { return }
        appendVocabulary(String(value[..<last.upperBound]))
        vocabularyDraft = String(value[last.upperBound...])
    }

    func commitVocabularyDraft() {
        guard !vocabularyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { vocabularyDraft = ""; return }
        let value = vocabularyDraft; vocabularyDraft = ""
        appendVocabulary(value)
    }

    private func appendVocabulary(_ input: String) {
        guard selected != nil else { return }
        let result = Vocabulary.adding(input, to: Vocabulary.terms(selected?.vocabulary ?? ""))
        updateVocabulary(result.terms.joined(separator: ", "))
        vocabularyEdit = .added(result)
    }

    private enum VocabularyEdit {
        case added(VocabularyUpdate), removed(String)
    }

    var vocabularyFeedback: String {
        switch vocabularyEdit {
        case .added(let update):
            var messages: [String] = []
            if update.added > 0 { messages.append(tr("已添加 ", "Added ") + String(update.added) + tr(" 个术语", " term(s)")) }
            if update.duplicates > 0 { messages.append(tr("重复术语已跳过", "Duplicate terms skipped")) }
            if update.rejected > 0 { messages.append(tr("超出限制：最多40个术语，每个80字，总计2000字", "Limit reached: 40 terms, 80 characters per term, 2,000 total")) }
            return messages.joined(separator: " · ")
        case .removed(let term): return tr("已删除术语：", "Removed term: ") + term
        case nil: return ""
        }
    }

    func removeVocabularyTerm(_ term: String) {
        updateVocabulary(Vocabulary.terms(selected?.vocabulary ?? "").filter { $0 != term }.joined(separator: ", "))
        vocabularyEdit = .removed(term)
    }

    var canSwitchModel: Bool {
        canStart && !modelManager.busy && planningTasks.isEmpty &&
        (engine.pendingCount == 0 || !engine.hasRunningProcess)
    }

    func switchModel(to variant: ModelVariant) async {
        guard canSwitchModel, variant != AppPaths.modelVariant, AppPaths.installedModel(variant) != nil else { return }
        switchingModel = true
        defer { switchingModel = false }
        engine.unload()
        for _ in 0..<100 where engine.hasRunningProcess {
            do { try await Task.sleep(nanoseconds: 100_000_000) }
            catch { return }
        }
        guard !shuttingDown else { return }
        guard !engine.hasRunningProcess else {
            errorMessage = tr("模型仍在退出，请稍后重试。", "The model is still unloading. Try again in a moment.")
            return
        }
        guard AppSettings.shared.update({ $0.modelVariant = variant }) else {
            errorMessage = AppSettings.shared.error
            return
        }
        modelManager.refresh()
        switchingModel = false
        resumePendingWork()
        if engine.pendingCount > 0 { engine.start() }
    }

    var canMigrate: Bool {
        !recording && !starting && !stopping && !shuttingDown && !migrating && !switchingModel && !importingAudio && !diagnostics.running && !modelManager.busy && engine.pendingCount == 0 && planningTasks.isEmpty
    }

    private enum MigrationStatus {
        case copying, complete, failed(String)
    }

    var migrationMessage: String? {
        switch migrationStatus {
        case .copying: return tr("正在复制并校验文件…", "Copying and verifying files…")
        case .complete: return tr("已切换到新位置。原文件仍保留，可确认后自行清理。", "Location updated. Original files are retained for you to review and remove if desired.")
        case .failed(let error): return tr("迁移失败：", "Migration failed: ") + error
        case nil: return nil
        }
    }

    func chooseStorageLocation(models: Bool) {
        guard canMigrate else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = tr("选择位置", "Choose location")
        panel.message = models ? tr("将在所选位置创建 LucidRec Models 文件夹。", "A LucidRec Models folder will be created here.") : tr("将在所选位置创建 LucidRec Recordings 文件夹，并复制和校验现有会议。原目录保留。", "Your meetings will be copied and verified in a LucidRec Recordings folder. The original folder is retained.")
        if panel.runModal() == .OK, let parent = panel.url {
            Task { await self.migrateStorage(to: parent.appendingPathComponent(models ? "LucidRec Models" : "LucidRec Recordings"), models: models) }
        }
    }

    func migrateStorage(to destination: URL, models: Bool) async {
        guard canMigrate else { return }
        migrating = true; migrationStatus = .copying
        commitVocabularyDraft(); stopPlayback()
        let source = AppPaths.recordings
        let modelSources = models
            ? ModelVariant.allCases.compactMap { AppPaths.installedModel($0) } + (AppPaths.installedAligner().map { [$0] } ?? [])
            : []
        let operation = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            do {
                if models {
                    self.engine.unload()
                    for _ in 0..<100 where self.engine.hasRunningProcess { try await Task.sleep(nanoseconds: 100_000_000) }
                    guard !self.engine.hasRunningProcess else { throw NSError(domain: "LocalVerbatim.Storage", code: 2, userInfo: [NSLocalizedDescriptionKey: tr("请等待模型停止后重试。", "Wait for the model to stop, then try again.")]) }
                }
                if models {
                    try await Task.detached(priority: .utility) {
                        try StorageMigration.copyModels(modelSources, to: destination)
                    }.value
                } else {
                    guard FileManager.default.fileExists(atPath: source.path) else { throw CocoaError(.fileNoSuchFile) }
                    try await Task.detached(priority: .utility) { try StorageMigration.copyVerified(from: source, to: destination) }.value
                }
                let saved = AppSettings.shared.update { options in
                    if models { options.modelCachePath = destination.path }
                    else { options.recordingsPath = destination.path }
                }
                guard saved else { throw NSError(domain: "LocalVerbatim.Storage", code: 4, userInfo: [NSLocalizedDescriptionKey: AppSettings.shared.error ?? "Cannot save settings"]) }
                if !models {
                    for index in self.meetings.indices {
                        MeetingFiles.rebase(&self.meetings[index])
                        self.persist(self.meetings[index])
                    }
                }
                self.modelManager.refresh()
                self.migrationStatus = .complete
            } catch { self.migrationStatus = .failed(error.localizedDescription) }
            self.migrating = false
        }
        migrationTask = operation
        await operation.value
        migrationTask = nil
    }

    func shutdown() async {
        shuttingDown = true
        folderRenameTask?.cancel()
        cancelStarting()
        cancelAudioImport()
        await importTask?.value
        modelManager.pause()
        commitVocabularyDraft()
        await diagnostics.cancel()
        await migrationTask?.value
        if let startTask { await startTask.value }
        await stopRecording()
        engine.terminate()
        stopPlayback()
    }

    private static func captureMessage(_ message: String) -> String {
        if message.contains("TCC") || message.localizedCaseInsensitiveContains("user declined") {
            return "系统音频权限尚未生效。请在“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”中允许澄录（LucidRec）。重新编译后，可能需要移除旧条目，用“+”重新选择当前应用并重新打开。"
        }
        return message
    }
}
