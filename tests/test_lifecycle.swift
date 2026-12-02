// Compile the production MeetingStore, Models and Recovery with controlled
// capture/ASR doubles. These tests never open an audio device or load a model.
import Foundation
import Combine
import Darwin
import UniformTypeIdentifiers

struct AudioChunk: Codable, Sendable, Identifiable {
    let id: String
    let source: String
    let start: Double
    let end: Double
    let path: String
}

struct TranscriptionJob {
    let meetingID: String
    let chunk: AudioChunk
    let language: String
    var vocabulary: String = ""
    var context: String = ""
    var refinementID: String?
    var isRefinement: Bool { refinementID != nil }
    var identity: String { "\(meetingID)/\(refinementID ?? "live")/\(chunk.id)" }
}

@MainActor
final class TestGate {
    var open = true
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !open else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        open = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

enum AudioImport {
    static let allowedContentTypes: [UTType] = [.wav, .mpeg4Movie]
    static let unsupportedMessage = "Choose a supported audio or video file."
    static func isSupported(_ url: URL) -> Bool {
        url.isFileURL && ["wav", "mp4", "mov"].contains(url.pathExtension.lowercased())
    }

    static func prepare(from url: URL, in folder: URL) async throws -> (duration: Double, chunks: [AudioChunk]) {
        try Task.checkCancellation()
        let audio = try Data(contentsOf: url)
        try audio.write(to: folder.appendingPathComponent("imported.wav"))
        let chunks = MeetingFiles.chunks(in: folder)
        try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
        let path = chunks.appendingPathComponent("imported-0.wav")
        try audio.write(to: path)
        return (1, [AudioChunk(id: "imported-0", source: "imported", start: 0, end: 1, path: path.path)])
    }
}

private enum MockFailure: Error { case captureStart }

@MainActor
final class AudioCapture: ObservableObject {
    @Published var error: String?
    @Published var isRecording = false
    let startGate = TestGate()
    let stopGate = TestGate()
    var failStartBeforeCreatingArchive = false
    var failStartAfterCreatingArchive = false
    var failResumeBeforeLiveAudio = false
    var startCalls = 0
    var stopCalls = 0
    var archiveStopTail = false
    var drained = false
    var directories: [URL] = []
    private var stopping = false
    private var callback: ((AudioChunk) -> Void)?
    private var directory: URL?
    private var sources: CaptureSourceMode = .both
    private var baseFrame: Int64 = 0

    func start(directory: URL, microphoneID: String = "", sources: CaptureSourceMode = .both,
               includeOwnAudio: Bool = false, resumeAtFrame: Int64? = nil,
               onChunk: @escaping (AudioChunk) -> Void) async throws {
        startCalls += 1
        directories.append(directory)
        self.directory = directory
        self.sources = sources
        baseFrame = resumeAtFrame ?? 0
        callback = onChunk
        drained = false
        if failStartBeforeCreatingArchive { throw MockFailure.captureStart }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var snapshots: [(URL, Data?)] = []
        for source in sources.sources {
            let url = directory.appendingPathComponent("\(source).wav")
            let original = resumeAtFrame == nil ? nil : try existingArchive(at: url)
            snapshots.append((url, original))
            let pcm = alignedPCM(original, to: baseFrame)
            try fixtureWave(samples: pcm).write(to: url, options: original == nil ? .withoutOverwriting : .atomic)
        }
        await startGate.wait()
        if resumeAtFrame != nil && failResumeBeforeLiveAudio {
            for (url, original) in snapshots {
                if let original { try original.write(to: url, options: .atomic) }
                else { try FileManager.default.removeItem(at: url) }
            }
            throw MockFailure.captureStart
        }
        for (url, original) in snapshots {
            var pcm = alignedPCM(original, to: baseFrame)
            pcm.append(Data(repeating: UInt8(startCalls), count: 32_000))
            try fixtureWave(samples: pcm).write(to: url, options: .atomic)
        }
        if failStartAfterCreatingArchive { throw MockFailure.captureStart }
        isRecording = true
    }

    private func existingArchive(at url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    private func alignedPCM(_ archive: Data?, to frame: Int64) -> Data {
        var pcm = archive.map { Data($0.dropFirst(44)) } ?? Data()
        let gap = Int(frame) * 2 - pcm.count
        if gap > 0 { pcm.append(Data(repeating: 0, count: gap)) }
        return pcm
    }

    func cancelPendingStart() {}

    func stop() async {
        stopCalls += 1
        // Match the real capture layer: a concurrent second stop returns early.
        guard !stopping else { return }
        stopping = true
        await stopGate.wait()
        if let directory, let source = sources.sources.first {
            let archive = directory.appendingPathComponent("\(source).wav")
            let tailFrame = archiveStopTail ? Int64((try! Data(contentsOf: archive).count - 44) / 2) : baseFrame
            let marker = archiveStopTail ? 7 : UInt8(startCalls)
            try! emitChunk(source: source, frame: tailFrame, marker: marker, appendToArchive: archiveStopTail)
            if baseFrame > 0 {
                let urls = CaptureSourceMode.both.sources.map { directory.appendingPathComponent("\($0).wav") }
                let archives = urls.compactMap { url in (try! existingArchive(at: url)).map { (url, $0) } }
                let finalFrame = Int64((archives.map { $0.1.count }.max()! - 44) / 2)
                for (url, data) in archives where data.count < Int(finalFrame) * 2 + 44 {
                    try! fixtureWave(samples: alignedPCM(data, to: finalFrame)).write(to: url, options: .atomic)
                }
            }
        }
        drained = true
        isRecording = false
        stopping = false
    }

    func emitChunk(source: String, index: Int, marker: UInt8, appendToArchive: Bool = true) throws {
        try emitChunk(source: source, frame: Int64(index) * 16_000, marker: marker, appendToArchive: appendToArchive)
    }

    private func emitChunk(source: String, frame: Int64, marker: UInt8, appendToArchive: Bool) throws {
        guard let directory else { throw CheckFailure(description: "Capture has no recording directory") }
        let chunks = MeetingFiles.chunks(in: directory)
        try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
        let id = "\(source)-\(frame)"
        let file = chunks.appendingPathComponent("\(id).wav")
        let wave = fixtureWave(marker: marker)
        try wave.write(to: file, options: .withoutOverwriting)
        if appendToArchive {
            let archive = directory.appendingPathComponent("\(source).wav")
            var samples = Data(try Data(contentsOf: archive).dropFirst(44))
            samples.append(contentsOf: wave.dropFirst(44))
            try fixtureWave(samples: samples).write(to: archive, options: .atomic)
        }
        let start = Double(frame) / 16_000
        callback?(AudioChunk(id: id, source: source, start: start, end: start + 1, path: file.path))
    }
}

@MainActor
final class TranscriptionEngine: ObservableObject {
    @Published var pendingCount = 0
    var peakGB: Double = 0
    var onResult: ((TranscriptionJob, String, String, [TranscriptionPart]) -> Void)?
    var onError: ((String) -> Void)?
    var onJobStarted: ((TranscriptionJob) -> Void)?
    var onJobFailure: ((TranscriptionJob, String) -> Void)?
    var onFatalError: ((String) -> Void)?
    var starts = 0
    var terminations = 0
    var jobs: [TranscriptionJob] = []
    var refinementsPaused = false
    var hasRunningProcess = false
    var interruptedRuns: [String] = []
    func unload() { hasRunningProcess = false }
    func start() { starts += 1; hasRunningProcess = true }
    func emitFatalError(_ message: String) {
        hasRunningProcess = false
        onFatalError?(message)
        onError?(message)
    }
    func enqueue(_ values: [TranscriptionJob]) {
        for job in values where !jobs.contains(where: { $0.identity == job.identity }) { jobs.append(job) }
        pendingCount = jobs.count
    }
    func terminate() { terminations += 1; hasRunningProcess = false }
    func setRefinementsPaused(_ value: Bool) { refinementsPaused = value }
    func cancelRefinement(meetingID: String, runID: String, interruptActive: Bool = false) {
        if interruptActive { interruptedRuns.append("\(meetingID)/\(runID)") }
        jobs.removeAll { $0.meetingID == meetingID && $0.refinementID == runID }; pendingCount = jobs.count
    }
    func hasPendingWork(for meetingID: String) -> Bool {
        jobs.contains { $0.meetingID == meetingID }
    }
    func cancelMeeting(_ meetingID: String) {
        jobs.removeAll { $0.meetingID == meetingID }; pendingCount = jobs.count
    }
    func complete(_ job: TranscriptionJob, text: String, parts: [TranscriptionPart] = []) {
        jobs.removeAll { $0.identity == job.identity }
        onJobStarted?(job); onResult?(job, text, "", parts); pendingCount = jobs.count
    }
}

struct TranscriptionPart {
    var start: Double
    var end: Double
    var text: String
}

@MainActor
final class AudioDiagnostics: ObservableObject {
    @Published var running = false
    func cancel() async { running = false }
}
@MainActor
final class ModelManager: ObservableObject {
    @Published var available = true
    @Published var busy = false
    var onReady: (() -> Void)?
    func refresh() {}
    func pause() {}
}

private func fixtureWave(marker: UInt8) -> Data {
    fixtureWave(samples: Data(repeating: marker, count: 32_000))
}

private func fixtureWave(samples: Data) -> Data {
    var data = Data()
    func tag(_ string: String) { data.append(contentsOf: string.utf8) }
    func u16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
    func u32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
    tag("RIFF"); u32(UInt32(samples.count + 36)); tag("WAVE"); tag("fmt "); u32(16)
    u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
    tag("data"); u32(UInt32(samples.count))
    data.append(samples)
    return data
}

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

@MainActor
private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(description: message) }
}

@MainActor
private func eventually(_ description: String, _ condition: () -> Bool) async throws {
    for _ in 0..<500 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 2_000_000)
    }
    throw CheckFailure(description: "Timed out: \(description)")
}

@MainActor
private func settle() async throws {
    for _ in 0..<10 { try await Task.sleep(nanoseconds: 2_000_000) }
}

@MainActor
private func manifest(_ meeting: Meeting) throws -> Meeting {
    try JSONDecoder().decode(Meeting.self, from: Data(contentsOf: MeetingFiles.readableMetadata(in: meeting.folder)))
}

@main
struct LifecycleChecks {
    @MainActor
    static func main() async {
        do {
            guard ProcessInfo.processInfo.environment["LOCALVERBATIM_ROOT"] != nil else {
                throw CheckFailure(description: "Use run_lifecycle_tests.sh; an isolated LOCALVERBATIM_ROOT is required")
            }
            switch CommandLine.arguments.dropFirst().first {
            case "quit-during-start": try await quitDuringStart()
            case "quit-during-stop": try await quitDuringStop()
            case "failed-start-preserves-audio": try await failedStartPreservesAudio()
            case "resume-same-meeting": try await resumeSameMeeting()
            case "resume-switches-sources-and-refines": try await resumeSwitchesSourcesAndRefines()
            case "resume-failed-start-rolls-back": try await resumeFailedStartRollsBack()
            case "resume-across-reopen": try await resumeAcrossReopen()
            case "start-new-from-imported": try await startNewFromImported()
            case "single-source-recordings": try await singleSourceRecordings()
            case "multiple-stops-during-start": try await multipleStopsDuringStart()
            case "template-inheritance": try await templateInheritance()
            case "import-refinement": try await importRefinement()
            case "media-import-library": try await mediaImportLibrary()
            case "timed-parts-playback": try await timedPartsAndPlayback()
            case "automatic-refinement": try await automaticRefinement()
            case "refinement-resume": try await refinementResume()
            case "refinement-requires-model": try await refinementRequiresModel()
            case "recording-priority": try await recordingPriority()
            case "memory-cap-keeps-recording": try await memoryCapKeepsRecording()
            case "visible-transcript-cache": try visibleTranscriptCache()
            case "refinement-failure-retry": try await refinementFailureRetry()
            case "refinement-stop-resume": try await refinementStopResume()
            case "refinement-stop-waiting-planning": try await refinementStopWaitingPlanning()
            case "delete-meeting-and-audio": try await deleteMeetingAndAudio()
            case "delete-failure-preserves-meeting": try await deleteFailurePreservesMeeting()
            case "delete-recording-guards": try await deleteRecordingGuards()
            case "tagged-terminology": try await taggedTerminology()
            case "storage-migration": try await storageMigration()
            case "legacy-file-organization": try await legacyFileOrganization()
            case "rename-when-idle": try await renameWhenIdle()
            case "organization-conflicts": try await organizationConflicts()
            case "refinement-rerun-current-hints": try await refinementRerunCurrentHints()
            case "refinement-rerun-paused": try await refinementRerunPaused()
            case "refinement-rerun-save-failure": try await refinementRerunSaveFailure()
            case "dirty-hints-guidance": try await dirtyHintsGuidance()
            case "nested-library": try await nestedLibrary()
            default: throw CheckFailure(description: "Unknown lifecycle scenario")
            }
            print("PASS: \(CommandLine.arguments[1])")
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    private static func dirtyHintsGuidance() async throws {
        let store = MeetingStore()
        store.updateAutoRefine(false)
        store.updateLanguage("Cantonese")
        try check(!store.needsRefinementForUpdatedHints(store.selected!), "An unrecorded draft showed a rerun hint")
        store.preferences.templates.append(TermTemplate(name: "New template", vocabulary: "API", context: "Budget"))
        await store.startRecording()
        await store.stopRecording()
        let original = store.engine.jobs.first!
        try check(original.language == "Cantonese", "Forced Cantonese did not reach the live job")
        store.engine.complete(original, text: "原稿")
        let completed = store.selected!
        try check(completed.status == "complete" && completed.refinement == nil, "Fixture needs an original-only meeting")
        store.updateLanguage("Cantonese")
        store.updateVocabulary("")
        store.updateRecognitionContext("")
        try check(!store.needsRefinementForUpdatedHints(store.selected!), "No-op hint edit marked original as stale")
        store.applyTemplate(store.preferences.templates[0].id)
        try check(store.needsRefinementForUpdatedHints(store.selected!), "Applying changed template hints did not prompt a first refinement")
        store.updateLanguage("English,Cantonese")
        store.requestRefinement()
        try check(!store.hintsEditedAfterOriginal.contains(completed.id), "Requesting a run did not clear the original-only hint")
        try await eventually("multilingual second pass jobs") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        let jobs = store.engine.jobs
        try check(jobs.allSatisfy { $0.language == "English,Cantonese" && $0.vocabulary == "API" && $0.context == "Budget" },
                  "Refinement did not capture multilingual selection and template hints")
        store.updateRecognitionContext("Edited while running")
        try check(!store.needsRefinementForUpdatedHints(store.selected!), "Active run showed rerun guidance")
        store.stopRefinement()
        try check(store.needsRefinementForUpdatedHints(store.selected!), "Paused run did not show that its snapshot differs")
        store.updateRecognitionContext("Budget")
        try check(!store.needsRefinementForUpdatedHints(store.selected!), "Restoring the saved hint snapshot kept the highlight")
        store.requestRefinement()
        try await eventually("resumed multilingual jobs") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        for job in store.engine.jobs { store.engine.complete(job, text: "二次稿") }
        store.updateVocabulary("API, New term")
        try check(store.needsRefinementForUpdatedHints(store.selected!), "Completed second pass did not show changed terms")
        store.restartRefinement()
        try check(!store.needsRefinementForUpdatedHints(store.selected!) && store.selected?.refinementHistory?.count == 1,
                  "Rerun did not clear the highlight and preserve the earlier pass")
        await store.shutdown()
    }

    @MainActor
    private static func nestedLibrary() async throws {
        let fm = FileManager.default
        let root = AppPaths.recordings
        let trash = AppPaths.dataRoot.appendingPathComponent("TestTrash", isDirectory: true)
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        let store = MeetingStore(trashMeetingFolder: { folder in
            try fm.moveItem(at: folder, to: trash.appendingPathComponent(folder.lastPathComponent))
        })
        let flatID = store.selected!.id
        try check(store.createFolder(name: "/:?") == nil, "Invalid name accepted")
        try check(store.createFolder(name: "Projects") == "Projects", "Root folder creation failed")
        try check(store.createFolder(name: "Projects") == nil, "Duplicate folder creation succeeded")
        try check(store.createFolder(name: "Target") == "Target", "Move destination creation failed")
        try check(store.createFolder(name: "Escape", parentPath: "../") == nil, "Folder creation escaped the library")

        let levels = (1...14).map { "Level \($0)" }
        let nesting = levels.joined(separator: "/")
        var deep = "Projects"
        for level in levels {
            let newPath = store.createFolder(name: level, parentPath: deep)
            deep += "/" + level
            try check(newPath == deep, "Creating depth \(deep) failed")
        }
        try check(!store.moveFolder("Projects", toParent: "Projects"), "Self move accepted")
        try check(!store.moveFolder("Projects", toParent: deep), "Cycle accepted")
        try check(store.renameFolder(at: "Projects", to: "Target") == nil, "Folder rename overwrote a sibling")

        store.newMeeting(inFolder: deep)
        let id = store.selected!.id
        try check(id != flatID && store.selected?.folderPath == deep, "Existing flat draft prevented creating a nested draft")
        store.newMeeting(inFolder: deep)
        try check(store.selected?.id == id, "New Meeting did not reuse the draft in the requested folder")
        await store.startRecording()
        try check(!store.moveMeeting(id, toFolder: "Target") && !store.canModifyFolder("Projects"), "Recording paths could be moved")
        await store.stopRecording()
        try check(!store.canMoveMeeting(id) && !store.canModifyFolder("Projects"), "Pending original transcription paths could be moved")
        store.engine.complete(store.engine.jobs.first!, text: "Original")
        try await eventually("nested planning and pending refinement") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        try check(!store.canModifyFolder("Projects") && store.canModifyFolder("Target"), "Subtree busy check was incorrect")
        store.deleteFolder("Projects")
        try check(store.meetings.contains { $0.id == id }, "Folder trash moved files used by a queued engine job")
        for job in store.engine.jobs { store.engine.complete(job, text: "First pass") }
        store.updateLanguage("Cantonese")
        store.restartRefinement()
        try await eventually("nested rerun") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        for job in store.engine.jobs { store.engine.complete(job, text: "Second pass") }
        let recorded = store.selected!
        let originalAudio = try Data(contentsOf: recorded.folder.appendingPathComponent("microphone.wav"))
        let originalText = try Data(contentsOf: MeetingFiles.transcript(in: recorded.folder, format: "txt"))

        try check(store.renameFolder(at: "Projects", to: "Archive") == "Archive", "Could not rename populated folder")
        try check(store.selected?.folderPath == "Archive/" + nesting, "Rename did not update nested meeting")
        try check(store.moveFolder("Archive", toParent: "Target"), "Could not move populated folder")
        let movedParent = "Target/Archive/" + nesting
        try check(store.selected?.folderPath == movedParent && store.folders.contains(movedParent), "Folder move did not update deep paths")
        try check(store.moveMeeting(id, toFolder: nil) && store.selected?.folderPath == nil, "Nested meeting could not move to root")

        let occupied = root.appendingPathComponent(movedParent).appendingPathComponent(recorded.folder.lastPathComponent)
        try fm.createDirectory(at: occupied, withIntermediateDirectories: false)
        let sentinel = Data("existing directory".utf8)
        try sentinel.write(to: occupied.appendingPathComponent("marker"))
        try check(store.moveMeeting(id, toFolder: movedParent), "Meeting move collision did not fall back to full ID")
        let moved = store.selected!
        try check(moved.folder.lastPathComponent == MeetingFiles.directoryName(for: moved, fullID: true), "Collision did not use the full ID")
        let retained = try Data(contentsOf: occupied.appendingPathComponent("marker"))
        try check(retained == sentinel, "Move overwrote the existing folder")
        let saved = try manifest(moved)
        try check(saved.folderPath == movedParent && saved.chunks.allSatisfy { $0.path.hasPrefix(moved.folder.path + "/") },
                  "Manifest did not rebase live chunks")
        let runs = [saved.refinement!] + (saved.refinementHistory ?? [])
        try check(runs.count == 2 && runs.allSatisfy { !$0.chunks.isEmpty && $0.chunks.allSatisfy { $0.path.hasPrefix(moved.folder.path + "/") } },
                  "Move did not rebase both current and historical refinement paths")

        // Simulate an external Finder move with stale metadata and an empty folder.
        try fm.moveItem(at: root.appendingPathComponent("Target/Archive"), to: root.appendingPathComponent("External"))
        let outside = AppPaths.dataRoot.appendingPathComponent("Outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appendingPathComponent("External/Link"), withDestinationURL: outside)
        try fm.createDirectory(at: root.appendingPathComponent("External/.Hidden"), withIntermediateDirectories: true)
        store.reloadLibrary()
        let reloaded = store.selected!
        let reloadedParent = "External/" + nesting
        try check(reloaded.id == id && reloaded.folderPath == reloadedParent, "Reload trusted stale manifest paths")
        try check(store.folders.contains("Target") && store.meetings.contains { $0.id == flatID && $0.folderPath == nil }, "Reload lost an empty folder or a legacy flat draft")
        try check(!store.folders.contains("External/Link") && !store.folders.contains("External/.Hidden") &&
                  !store.folders.contains { $0.hasSuffix("/Transcripts") }, "Reload followed a symlink, hidden folder or meeting subdirectory")
        let reloadedAudio = try Data(contentsOf: reloaded.folder.appendingPathComponent("microphone.wav"))
        let reloadedTranscript = try Data(contentsOf: MeetingFiles.transcript(in: reloaded.folder, format: "txt"))
        try check(reloadedAudio == originalAudio && reloadedTranscript == originalText, "Moves or reload changed the audio or original text")
        try check(reloaded.recordingStartedAt != nil, "Recording start time was not preserved in the nested manifest")
        try check(!fm.fileExists(atPath: moved.folder.path), "Reload recreated the stale directory")

        store.deleteFolder("External")
        try check(store.selected?.id == flatID && !store.folders.contains(reloadedParent), "Folder trash did not update rows and selection")
        let trashedAudio = trash.appendingPathComponent(reloadedParent).appendingPathComponent(reloaded.folder.lastPathComponent)
            .appendingPathComponent("microphone.wav")
        let recoveredFromTrash = try Data(contentsOf: trashedAudio)
        try check(recoveredFromTrash == originalAudio, "Trash did not retain nested audio")
        try fm.moveItem(at: trash.appendingPathComponent("External"), to: root.appendingPathComponent("Restored"))
        store.reloadLibrary()
        let restored = store.meetings.first { $0.id == id }!
        try check(restored.folderPath == "Restored/" + nesting && restored.refinementHistory?.count == 1, "Restored folder lost its history")
        store.deleteMeeting(id)
        try check(!store.meetings.contains { $0.id == id } && !fm.fileExists(atPath: restored.folder.path), "Nested meeting deletion failed")
        await store.shutdown()
    }

    @MainActor
    private static func mediaImportLibrary() async throws {
        let store = MeetingStore()
        let parent = store.createFolder(name: "Projects")!
        let nested = store.createFolder(name: "2026", parentPath: parent)!
        let first = AppPaths.dataRoot.appendingPathComponent("Name.wav")
        let second = AppPaths.dataRoot.appendingPathComponent("Name.mp4")
        let third = AppPaths.dataRoot.appendingPathComponent("Name.mov")
        for url in [first, second, third] { try fixtureWave(marker: 2).write(to: url) }
        let unsupported = AppPaths.dataRoot.appendingPathComponent("Name.txt")
        try check(!store.importMediaFiles([unsupported]), "An unsupported drop was accepted")
        try check(store.errorMessage == AudioImport.unsupportedMessage, "The unsupported drop had no explanation")

        await store.importAudio(from: first)
        try check(store.selected?.title == "Name" && store.selected?.folderPath == nil, "Root import lost its title or destination")
        try check(store.uniqueTitle("  name  ", inFolder: nil) == "name (2)", "Title comparison must trim whitespace and ignore case")
        try check(store.uniqueTitle("  ", inFolder: nil) == tr("导入媒体", "Imported media"), "Empty basenames need a fallback")

        try check(store.importMediaFiles([first, unsupported, second], intoFolder: nested), "The supported batch was rejected")
        try check(store.importMediaFiles([third], intoFolder: nested), "The second drop was lost while the queue was active")
        try await eventually("all queued media imports") { !store.importingAudio }
        let imported = store.meetings.filter { $0.folderPath == nested && $0.isImported }
        try check(Set(imported.map(\.title)) == ["Name", "Name (2)", "Name (3)"], "Folder imports did not disambiguate in order")
        for (title, url) in zip(["Name", "Name (2)", "Name (3)"], [first, second, third]) {
            let meeting = imported.first { $0.title == title }!
            let manifest = try manifest(meeting)
            let entries = try FileManager.default.contentsOfDirectory(atPath: meeting.folder.path)
            try check(manifest.folderPath == nested && manifest.importedAudioFilename == url.lastPathComponent,
                      "Import destination or source filename was lost")
            try check(entries.contains("imported.wav") && !entries.contains(where: { $0.hasPrefix("original.") }),
                      "The meeting stored an original media file")
        }
        store.reloadLibrary()
        try check(store.meetings.filter { $0.folderPath == nested && $0.isImported }.count == 3, "Nested imports did not survive reload")
        await store.shutdown()
    }

    @MainActor
    private static func timedPartsAndPlayback() async throws {
        let store = MeetingStore()
        let file = AppPaths.dataRoot.appendingPathComponent("Silent.wav")
        let wave = fixtureWave(marker: 0)
        try wave.write(to: file)
        await store.importAudio(from: file)
        let original = store.engine.jobs[0]
        let liveParts = [TranscriptionPart(start: -1, end: 0.1, text: "First."),
                         TranscriptionPart(start: 0.2, end: 0.3, text: "  "),
                         TranscriptionPart(start: 0.5, end: 2, text: "Second.")]
        store.engine.complete(original, text: "First. Second.", parts: liveParts)
        try await eventually("imported second pass") { !store.engine.jobs.isEmpty }
        let refined = store.engine.jobs[0]
        store.engine.complete(refined, text: "Refined.", parts: [TranscriptionPart(start: 0.1, end: 0.2, text: "Refined.")])
        let meeting = store.selected!
        try check(meeting.segments.map(\.id) == ["\(original.chunk.id)#0", "\(original.chunk.id)#2"], "Split IDs changed")
        try check(meeting.segments.map(\.start) == [0, 0.5] && meeting.segments.map(\.end) == [0.1, 1], "Live offsets were not clamped")
        try check(meeting.refinement?.segments.first?.id == refined.chunk.id && meeting.refinement?.segments.first?.start == 0.1,
                  "Single refinement part did not keep its chunk ID and timestamp")
        try check(meeting.completedIDs == [original.chunk.id] && meeting.refinement?.completedIDs == [refined.chunk.id], "Chunk checkpoints changed")
        let originalResult = MeetingFiles.results(in: meeting.folder).appendingPathComponent("\(original.chunk.id).result.json")
        let refinedResult = MeetingFiles.refinement(in: meeting.folder, runID: refined.refinementID!).appendingPathComponent("\(refined.chunk.id).result.json")
        for (url, count) in [(originalResult, 3), (refinedResult, 1)] {
            let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            try check((raw?["parts"] as? [[String: Any]])?.count == count, "Raw timed parts were not saved")
        }
        store.engine.complete(original, text: "Duplicate.", parts: liveParts)
        try check(store.selected?.segments.count == 2, "Repeated completion duplicated timed parts")
        let segment = meeting.refinement!.segments[0]
        let before = try StorageMigration.hashes(in: meeting.folder)
        store.togglePlayback(for: segment)
        try check(store.playing && store.playingSegmentID == segment.id, "Segment playback failed to start")
        store.togglePlayback(for: segment)
        try check(!store.playing && store.playingSegmentID == nil, "Second click did not stop the segment")
        store.togglePlayback(for: segment)
        try await Task.sleep(nanoseconds: 750_000_000)
        try check(!store.playing && store.playingSegmentID == nil, "Playback continued beyond the segment")
        store.play()
        try check(store.playing && store.playingSegmentID == nil, "Full playback inherited the segment state")
        store.stopPlayback()
        let after = try StorageMigration.hashes(in: meeting.folder)
        try check(before == after, "Playback wrote or modified meeting files")
        await store.shutdown()
    }

    @MainActor
    private static func importRefinement() async throws {
        let store = MeetingStore()
        let file = AppPaths.dataRoot.appendingPathComponent("Sample.wav")
        let original = fixtureWave(marker: 5)
        try original.write(to: file)
        await store.importAudio(from: file)
        let meeting = store.selected!
        precondition(meeting.isImported && meeting.importedAudioFilename == "Sample.wav")
        precondition(meeting.status == "processing" && store.capture.startCalls == 0)
        precondition(meeting.refinement?.state == "waiting")
        let copy = try Data(contentsOf: meeting.folder.appendingPathComponent("imported.wav"))
        let retained = try Data(contentsOf: file)
        precondition(copy == original && retained == original)
        precondition(!FileManager.default.fileExists(atPath: meeting.folder.appendingPathComponent("original.wav").path))
        let imported = store.engine.jobs.first!
        precondition(imported.chunk.source == "imported" && !imported.isRefinement)
        precondition(FileManager.default.fileExists(atPath: imported.chunk.path))
        store.engine.complete(imported, text: "Original text")
        try await eventually("imported second pass") { !store.engine.jobs.isEmpty }
        let refined = store.engine.jobs.first!
        precondition(refined.isRefinement && refined.chunk.source == "imported")
        store.engine.complete(refined, text: "Refined text")
        precondition(store.selected?.segments.first?.text == "Original text")
        precondition(store.selected?.refinement?.segments.first?.text == "Refined text")
        let reopened = MeetingStore()
        precondition(reopened.selected?.isImported == true && reopened.selected?.refinement?.state == "complete")
    }

    @MainActor
    private static func finishInitialPass(_ store: MeetingStore) async throws -> [TranscriptionJob] {
        await store.startRecording(); await store.stopRecording()
        store.engine.complete(store.engine.jobs[0], text: "Original words")
        try await eventually("initial second-pass jobs") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        let jobs = store.engine.jobs
        for job in jobs { store.engine.complete(job, text: "Previous \(job.chunk.source)") }
        return jobs
    }

    @MainActor
    private static func refinementRerunCurrentHints() async throws {
        let store = MeetingStore()
        store.updateVocabulary("First terms"); store.updateRecognitionContext("First context")
        let previousJobs = try await finishInitialPass(store)
        let before = store.selected!, oldRun = before.refinement!
        let originalExport = try Data(contentsOf: MeetingFiles.transcript(in: before.folder, format: "txt"))
        let snapshot = try Data(contentsOf: MeetingFiles.snapshot(in: before.folder))
        let audio = try Data(contentsOf: before.folder.appendingPathComponent("system.wav"))
        store.updateVocabulary("Updated terms"); store.setVocabularyDraft("arxiv")
        store.updateRecognitionContext("Updated context"); store.updateLanguage("Chinese")
        store.requestRefinement() // A completed run must start again, not silently do nothing.
        let newID = store.selected!.refinement!.id
        try check(newID != oldRun.id && store.selected?.refinementHistory?.count == 1, "Rerun did not archive the old run with a new identity")
        try check(store.transcriptVersion == Meeting.historyVersion(oldRun) && store.visibleSegments.map(\.text) == before.ordered(version: "refined").map(\.text), "Previous completed text disappeared during rerun")
        try await eventually("new full pass") { store.engine.jobs.count == 2 }
        try check(store.engine.jobs.allSatisfy { $0.refinementID == newID && $0.vocabulary == "Updated terms, arxiv" && $0.context == "Updated context" && $0.language == "Chinese" }, "Rerun did not capture current settings and pending terminology")
        store.restartRefinement(); store.requestRefinement()
        try check(store.selected?.refinement?.id == newID && store.selected?.refinementHistory?.count == 1, "Repeated clicks duplicated an active pass")
        store.engine.onResult?(previousJobs[0], "stale words", "", [])
        store.engine.onJobFailure?(previousJobs[0], "stale failure")
        try check(store.selected?.refinement?.isActive == true && store.selected?.refinement?.segments.isEmpty == true, "Old callbacks contaminated the replacement run")
        for job in store.engine.jobs { store.engine.complete(job, text: "Current \(job.chunk.source)") }
        try check(store.selected?.refinement?.state == "complete" && store.transcriptVersion == "refined", "Rerun failed to finish/select its new result")
        let after = store.selected!
        try check(after.refinementHistory?[0].segments.map(\.text) == oldRun.segments.map(\.text), "Previous text was overwritten")
        try check(after.refinementHistory?[0].vocabulary == "First terms", "History lost its hint snapshot")
        try check(after.exportText(format: "txt", version: Meeting.historyVersion(oldRun)).contains("Previous system") && !after.exportText(format: "txt", version: Meeting.historyVersion(oldRun)).contains("Current system"), "Historical export used current output")
        let savedOriginal = try Data(contentsOf: MeetingFiles.transcript(in: before.folder, format: "txt"))
        let savedSnapshot = try Data(contentsOf: MeetingFiles.snapshot(in: before.folder))
        let savedAudio = try Data(contentsOf: before.folder.appendingPathComponent("system.wav"))
        try check(savedOriginal == originalExport && savedSnapshot == snapshot && savedAudio == audio, "Rerun modified original text or audio")
        store.updateTitle("Renamed with history")
        try await eventually("history folder rename") { store.selected!.folder != before.folder }
        let renamed = store.selected!
        try check(renamed.refinementHistory![0].chunks.allSatisfy { $0.path.hasPrefix(renamed.folder.path) }, "History paths did not follow a rename")
        await store.migrateStorage(to: AppPaths.dataRoot.appendingPathComponent("migrated"), models: false)
        try check(store.selected!.refinementHistory![0].chunks.allSatisfy { $0.path.hasPrefix(AppPaths.recordings.path) }, "History paths did not follow a storage move")
        await store.shutdown()
        let reopened = MeetingStore(); try await settle()
        try check(reopened.selected?.refinementHistory?.count == 1 && reopened.engine.jobs.isEmpty && reopened.selected?.refinement?.id == newID, "History/relaunch resumed a completed pass or lost versions")
        await reopened.shutdown()
    }

    @MainActor
    private static func refinementRerunPaused() async throws {
        let store = MeetingStore(); store.updateVocabulary("Old hints")
        await store.startRecording(); await store.stopRecording()
        store.engine.complete(store.engine.jobs[0], text: "Original")
        try await eventually("pass ready to pause") { store.engine.jobs.count == 2 }
        store.engine.complete(store.engine.jobs[0], text: "Partial old pass")
        store.stopRefinement()
        let old = store.selected!.refinement!
        store.updateVocabulary("New hints"); store.restartRefinement()
        try await eventually("paused pass restarted from beginning") { store.engine.jobs.count == 2 }
        let newID = store.selected!.refinement!.id
        try check(newID != old.id && store.selected?.refinementHistory?[0].state == "paused", "Restart lost the paused version")
        let failed = store.engine.jobs[0]
        store.engine.onJobFailure?(failed, "quality failure")
        try check(store.selected?.refinement?.state == "failed" && store.transcriptVersion == "original", "Failed pass hid original content")
        store.updateVocabulary("Later draft"); store.requestRefinement()
        try check(store.selected?.refinement?.id == newID && store.engine.jobs.allSatisfy { $0.vocabulary == "New hints" }, "Retry mixed a new hint snapshot into old progress")
        for job in store.engine.jobs { store.engine.complete(job, text: "Finished new pass") }
        store.restartRefinement()
        try await eventually("third pass") { store.engine.jobs.count == 2 }
        let third = store.selected!.refinement!.id
        try check(store.selected?.refinementHistory?.count == 2 && store.visibleSegments.allSatisfy { $0.text == "Finished new pass" }, "Repeated reruns lost earlier versions")
        store.stopRefinement(); await store.shutdown()
        let reopened = MeetingStore(); try await settle()
        try check(reopened.engine.jobs.isEmpty && reopened.selected?.refinement?.id == third && reopened.selected?.refinement?.state == "paused", "Stopped replacement resumed unexpectedly")
        try check(reopened.selected?.refinementHistory?[0].segments.first?.text == "Partial old pass" && reopened.visibleSegments.allSatisfy { $0.text == "Finished new pass" }, "Restart lost partial history or previous readable text")
        await reopened.shutdown()
    }

    @MainActor
    private static func refinementRerunSaveFailure() async throws {
        let store = MeetingStore(); _ = try await finishInitialPass(store)
        let before = store.selected!, file = MeetingFiles.metadata(in: before.folder)
        let backup = file.appendingPathExtension("backup")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        store.restartRefinement()
        try check(store.selected?.refinement?.id == before.refinement?.id && store.selected?.refinementHistory == nil && store.engine.jobs.isEmpty, "Failed manifest save replaced the old run or queued work")
        try check(store.errorMessage != nil, "Failed rerun save was silent")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        await store.shutdown()
    }

    @MainActor
    private static func legacyFileOrganization() async throws {
        let fm = FileManager.default
        var meeting = Meeting()
        meeting.title = "项目 / API: weekly"; meeting.status = "complete"; meeting.notes = "Keep my notes"
        let oldFolder = meeting.folder
        let chunk = AudioChunk(id: "microphone-0", source: "microphone", start: 0, end: 1, path: oldFolder.appendingPathComponent("chunks/microphone-0.wav").path)
        meeting.chunks = [chunk]; meeting.completedIDs = [chunk.id]
        var run = RefinementRun(); run.state = "paused"; run.chunks = [chunk]; run.completedIDs = []
        meeting.refinement = run
        let files: [String: Data] = [
            "microphone.wav": fixtureWave(marker: 1), "system.wav": fixtureWave(marker: 2),
            "chunks/microphone-0.wav": fixtureWave(marker: 3), "microphone-0.result.json": Data("{\"text\":\"raw\"}".utf8),
            "refinement/\(run.id)/part.result.json": Data("second pass raw".utf8),
            "transcript-original.json": Data("original snapshot".utf8), "transcript.txt": Data("original export".utf8),
            "transcript-refined.md": Data("refined export".utf8)]
        for (name, data) in files {
            let url = oldFolder.appendingPathComponent(name)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        try JSONEncoder().encode(meeting).write(to: oldFolder.appendingPathComponent("meeting.json"))
        let store = MeetingStore()
        let moved = store.selected!
        try check(moved.id == meeting.id && moved.folder != oldFolder, "Legacy folder was not organized")
        try check(moved.folder.lastPathComponent.contains("项目 API weekly"), "Unsafe title was not sanitized")
        try check(moved.notes == meeting.notes && moved.refinement?.state == "paused" && store.engine.jobs.isEmpty, "Migration changed notes or resumed a paused pass")
        let destinations = ["microphone.wav", "system.wav", ".localverbatim/chunks/microphone-0.wav", ".localverbatim/results/microphone-0.result.json", ".localverbatim/refinement/\(run.id)/part.result.json", ".localverbatim/transcript-original.json", "Transcripts/original.txt", "Transcripts/refined.md"]
        let sources = ["microphone.wav", "system.wav", "chunks/microphone-0.wav", "microphone-0.result.json", "refinement/\(run.id)/part.result.json", "transcript-original.json", "transcript.txt", "transcript-refined.md"]
        for (source, destination) in zip(sources, destinations) {
            let actual = try Data(contentsOf: moved.folder.appendingPathComponent(destination))
            try check(actual == files[source], "Organization changed bytes in \(source)")
        }
        try check(moved.chunks[0].path == MeetingFiles.chunk("microphone-0.wav", in: moved.folder).path, "Live chunk path not rebased")
        try check(moved.refinement?.chunks[0].path == moved.folder.appendingPathComponent("microphone.wav").path, "Refinement path not rebased")
        await store.shutdown()
        let reopened = MeetingStore()
        try check(reopened.selected?.folder == moved.folder && reopened.meetings.count == 1, "Organization was not idempotent")
        await reopened.shutdown()
    }

    @MainActor
    private static func renameWhenIdle() async throws {
        let store = MeetingStore(); store.updateAutoRefine(false)
        await store.startRecording()
        let before = store.selected!.folder
        let audio = try Data(contentsOf: before.appendingPathComponent("microphone.wav"))
        store.updateTitle("New meeting name")
        try await Task.sleep(nanoseconds: 800_000_000)
        try check(store.selected!.folder == before, "Renamed during recording")
        await store.stopRecording()
        try check(store.selected!.folder == before && store.engine.pendingCount == 1, "Renamed with pending ASR paths")
        store.engine.complete(store.engine.jobs[0], text: "Actual speech")
        try await eventually("idle rename") { store.selected!.folder != before }
        let moved = store.selected!
        let actual = try Data(contentsOf: moved.folder.appendingPathComponent("microphone.wav"))
        try check(actual == audio && moved.folder.lastPathComponent.contains("New meeting name"), "Rename lost audio or title")
        try check(!FileManager.default.fileExists(atPath: before.path), "Rename left an obsolete folder")
        try check(moved.chunks.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "Rename left stale chunk paths")
        await store.shutdown()
    }

    @MainActor
    private static func organizationConflicts() async throws {
        let fm = FileManager.default
        try check(MeetingFiles.safeTitle(" / \\ : .. ") == "Meeting", "Empty sanitized name is invalid")
        try check(MeetingFiles.safeTitle(String(repeating: "会议", count: 100)).utf8.count <= 140, "Long Unicode title exceeds byte limit")
        var meeting = Meeting(); meeting.title = "Same name"
        try fm.createDirectory(at: meeting.folder, withIntermediateDirectories: true)
        let source = meeting.folder
        let sentinel = Data("do not overwrite".utf8)
        for full in [false, true] {
            let occupied = AppPaths.recordings.appendingPathComponent(MeetingFiles.directoryName(for: meeting, fullID: full))
            try fm.createDirectory(at: occupied, withIntermediateDirectories: true)
            try sentinel.write(to: occupied.appendingPathComponent("keep"))
        }
        var refused = false
        do { try MeetingFiles.organize(&meeting) } catch { refused = true }
        try check(refused && fm.fileExists(atPath: source.path), "Conflict overwrote an existing meeting")
        // An interruption after the directory rename and one file move can resume.
        var partial = Meeting(); partial.title = "Interrupted layout"
        MeetingFiles.assignNewFolder(&partial)
        try fm.createDirectory(at: MeetingFiles.chunks(in: partial.folder), withIntermediateDirectories: true)
        try sentinel.write(to: MeetingFiles.chunks(in: partial.folder).appendingPathComponent("part.wav"))
        try JSONEncoder().encode(partial).write(to: partial.folder.appendingPathComponent("meeting.json"))
        try sentinel.write(to: partial.folder.appendingPathComponent("part.result.json"))
        try MeetingFiles.organize(&partial); try MeetingFiles.save(partial); try MeetingFiles.organize(&partial)
        let restored = try Data(contentsOf: MeetingFiles.results(in: partial.folder).appendingPathComponent("part.result.json"))
        try check(restored == sentinel, "Partial migration lost data")
        var other = Meeting(); other.title = partial.title; other.created = partial.created
        MeetingFiles.assignNewFolder(&other)
        try check(other.folder != partial.folder, "Identical meeting names collide")
    }

    @MainActor
    private static func taggedTerminology() async throws {
        let store = MeetingStore()
        store.updateAutoRefine(false)
        store.setVocabularyDraft("Acme, API，项目计划,unfinished")
        try check(Vocabulary.terms(store.selected?.vocabulary ?? "") == ["Acme", "API", "项目计划"], "Commas did not commit complete terms")
        try check(store.vocabularyDraft == "unfinished", "Unconfirmed term was lost")
        store.setVocabularyDraft("api,")
        try check(Vocabulary.terms(store.selected?.vocabulary ?? "").count == 3, "Duplicate added")
        store.setVocabularyDraft("Final term")
        await store.startRecording()
        try check(Vocabulary.terms(store.selected?.vocabulary ?? "").last == "Final term", "Starting recording lost the pending final term")
        await store.stopRecording()
        store.removeVocabularyTerm("API")
        try check(!Vocabulary.terms(store.selected?.vocabulary ?? "").contains("API"), "Remove chip failed")
        store.newMeeting()
        try check(store.selected?.vocabulary?.contains("Final term") == true, "Next meeting lost last recorded terminology")
        await store.shutdown()
    }

    @MainActor
    private static func storageMigration() async throws {
        let store = MeetingStore()
        store.updateAutoRefine(false)
        await store.startRecording(); await store.stopRecording()
        let meeting = store.selected!, originalFolder = store.selected!.folder
        let destination = AppPaths.dataRoot.appendingPathComponent("migrated-library")
        await store.migrateStorage(to: destination, models: false)
        try check(AppSettings.shared.options.recordingsPath == nil, "Migration started with pending transcription")
        store.engine.complete(store.engine.jobs.first!, text: "Preserved transcript")
        try await settle()
        let audio = try Data(contentsOf: originalFolder.appendingPathComponent("microphone.wav"))
        await store.migrateStorage(to: destination, models: false)
        try check(AppPaths.recordings.path == destination.path, "Location was not switched after verified copy")
        let copied = try Data(contentsOf: meeting.folder.appendingPathComponent("microphone.wav"))
        let retained = try Data(contentsOf: originalFolder.appendingPathComponent("microphone.wav"))
        try check(audio == copied && audio == retained, "Migration damaged source or destination audio")
        let moved = try manifest(meeting)
        try check(moved.chunks.allSatisfy { $0.path.hasPrefix(destination.path) }, "Chunk paths were not rebased")
        await store.shutdown()
        let reopened = MeetingStore()
        try check(reopened.meetings.contains { $0.id == meeting.id && $0.segments.first?.text == "Preserved transcript" }, "Migrated meeting did not reopen")
        await reopened.shutdown()
    }

    @MainActor
    private static func deleteMeetingAndAudio() async throws {
        let trash = AppPaths.dataRoot.appendingPathComponent("TestTrash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let store = MeetingStore(trashMeetingFolder: { folder in
            try FileManager.default.moveItem(at: folder, to: trash.appendingPathComponent(folder.lastPathComponent))
        })
        store.updateVocabulary("API, JSON")
        store.saveCurrentAsTemplate(name: "规划")
        await store.startRecording(); await store.stopRecording()
        let live = store.engine.jobs.first!
        store.engine.complete(live, text: "原稿")
        try await eventually("refinement ready before deletion") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        let late = store.engine.jobs.first!
        store.engine.complete(late, text: "二次稿")
        let meeting = store.selected!
        var contents: [String: Data] = [:]
        for relative in try FileManager.default.subpathsOfDirectory(atPath: meeting.folder.path) {
            let file = meeting.folder.appendingPathComponent(relative)
            if (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
                contents[relative] = try Data(contentsOf: file)
            }
        }
        store.deleteMeeting(meeting.id)
        try check(!FileManager.default.fileExists(atPath: meeting.folder.path), "Deletion left recording files in the active library")
        try check(!store.meetings.contains(where: { $0.id == meeting.id }) && store.selected?.status == "draft", "Deleted row/selection was retained")
        try check(store.engine.jobs.isEmpty, "Deleted meeting left queued transcription jobs")
        try check(store.preferences.templates.count == 1 && store.preferences.lastUsedHints?.vocabulary == "API, JSON", "Deleting a meeting deleted reusable terminology")
        for (relative, expected) in contents {
            let actual = try Data(contentsOf: trash.appendingPathComponent(meeting.folder.lastPathComponent).appendingPathComponent(relative))
            try check(actual == expected, "Trash lost or changed a meeting file: \(relative)")
        }
        // Simulate callbacks already queued on the main actor, bypassing the
        // engine's additional cancellation filter. None may recreate a folder.
        store.engine.onResult?(live, "late original", "", [])
        store.engine.onResult?(late, "late refinement", "", [])
        store.engine.onJobStarted?(late)
        store.engine.onJobFailure?(late, "late error")
        try await settle()
        try check(!FileManager.default.fileExists(atPath: meeting.folder.path), "Late callback resurrected a deleted meeting")
        await store.shutdown()
        let reopened = MeetingStore()
        try check(!reopened.meetings.contains(where: { $0.id == meeting.id }), "Deleted meeting returned after relaunch")
        await reopened.shutdown()
        // A complete folder restored to its original location remains readable.
        try FileManager.default.moveItem(at: trash.appendingPathComponent(meeting.folder.lastPathComponent), to: meeting.folder)
        let restored = try manifest(meeting)
        try check(restored.segments.count == 1 && restored.refinement?.segments.count == 1, "Recoverable folder lost either transcript")
    }

    @MainActor
    private static func deleteFailurePreservesMeeting() async throws {
        let store = MeetingStore(trashMeetingFolder: { _ in throw MockFailure.captureStart })
        store.updateAutoRefine(false)
        await store.startRecording(); await store.stopRecording()
        let meeting = store.selected!, count = store.engine.jobs.count
        let original = try Data(contentsOf: meeting.folder.appendingPathComponent("microphone.wav"))
        store.deleteMeeting(meeting.id)
        try check(store.selectedID == meeting.id && store.meetings.contains(where: { $0.id == meeting.id }), "Failed deletion removed the row")
        let after = try Data(contentsOf: meeting.folder.appendingPathComponent("microphone.wav"))
        try check(original == after && store.engine.jobs.count == count, "Failed deletion damaged audio or cancelled valid jobs")
        try check(store.errorMessage != nil, "Failed deletion was silent")
        await store.shutdown()
    }

    @MainActor
    private static func deleteRecordingGuards() async throws {
        var deletions = 0
        let store = MeetingStore(trashMeetingFolder: { _ in deletions += 1 })
        store.updateAutoRefine(false)
        let id = store.selectedID!
        store.capture.startGate.open = false
        let start = Task { await store.startRecording() }
        try await eventually("start pending") { store.starting }
        store.deleteMeeting(id)
        try check(deletions == 0 && !store.canDeleteMeeting(id), "Deletion allowed during capture start")
        store.capture.startGate.release(); await start.value
        store.deleteMeeting(id)
        try check(deletions == 0 && !store.canDeleteMeeting(id), "Deletion allowed during recording")
        store.capture.stopGate.open = false
        let stop = Task { await store.stopRecording() }
        try await eventually("stop pending") { store.stopping }
        store.deleteMeeting(id)
        try check(deletions == 0 && !store.canDeleteMeeting(id), "Deletion allowed while final audio is being saved")
        store.capture.stopGate.release(); await stop.value
        try check(store.canDeleteMeeting(id), "Completed meeting could not be deleted")
        await store.shutdown()
    }

    @MainActor
    private static func templateInheritance() async throws {
        let store = MeetingStore()
        store.updateVocabulary("API, CSV")
        store.updateRecognitionContext("库存计划例会")
        store.saveCurrentAsTemplate(name: "库存规划")
        let template = store.preferences.templates[0]
        store.updateAutoRefine(false)
        await store.startRecording()
        store.updateVocabulary("API, CSV, JSON")
        await store.stopRecording()
        let original = store.selected!
        store.newMeeting()
        try check(store.selected?.vocabulary == "API, CSV, JSON", "New meeting did not inherit last used edits")
        try check(store.selected?.recognitionContext == "库存计划例会" && store.selected?.templateID == template.id, "Template/background identity lost")
        try check(store.preferences.templates[0].vocabulary == "API, CSV", "Editing a meeting overwrote its reusable template")
        store.updateVocabulary("")
        store.updateAutoRefine(false)
        await store.startRecording(); await store.stopRecording()
        await store.shutdown()
        let reopened = MeetingStore()
        reopened.newMeeting()
        try check(reopened.selected?.vocabulary == "", "An intentionally cleared last-used vocabulary was not retained")
        try check(reopened.preferences.templates[0].id == template.id, "Named template was not persisted")
        let saved = try manifest(original)
        try check(saved.vocabulary == "API, CSV, JSON", "Creating or editing another meeting mutated the previous meeting")
        await reopened.shutdown()
    }

    @MainActor
    private static func automaticRefinement() async throws {
        let store = MeetingStore()
        store.updateVocabulary("API")
        await store.startRecording(); await store.stopRecording()
        try check(store.selected?.refinement?.state == "waiting", "Stop did not schedule automatic refinement")
        try check(!store.engine.jobs.contains(where: \.isRefinement), "Refinement ran before original transcription finished")
        store.engine.complete(store.engine.jobs.first!, text: "这是原始逐字稿。")
        try await eventually("refinement planned") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        let meeting = store.selected!
        let originalExport = try Data(contentsOf: MeetingFiles.transcript(in: meeting.folder, format: "txt"))
        let snapshot = try Data(contentsOf: MeetingFiles.snapshot(in: meeting.folder))
        let jobs = store.engine.jobs.filter(\.isRefinement)
        for job in jobs { store.engine.complete(job, text: "这是二次识别\(job.chunk.source)。") }
        try check(store.selected?.refinement?.state == "complete", "Refinement did not finish")
        try check(store.selected?.segments.map(\.text) == ["这是原始逐字稿。"], "Refinement overwrote the original transcript")
        let preserved = try Data(contentsOf: MeetingFiles.transcript(in: meeting.folder, format: "txt"))
        let preservedSnapshot = try Data(contentsOf: MeetingFiles.snapshot(in: meeting.folder))
        try check(originalExport == preserved && snapshot == preservedSnapshot, "Original exports/snapshot changed")
        try check(FileManager.default.fileExists(atPath: MeetingFiles.transcript(in: meeting.folder, format: "srt", refined: true).path), "Refined export missing")
        store.engine.complete(jobs[0], text: "重复回调不应追加")
        try check(store.selected?.refinement?.segments.count == 2, "Duplicate refinement result appended twice")
        await store.shutdown()
    }

    @MainActor
    private static func refinementResume() async throws {
        let store = MeetingStore()
        store.updateVocabulary("CSV, TXT")
        await store.startRecording(); await store.stopRecording()
        store.engine.complete(store.engine.jobs.first!, text: "原稿")
        try await eventually("first refinement queue") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        let first = store.engine.jobs.first(where: \.isRefinement)!
        store.engine.complete(first, text: "已完成的二次片段")
        let unfinished = store.engine.jobs.first(where: \.isRefinement)!.chunk.id
        store.updateVocabulary("不影响正在处理的快照")
        await store.shutdown()
        let reopened = MeetingStore()
        try await eventually("resume only unfinished chunk") { !reopened.engine.jobs.isEmpty }
        try check(reopened.engine.jobs.count == 1 && reopened.engine.jobs[0].chunk.id == unfinished, "Restart repeated completed jobs")
        try check(reopened.engine.jobs[0].vocabulary == "CSV, TXT", "Restart changed the captured refinement hints")
        reopened.engine.complete(reopened.engine.jobs[0], text: "恢复后的片段")
        try check(reopened.selected?.refinement?.state == "complete" && reopened.selected?.refinement?.segments.count == 2, "Restart did not preserve partial output")
        await reopened.shutdown()
        let complete = MeetingStore()
        try await settle()
        try check(complete.engine.jobs.isEmpty && complete.engine.starts == 0, "Completed refinement reran after restart")
        await complete.shutdown()
    }

    @MainActor
    private static func recordingPriority() async throws {
        let store = MeetingStore()
        await store.startRecording(); await store.stopRecording()
        store.engine.complete(store.engine.jobs.first!, text: "第一场原稿")
        try await eventually("background refinement") { store.engine.jobs.contains(where: \.isRefinement) }
        let firstID = store.selectedID!
        store.newMeeting()
        await store.startRecording()
        try check(store.engine.refinementsPaused && store.recordingID != firstID, "New recording did not pause background refinement")
        try check(store.engine.jobs.contains(where: \.isRefinement), "Starting a new meeting lost the refinement queue")
        await store.stopRecording()
        try check(!store.engine.refinementsPaused, "Refinement did not resume after recording")
        await store.shutdown()
    }

    @MainActor
    private static func memoryCapKeepsRecording() async throws {
        try check(AppSettings.shared.update { $0.autoRefine = false }, "Could not disable second pass in the fixture")
        let store = MeetingStore()
        store.capture.archiveStopTail = true
        await store.startRecording()
        try check(store.recording && store.engine.hasRunningProcess, "Recording and transcription did not start")
        let starts = store.engine.starts
        let meeting = store.selected!
        for source in meeting.audioSources {
            try store.capture.emitChunk(source: source, index: 0, marker: 1, appendToArchive: false)
        }

        let message = "为了防止电脑变卡，转写已在内存达到设定的 75% 上限时自动暂停，当前录音会继续完整保存。稍后释放内存或调高上限后点击重试即可补齐文字。"
        store.engine.emitFatalError(message)
        try await settle()
        try check(store.errorMessage == message, "The memory limit pause was not reported")
        try check(store.recordingID == meeting.id && store.capture.isRecording && store.capture.stopCalls == 0,
                  "The memory cap interrupted capture")
        for source in meeting.audioSources {
            try store.capture.emitChunk(source: source, index: 1, marker: source == "microphone" ? 4 : 5)
        }
        try await settle()
        let live = try manifest(store.selected!)
        try check(live.status == "recording" && live.chunks.count == 4 && live.outstanding.count == 4,
                  "Chunks were not saved and left pending after the memory cap")
        try check(store.engine.starts == starts && !store.engine.hasRunningProcess, "A new chunk restarted transcription")

        await store.stopRecording()
        let saved = try manifest(store.selected!)
        try check(saved.chunks.count == 5 && !store.recording && store.capture.drained && saved.duration == 3,
                  "Stopping did not preserve the full recording and final tail")
        for (source, markers) in [("microphone", [UInt8(1), 4, 7]), ("system", [UInt8(1), 5])] {
            let expected = fixtureWave(samples: Data(markers.flatMap { Array(repeating: $0, count: 32_000) }))
            let archive = try Data(contentsOf: saved.folder.appendingPathComponent("\(source).wav"))
            try check(archive == expected, "\(source) archive lost audio around the memory pause")
        }
        try check(saved.chunks.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "A saved chunk is missing")
        try check(store.engine.starts == starts, "Stopping restarted transcription")
        await store.shutdown()
    }

    @MainActor
    private static func visibleTranscriptCache() throws {
        let store = MeetingStore()
        let original = TranscriptSegment(id: "one", source: "microphone", start: 0, end: 1, text: "um, hello.", language: "English")
        let later = TranscriptSegment(id: "two", source: "system", start: 2, end: 3, text: "Good morning.", language: "English")
        store.meetings[0].segments = [later, original]
        try check(store.visibleTranscriptRows(reduceFillers: true).map(\.text) == ["hello.", later.text], "Cached rows did not sort and reduce")
        store.showSettings = true
        try check(store.visibleTranscriptRows(reduceFillers: true).map(\.text) == ["hello.", later.text], "Opening settings changed the transcript")
        store.meetings[0].segments[0].text = "Updated middle row."
        try check(store.visibleTranscriptRows(reduceFillers: true).last?.text == "Updated middle row.", "A same-count edit left stale cached rows")
        try check(store.visibleTranscriptRows(reduceFillers: false).first?.text == original.text, "The cache ignored the filler setting")
        var refined = RefinementRun()
        refined.segments = [later]
        store.meetings[0].refinement = refined
        store.transcriptVersion = "refined"
        try check(store.visibleTranscriptRows(reduceFillers: false).map(\.text) == [later.text], "The cache ignored the transcript version")
    }

    @MainActor
    private static func refinementFailureRetry() async throws {
        let store = MeetingStore()
        await store.startRecording(); await store.stopRecording()
        store.engine.complete(store.engine.jobs.first!, text: "保留的原稿")
        try await eventually("two refinement jobs") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        let first = store.engine.jobs[0]
        store.engine.complete(first, text: "已完成部分")
        let failed = store.engine.jobs[0]
        store.engine.onJobFailure?(failed, "模拟识别失败")
        try check(store.selected?.refinement?.state == "failed" && store.engine.jobs.isEmpty, "Failed run continued scheduling")
        try check(store.selected?.segments.first?.text == "保留的原稿", "Failure damaged original")
        store.requestRefinement()
        try check(store.engine.jobs.count == 1 && store.engine.jobs[0].identity == failed.identity, "Retry did not resume only the failed range")
        store.engine.complete(store.engine.jobs[0], text: "重试完成")
        try check(store.selected?.refinement?.segments.count == 2 && store.selected?.refinement?.state == "complete", "Retry lost completed progress")
        await store.shutdown()
    }

    @MainActor
    private static func refinementStopResume() async throws {
        let store = MeetingStore()
        await store.startRecording(); await store.stopRecording()
        store.engine.complete(store.engine.jobs[0], text: "保留的原稿")
        try await eventually("refinement queue before stop") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        store.engine.complete(store.engine.jobs[0], text: "已完成部分")
        let stoppedJob = store.engine.jobs[0]
        let meeting = store.selected!
        let snapshot = try Data(contentsOf: MeetingFiles.snapshot(in: meeting.folder))
        let audio = try Data(contentsOf: meeting.folder.appendingPathComponent("microphone.wav"))
        let otherJob = TranscriptionJob(meetingID: "other-meeting", chunk: stoppedJob.chunk, language: "")
        store.engine.enqueue([otherJob])
        store.stopRefinement()
        try check(store.selected?.refinement?.state == "paused", "Stop did not set a durable user-paused state")
        try check(store.engine.jobs.map(\.identity) == [otherJob.identity], "Stop cancelled unrelated work")
        try check(store.engine.interruptedRuns.count == 1, "Stop did not request active inference interruption")
        store.engine.onJobStarted?(stoppedJob)
        store.engine.onResult?(stoppedJob, "迟到的结果", "", [])
        store.engine.onJobFailure?(stoppedJob, "迟到的错误")
        try check(store.selected?.refinement?.state == "paused" && store.selected?.refinement?.segments.count == 1 && store.errorMessage == nil, "Late callbacks revived or failed a stopped run")
        await store.shutdown()
        let reopened = MeetingStore()
        try await settle()
        try check(reopened.selected?.refinement?.state == "paused" && reopened.engine.jobs.isEmpty && reopened.engine.starts == 0, "User-stopped run automatically resumed on launch")
        reopened.requestRefinement()
        try check(reopened.engine.jobs.count == 1 && reopened.engine.jobs[0].identity == stoppedJob.identity, "Resume repeated completed chunks or changed the run identity")
        reopened.engine.complete(reopened.engine.jobs[0], text: "继续完成部分")
        try check(reopened.selected?.refinement?.state == "complete" && reopened.selected?.refinement?.segments.count == 2, "Resume lost partial results")
        try check(reopened.selected?.segments.map(\.text) == ["保留的原稿"], "Stop/resume changed the original transcript")
        let preservedSnapshot = try Data(contentsOf: MeetingFiles.snapshot(in: meeting.folder))
        let preservedAudio = try Data(contentsOf: meeting.folder.appendingPathComponent("microphone.wav"))
        try check(preservedSnapshot == snapshot, "Stop/resume changed the original snapshot")
        try check(preservedAudio == audio, "Stop/resume changed audio")
        await reopened.shutdown()
    }

    @MainActor
    private static func refinementStopWaitingPlanning() async throws {
        let store = MeetingStore()
        await store.startRecording(); await store.stopRecording()
        let original = store.engine.jobs[0]
        store.stopRefinement()
        try check(store.engine.jobs.count == 1 && !store.engine.jobs[0].isRefinement, "Stopping a waiting second pass interrupted original transcription")
        store.engine.complete(original, text: "继续完成的原稿")
        try await settle()
        try check(store.selected?.refinement?.state == "paused" && store.engine.jobs.isEmpty, "Original completion restarted a paused second pass")
        store.requestRefinement()
        try check(store.selected?.refinement?.state == "planning", "Resume did not start planning")
        store.stopRefinement()
        store.requestRefinement() // The old cancelled planner must not clear this new attempt.
        try await eventually("rapid planning stop/resume") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        try check(store.errorMessage == nil && store.selected?.refinement?.state == "queued", "Cancelled planner overwrote the new plan")
        store.stopRefinement()
        try await settle()
        try check(store.selected?.refinement?.state == "paused" && store.engine.jobs.isEmpty, "Repeated stop failed")
        await store.shutdown()
    }

    @MainActor
    private static func refinementRequiresModel() async throws {
        let store = MeetingStore()
        store.modelManager.available = false
        var meeting = store.selected!
        meeting.status = "complete"
        meeting.duration = 1
        store.meetings = [meeting]

        store.showSetup = false
        store.requestRefinement()
        try await settle()
        try check(store.showSetup, "Second pass without a model should open the setup guide")
        try check(store.selected?.refinement == nil && store.errorMessage == nil, "Second pass created a run or reported an error")
        try check(store.engine.jobs.isEmpty && store.engine.starts == 0, "Second pass without a model started the engine")

        var completed = RefinementRun()
        completed.state = "complete"
        completed.finished = Date()
        meeting.refinement = completed
        store.meetings = [meeting]
        store.showSetup = false
        store.restartRefinement()
        try await settle()
        try check(store.showSetup, "Rerunning a second pass without a model should open the setup guide")
        let after = store.selected?.refinement
        try check(after?.id == completed.id && after?.state == "complete" && after?.finished == completed.finished,
                  "Rerun replaced the completed second pass")
        try check(store.selected?.refinementHistory == nil && store.errorMessage == nil, "Rerun archived the completed pass or reported an error")
        try check(store.engine.jobs.isEmpty && store.engine.starts == 0, "Rerun without a model started the engine")
        await store.shutdown()
    }

    @MainActor
    private static func quitDuringStart() async throws {
        let store = MeetingStore()
        store.capture.startGate.open = false
        store.capture.stopGate.open = false
        let start = Task { await store.startRecording() }
        try await eventually("capture entered start") { store.capture.startCalls == 1 }
        let before = try manifest(store.selected!)
        try check(before.status == "starting", "Capture was opened before a recoverable starting manifest was saved")
        var shutdownReturned = false
        let shutdown = Task { await store.shutdown(); shutdownReturned = true }
        try await settle()
        try check(!shutdownReturned && store.engine.terminations == 0, "Quit did not wait for the pending start")
        store.capture.startGate.release()
        try await eventually("capture entered stop") { store.capture.stopCalls == 1 }
        try check(!shutdownReturned && !store.capture.drained, "Quit returned before final audio drained")
        try check(store.engine.starts == 0, "Quit started an unnecessary ASR process")
        store.capture.stopGate.release()
        await start.value
        await shutdown.value
        try check(store.capture.drained && !store.recording, "Quit left capture active")
        try check(store.engine.terminations == 1, "Quit did not terminate the model exactly once")
        let saved = try manifest(store.selected!)
        try check(saved.chunks.count == 1 && saved.status == "processing", "Quit lost the final pending chunk")
        await store.startRecording()
        try check(store.capture.startCalls == 1, "A new capture started after shutdown")
    }

    @MainActor
    private static func quitDuringStop() async throws {
        let store = MeetingStore()
        await store.startRecording()
        store.capture.stopGate.open = false
        let stop = Task { await store.stopRecording() }
        try await eventually("initial stop entered") { store.capture.stopCalls == 1 }
        var shutdownReturned = false
        let shutdown = Task { await store.shutdown(); shutdownReturned = true }
        try await settle()
        try check(!shutdownReturned && store.engine.terminations == 0, "Quit raced ahead of the in-flight stop")
        try check(store.capture.stopCalls == 1, "Quit started a second capture.stop instead of awaiting the first")
        store.capture.stopGate.release()
        await stop.value
        await shutdown.value
        let saved = try manifest(store.selected!)
        try check(store.capture.drained && saved.chunks.count == 1, "The pending stop tail was not committed before quit")
    }

    @MainActor
    private static func failedStartPreservesAudio() async throws {
        let store = MeetingStore()
        store.updateAutoRefine(false)
        store.capture.failStartAfterCreatingArchive = true
        let first = store.selected!
        await store.startRecording()
        try check(!store.recording && !store.starting, "Failed start left capture controls stuck")
        let failed = try manifest(first)
        try check(failed.status == "recovered", "A failed start with saved audio became a reusable draft")
        let archive = first.folder.appendingPathComponent("microphone.wav")
        let original = try Data(contentsOf: archive)
        store.capture.failStartAfterCreatingArchive = false
        await store.startRecording()
        try check(store.recordingID == first.id && store.capture.directories == [first.folder, first.folder],
                  "Resume did not reuse the recovered meeting")
        let appended = try Data(contentsOf: archive)
        try check(appended.count > original.count && appended[44..<original.count] == original.dropFirst(44),
                  "Resume overwrote audio from the failed start")
        try check(store.engine.jobs.map(\.chunk.id).contains("microphone-0"), "Recovered original audio was never queued")
        await store.stopRecording()
        await store.startNewRecording()
        try check(store.recordingID != first.id && store.capture.directories.last != first.folder,
                  "Starting a new recording reused the previous meeting")
        let preserved = try Data(contentsOf: archive)
        try check(appended == preserved, "Recording a new meeting modified the previous archive")
        await store.shutdown()
    }

    @MainActor
    private static func resumeSameMeeting() async throws {
        try check(AppSettings.shared.update { $0.captureSources = .microphone }, "Could not select microphone capture")
        let store = MeetingStore()
        store.updateAutoRefine(false)
        await store.startRecording()
        await store.stopRecording()
        store.engine.complete(store.engine.jobs[0], text: "First take.")
        let first = store.selected!
        let archive = first.folder.appendingPathComponent("microphone.wav")
        let original = try Data(contentsOf: archive)
        try check(first.canResumeRecording && first.takeBoundaries == nil, "First take has an unexpected resume boundary")

        for take in 2...3 {
            await store.startRecording()
            try check(store.recordingID == first.id && store.selected?.folder == first.folder, "Resume changed meeting identity")
            try check(store.selected?.recordingStartedAt == first.recordingStartedAt, "Resume reset the recording start time")
            try check(store.elapsed == Double(take - 1), "Elapsed time did not start at the resume boundary")
            if take == 2 {
                try await eventually("cumulative recording timer") { store.elapsed > 1 }
            }
            await store.stopRecording()
            try check(store.activeCaptureSources == nil, "Live source mode remained set after stop")
        }
        let second = store.engine.jobs.first { $0.chunk.id == "microphone-16000" }!
        let third = store.engine.jobs.first { $0.chunk.id == "microphone-32000" }!
        try check(store.engine.jobs.count == 2, "Resume requeued completed audio")
        store.engine.complete(third, text: "Third take.")
        store.engine.complete(second, text: "Second take.")
        let combined = try manifest(first)
        let combinedAudio = try Data(contentsOf: archive)
        try check(combined.takeBoundaries == [16_000, 32_000] && combined.duration == 3,
                  "Saved timeline did not include all three takes")
        try check(combinedAudio.count == 96_044 && combinedAudio[44..<original.count] == original.dropFirst(44),
                  "Appended WAV did not preserve first-take samples")
        try check(combined.ordered.map(\.text) == ["First take.", "Second take.", "Third take."] &&
                  combined.ordered.map(\.start) == [0, 1, 2], "Transcript lost take order or offsets")
        for format in ["txt", "md", "srt"] {
            let exported = try String(contentsOf: MeetingFiles.transcript(in: first.folder, format: format), encoding: .utf8)
            let positions = combined.ordered.compactMap { exported.range(of: $0.text)?.lowerBound }
            try check(positions.count == 3 && positions == positions.sorted(), "Auto-export omitted or reordered takes in \(format)")
            if format == "srt" {
                try check(exported.contains("00:00:02,000 --> 00:00:03,000"), "SRT timestamps reset at the resume boundary")
            }
        }
        store.play(at: 2.25)
        try check(store.playing, "Playback could not seek into the third take")
        store.stopPlayback()
        await store.shutdown()
    }

    @MainActor
    private static func resumeSwitchesSourcesAndRefines() async throws {
        try check(AppSettings.shared.update { $0.captureSources = .microphone }, "Could not select microphone capture")
        let store = MeetingStore()
        store.updateAutoRefine(true)
        await store.startRecording()
        await store.stopRecording()
        store.engine.complete(store.engine.jobs[0], text: "Microphone take.")
        try await eventually("first refinement") { store.engine.jobs.contains(where: \.isRefinement) }
        store.engine.complete(store.engine.jobs[0], text: "Refined microphone take.")
        let first = store.selected!
        let priorRun = first.refinement!
        try check(priorRun.state == "complete" && store.transcriptVersion == "refined", "First refinement did not finish")

        try check(AppSettings.shared.update { $0.captureSources = .system }, "Could not select system capture")
        await store.startRecording()
        let resuming = try manifest(first)
        try check(store.recordingID == first.id && store.activeCaptureSources == .system, "Resume did not use the selected live sources")
        try check(resuming.captureSources == .both && resuming.takeBoundaries == [16_000], "Resume did not persist the source union and boundary")
        try check(resuming.refinement == nil && resuming.refinementHistory?.map(\.id) == [priorRun.id] &&
                  store.transcriptVersion == "original", "Resume did not preserve the previous pass in history")
        store.select(first.id)
        try check(store.transcriptVersion == "original", "Reselecting an ongoing recording hid the combined original")
        await store.stopRecording()
        let microphone = try Data(contentsOf: first.folder.appendingPathComponent("microphone.wav"))
        let system = try Data(contentsOf: first.folder.appendingPathComponent("system.wav"))
        try check(microphone.count == 64_044 && system.count == microphone.count, "Source switching left track lengths unequal")
        try check(system[44..<32_044].allSatisfy { $0 == 0 } && microphone[32_044...].allSatisfy { $0 == 0 },
                  "Inactive source ranges did not contain digital silence")
        try check(store.engine.jobs.map(\.chunk.id) == ["system-16000"], "Live ASR included padding or requeued the first take")
        store.engine.complete(store.engine.jobs[0], text: "System take.")
        try await eventually("combined refinement") { store.engine.jobs.filter(\.isRefinement).count == 2 }
        let refined = store.engine.jobs
        try check(Set(refined.map(\.chunk.source)) == ["microphone", "system"] &&
                  refined.allSatisfy { $0.chunk.start == 0 && $0.chunk.end == 2 && $0.refinementID != priorRun.id },
                  "The new second pass did not cover the full track union")
        for job in refined { store.engine.complete(job, text: "Combined \(job.chunk.source).") }
        try check(store.selected?.refinement?.state == "complete" && store.transcriptVersion == "refined",
                  "Combined refinement did not finish")
        await store.shutdown()
    }

    @MainActor
    private static func resumeFailedStartRollsBack() async throws {
        try check(AppSettings.shared.update { $0.captureSources = .microphone }, "Could not select microphone capture")
        let store = MeetingStore()
        store.updateAutoRefine(true)
        await store.startRecording()
        await store.stopRecording()
        store.engine.complete(store.engine.jobs[0], text: "Original first take.")
        try await eventually("first refinement") { store.engine.jobs.contains(where: \.isRefinement) }
        store.engine.complete(store.engine.jobs[0], text: "Refined first take.")
        let first = store.selected!
        let archive = first.folder.appendingPathComponent("microphone.wav")
        let original = try Data(contentsOf: archive)

        try check(AppSettings.shared.update { $0.captureSources = .both }, "Could not enable both sources")
        store.capture.failResumeBeforeLiveAudio = true
        await store.startRecording()
        let restored = try manifest(first)
        let audio = try Data(contentsOf: archive)
        try check(audio == original && !FileManager.default.fileExists(atPath: first.folder.appendingPathComponent("system.wav").path),
                  "Failed resume changed a prior archive or left the new source behind")
        try check(restored.status == first.status && restored.captureSources == first.captureSources &&
                  restored.takeBoundaries == first.takeBoundaries && restored.segments == first.segments,
                  "Failed resume changed the prior meeting")
        try check(restored.refinement?.id == first.refinement?.id && restored.refinement?.state == "complete" &&
                  restored.refinement?.segments == first.refinement?.segments && restored.refinementHistory == nil &&
                  store.transcriptVersion == "refined", "Failed resume did not restore the complete refinement")
        try check(store.errorMessage != nil && !store.starting && !store.recording && store.activeCaptureSources == nil &&
                  !store.engine.refinementsPaused, "Failed resume left the live controls or engine stuck")

        store.restartRefinement()
        try await eventually("second pass queued") { store.engine.jobs.contains(where: \.isRefinement) }
        let active = store.engine.jobs[0]
        store.engine.onJobStarted?(active)
        try check(store.selected?.refinement?.state == "running", "The rollback fixture needs an in-flight run")
        await store.startRecording()
        try check(store.selected?.refinement?.state == "queued" && store.engine.jobs.map(\.identity) == [active.identity],
                  "Failed resume did not restart the interrupted refinement")
        await store.shutdown()
    }

    @MainActor
    private static func resumeAcrossReopen() async throws {
        try check(AppSettings.shared.update { $0.captureSources = .microphone }, "Could not select microphone capture")
        let store = MeetingStore()
        store.updateAutoRefine(false)
        await store.startRecording()
        await store.stopRecording()
        store.engine.complete(store.engine.jobs[0], text: "Before relaunch.")
        let first = store.selected!
        let archive = first.folder.appendingPathComponent("microphone.wav")
        let original = try Data(contentsOf: archive)
        await store.shutdown()

        let reopened = MeetingStore()
        reopened.select(first.id)
        await reopened.startRecording()
        try check(reopened.recordingID == first.id && reopened.elapsed == 1 &&
                  reopened.selected?.recordingStartedAt == first.recordingStartedAt, "Relaunch lost the original meeting timeline")
        await reopened.stopRecording()
        try check(reopened.engine.jobs.map(\.chunk.id) == ["microphone-16000"], "Relaunch queued the wrong live chunks")
        reopened.engine.complete(reopened.engine.jobs[0], text: "After relaunch.")
        let saved = try manifest(first)
        let appended = try Data(contentsOf: archive)
        try check(saved.takeBoundaries == [16_000] && saved.ordered.map(\.text) == ["Before relaunch.", "After relaunch."] &&
                  appended.count == 64_044 && appended[44..<original.count] == original.dropFirst(44),
                  "Resume after relaunch lost earlier audio or transcript")
        await reopened.shutdown()

        var interrupted = saved
        interrupted.status = "starting"
        interrupted.autoRefineRequested = true
        interrupted.captureSources = .both
        interrupted.takeBoundaries = [16_000, 32_000]
        try MeetingFiles.save(interrupted)
        let recovered = MeetingStore()
        try await eventually("refine after interruption before the new source opened") {
            recovered.engine.jobs.contains(where: \.isRefinement)
        }
        let jobs = recovered.engine.jobs
        try check(jobs.count == 1 && jobs[0].chunk.source == "microphone" && jobs[0].chunk.end == 2 &&
                  recovered.selected?.ordered == saved.ordered, "Interrupted source switch lost the combined recording")
        await recovered.shutdown()
    }

    @MainActor
    private static func startNewFromImported() async throws {
        let store = MeetingStore()
        let input = AppPaths.dataRoot.appendingPathComponent("Imported.wav")
        let original = fixtureWave(marker: 5)
        try original.write(to: input)
        await store.importAudio(from: input)
        let imported = store.selected!
        try check(imported.isImported && !imported.canResumeRecording, "Imported meeting was marked resumable")
        await store.startRecording()
        try check(store.recordingID != nil && store.recordingID != imported.id && store.selected?.isImported == false,
                  "Recording from an imported selection did not create a separate meeting")
        await store.stopRecording()
        let unchanged = try Data(contentsOf: imported.folder.appendingPathComponent("imported.wav"))
        let files = try FileManager.default.contentsOfDirectory(atPath: imported.folder.path)
        try check(unchanged == original && files.filter { $0.hasSuffix(".wav") } == ["imported.wav"],
                  "Recording modified the imported meeting's audio archives")
        await store.shutdown()
    }

    @MainActor
    private static func singleSourceRecordings() async throws {
        let store = MeetingStore()
        try check(AppSettings.shared.update { $0.captureSources = .system }, "Could not set system-only capture")
        store.capture.failStartBeforeCreatingArchive = true
        await store.startRecording()
        let draft = try manifest(store.selected!)
        try check(draft.status == "draft" && draft.captureSources == nil, "An empty failed start retained its source selection")
        store.capture.failStartBeforeCreatingArchive = false

        for (mode, source): (CaptureSourceMode, String) in [(.microphone, "microphone"), (.system, "system")] {
            store.newMeeting()
            try check(AppSettings.shared.update { $0.captureSources = mode }, "Could not set \(mode) capture")
            store.capture.startGate.open = false
            let start = Task { await store.startRecording() }
            try await eventually("capture start with \(source)") { store.starting && store.selected?.status == "starting" }
            let starting = try manifest(store.selected!)
            try check(starting.captureSources == mode, "Capture started before the source was persisted")
            try check(AppSettings.shared.update { $0.captureSources = .both }, "Could not update the next recording's sources")
            store.capture.startGate.release()
            await start.value
            await store.stopRecording()
            let saved = try manifest(store.selected!)
            let waves = try FileManager.default.contentsOfDirectory(atPath: saved.folder.path).filter { $0.hasSuffix(".wav") }
            try check(saved.captureSources == mode && saved.duration >= 1 && waves == ["\(source).wav"],
                      "Capture did not save the expected single-source recording")
            try check(store.engine.jobs.map(\.chunk.source) == [source], "First pass used a different capture source")
            store.engine.complete(store.engine.jobs[0], text: "Original speech")
            try await eventually("second pass for \(source)") { store.engine.jobs.contains(where: \.isRefinement) }
            try check(store.engine.jobs.map(\.chunk.source) == [source], "Second pass opened the wrong archive")
            store.engine.complete(store.engine.jobs[0], text: "Refined speech")
            try check(store.selected?.refinement?.state == "complete", "Second pass did not finish")
            store.play()
            try check(store.playing && store.errorMessage == nil, "Single-source playback failed")
            store.stopPlayback()
        }
        await store.shutdown()
    }

    @MainActor
    private static func multipleStopsDuringStart() async throws {
        let store = MeetingStore()
        store.capture.startGate.open = false
        store.capture.stopGate.open = false
        let start = Task { await store.startRecording() }
        try await eventually("start is pending") { store.capture.startCalls == 1 }
        var firstReturned = false
        var secondReturned = false
        let stop1 = Task { await store.stopRecording(); firstReturned = true }
        let stop2 = Task { await store.stopRecording(); secondReturned = true }
        try await settle()
        store.capture.startGate.release()
        try await eventually("a stop entered") { store.capture.stopCalls >= 1 }
        try await settle()
        try check(store.capture.stopCalls == 1, "Concurrent stops waiting on start created multiple stop operations")
        try check(!firstReturned && !secondReturned && store.recording, "One stop completed before the shared drain")
        store.capture.stopGate.release()
        await start.value
        await stop1.value
        await stop2.value
        let saved = try manifest(store.selected!)
        try check(saved.chunks.count == 1 && !store.recording, "Concurrent stop lost or duplicated the final tail")
        await store.shutdown()
    }
}
