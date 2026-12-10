import AppKit
import Foundation
import SwiftUI

@main struct UXChecks {
    @MainActor static func main() async throws {
        guard ProcessInfo.processInfo.environment["LOCALVERBATIM_ROOT"] != nil else { fatalError("Isolated root required") }
        checkBlankNotesCanvas()
        checkAppearance()
        let root = AppPaths.dataRoot
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("partial-settings.json")
        try Data(#"{"interfaceLanguage":"en","textSize":18,"uiStyle":"classic"}"#.utf8).write(to: file)
        let settings = AppSettings(file: file)
        precondition(settings.error == nil)
        precondition(settings.options.textSize == 18 && settings.options.recordingBadge && settings.options.autoRefine)
        precondition(settings.options.interfaceTextSize == .standard && settings.options.modelVariant == nil)
        precondition(settings.options.modelDownloadSource == .auto && settings.options.useForcedAligner)
        precondition(settings.options.memoryLimitPercent == 75, "Legacy settings should use the default limit")
        precondition(settings.options.reduceFillers && settings.options.defaultLanguage.isEmpty)
        try checkCaptureSourcePreferences(settings)
        for (raw, selection): (String, Set<SpeechLanguage>) in [
            ("", []), ("Chinese", [.mandarin]), ("English", [.english]), ("Cantonese", [.cantonese]),
            ("Chinese,Cantonese", [.mandarin, .cantonese]), (" Cantonese ,English,English ", [.english, .cantonese])
        ] {
            let legacy = try JSONDecoder().decode(UserOptions.self, from: Data("{\"defaultLanguage\":\"\(raw)\"}".utf8))
            precondition(SpeechLanguage.selected(from: legacy.defaultLanguage) == selection)
            precondition(SpeechLanguage.selected(from: SpeechLanguage.encode(selection)) == selection)
        }
        precondition(SpeechLanguage.encode([.cantonese, .mandarin, .english]) == "Chinese,English,Cantonese")
        precondition(SpeechLanguage.summary(for: "") == tr("自动", "Auto"))
        precondition(SpeechLanguage.summary(for: "Cantonese,English") == tr("英语 · 粤语", "English · Cantonese"))
        settings.binding(\.defaultLanguage).wrappedValue = "Cantonese,English"
        precondition(AppSettings(file: file).options.defaultLanguage == "Cantonese,English")
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 18, hour: 11, minute: 41))!
        for (language, start, duration) in [
            ("zh-Hans", "2026/11/18 11:41", "时长 31:50"),
            ("en", "2026-11-18 11:41", "Duration 31:50")
        ] {
            precondition(AppSettings.shared.update { $0.interfaceLanguage = language })
            precondition(formattedStartDateTime(date) == start && formattedDurationLabel(1910) == duration)
        }
        precondition(AppIdentity.displayName == "LucidRec" && AppIdentity.displayName(for: "zh-Hans") == "澄录")
        let legacyError = "clip.wav 不是本地逐字稿（LocalVerbatim）的 16 kHz 单声道 PCM16 WAV。"
        let currentError = "clip.wav 不是澄录（LucidRec）的 16 kHz 单声道 PCM16 WAV。"
        let englishError = "clip.wav is not a LucidRec 16kHz mono PCM16 WAV."
        precondition(userFacingError(legacyError) == englishError && userFacingError(currentError) == englishError)
        let permissionError = userFacingError("System audio permission is not active. Check Screen & System Audio Recording.")
        precondition(permissionError.contains("Screen & System Audio Recording (System Audio Recording Only)"))
        precondition(userFacingError("TCC: user declined") == permissionError)
        precondition(AppIdentity.bundleIdentifier == "local.localscribe.meeting-recorder")
        precondition(AppIdentity.dataDirectoryName == "LocalScribe" && MeetingFiles.workingDirectory == ".localverbatim")
        for (value, scheme): (String, ColorScheme?) in [
            ("light", .light), ("dark", .dark), ("light", .light), ("system", nil)
        ] {
            settings.binding(\.appearance).wrappedValue = value
            precondition(settings.colorScheme == scheme)
            precondition(settings.popupPickerID == "\(value)-en")
            precondition(AppSettings(file: file).options.appearance == value)
        }
        settings.binding(\.interfaceLanguage).wrappedValue = "zh-Hans"
        precondition(settings.popupPickerID == "system-zh-Hans")

        precondition(MeetingFiles.safeFolderName("  . .粤/语\\:?名字 ") == "粤语名字")
        precondition(MeetingFiles.safeFolderName(String(repeating: "粤", count: 50)).utf8.count == 78)
        precondition(MeetingFiles.safeFolderName(". /?:").isEmpty)
        for unsafe in ["/A", "A/", "A//B", "A/../B", "A/.hidden", "A\\B", "A\0B"] {
            precondition(MeetingFiles.safeRelativeFolderPath(unsafe) == nil, "Unsafe parent path accepted: \(unsafe)")
        }
        let deepPath = (0..<20).map { "Level \($0)" }.joined(separator: "/")
        precondition(MeetingFiles.safeRelativeFolderPath(deepPath) == deepPath)
        let dropBounds = LibraryDropBounds.Value(
            viewport: CGRect(x: 0, y: 202, width: 244, height: 542),
            rootHeader: CGRect(x: 0, y: 170, width: 244, height: 25),
            folders: [
                "Project": CGRect(x: 10, y: 205, width: 224, height: 26),
                "Project/Nested": CGRect(x: 19, y: 236, width: 215, height: 26),
                "Project/Offscreen": CGRect(x: 19, y: 756, width: 215, height: 26)
            ])
        for acceptsMain in [true, false] {
            precondition(dropBounds.target(at: CGPoint(x: 76, y: 249), acceptsMain: acceptsMain) == .folder("Project/Nested"))
            precondition(dropBounds.target(at: CGPoint(x: 76, y: 181), acceptsMain: acceptsMain) == .rootHeader)
            let fallback: LibraryDropTarget? = acceptsMain ? .main : nil
            precondition(dropBounds.target(at: CGPoint(x: 794, y: 628), acceptsMain: acceptsMain) == fallback)
            precondition(dropBounds.target(at: CGPoint(x: 76, y: 769), acceptsMain: acceptsMain) == fallback)
            precondition(dropBounds.target(at: CGPoint(x: 12, y: 249), acceptsMain: acceptsMain) == fallback)
        }
        let dropGeometry = LibraryDropGeometry()
        precondition(dropGeometry.highlightTarget(.main, isEntered: true, time: 10) == .main)
        dropGeometry.markDropped(at: 11)
        precondition(dropGeometry.highlightTarget(.main, isEntered: false, time: 11) == nil)
        precondition(dropGeometry.highlightTarget(.rootHeader, isEntered: true, time: 11.1) == nil)
        dropGeometry.endDrag()
        precondition(dropGeometry.highlightTarget(.folder("Project"), isEntered: true, time: 11.2) == nil)
        precondition(dropGeometry.highlightTarget(.main, isEntered: false, time: 11.6) == nil)
        precondition(dropGeometry.highlightTarget(.main, isEntered: true, time: 11.7) == .main)
        precondition(dropGeometry.highlightTarget(.folder("Project"), isEntered: false, time: 11.8) == .folder("Project"))
        dropGeometry.endDrag()
        precondition(dropGeometry.highlightTarget(.main, isEntered: false, time: 12) == nil)
        let lowLimit = try JSONDecoder().decode(UserOptions.self, from: Data(#"{"memoryLimitPercent":10}"#.utf8))
        let highLimit = try JSONDecoder().decode(UserOptions.self, from: Data(#"{"memoryLimitPercent":120}"#.utf8))
        precondition(lowLimit.memoryLimitPercent == 50 && highLimit.memoryLimitPercent == 95)
        precondition(AppSettings.systemInterfaceLanguage(["zh-CN"]) == "zh-Hans")
        precondition(AppSettings.systemInterfaceLanguage(["zh-Hant-TW"]) == "zh-Hans")
        precondition(AppSettings.systemInterfaceLanguage(["en-GB", "zh-CN"]) == "en")
        precondition(AppSettings.systemInterfaceLanguage(["fr-FR"]) == "en")
        precondition(InterfaceTextSize.small.scale < InterfaceTextSize.standard.scale &&
                     InterfaceTextSize.standard.scale < InterfaceTextSize.large.scale)
        let gib: UInt64 = 1_073_741_824
        precondition(ModelVariant.recommended(for: 8 * gib) == .quantized)
        precondition(ModelVariant.recommended(for: 8 * gib + 1) == .bf16)
        precondition(ModelVariant.recommended(for: 16 * gib) == .bf16)
        precondition(settings.update {
            $0.hideDockForHotkeys = true
            $0.interfaceTextSize = .large
            $0.modelVariant = .quantized
            $0.memoryLimitPercent = 65
            $0.modelDownloadSource = .cnMirror
            $0.useForcedAligner = false
        })
        precondition(AppSettings(file: file).options.interfaceTextSize == .large)
        precondition(AppSettings(file: file).options.modelVariant == .quantized)
        precondition(AppSettings(file: file).options.hideDockForHotkeys)
        let reopened = AppSettings(file: file).options
        precondition(reopened.textSize == 18 && reopened.modelVariant == .quantized)
        let persistedOptions = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        precondition(persistedOptions["uiStyle"] == nil)
        precondition(reopened.memoryLimitPercent == 65, "The chosen memory limit should survive reopening Settings")
        precondition(reopened.modelDownloadSource == .cnMirror && !reopened.useForcedAligner)
        let badFile = root.appendingPathComponent("not-a-directory"); try Data().write(to: badFile)
        let failed = AppSettings(file: badFile.appendingPathComponent("settings.json"))
        precondition(!failed.update { $0.interfaceLanguage = "zh-Hans" })
        precondition(failed.options.interfaceLanguage == "system")

        let parsed = Vocabulary.adding("Acme,API，中文；Acme\nAPI\nProject plan", to: [])
        precondition(parsed.terms == ["Acme", "API", "中文", "Project plan"] && parsed.duplicates == 2)
        let bounded = Vocabulary.adding((0..<45).map { "word\($0)" }.joined(separator: ","), to: [])
        precondition(bounded.terms.count == 40 && bounded.rejected == 5)
        precondition(Vocabulary.adding(String(repeating: "长", count: 81), to: []).terms.isEmpty)

        let source = root.appendingPathComponent("source"), target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("nested"), withIntermediateDirectories: true)
        let bytes = Data((0..<4096).map { UInt8($0 % 251) })
        try bytes.write(to: source.appendingPathComponent("nested/audio.wav"))
        try StorageMigration.copyVerified(from: source, to: target)
        let originalHashes = try StorageMigration.hashes(in: source)
        let copiedHashes = try StorageMigration.hashes(in: target)
        precondition(originalHashes == copiedHashes)
        do { try StorageMigration.copyVerified(from: source, to: source.appendingPathComponent("inside")); fatalError("Nested destination accepted") } catch {}
        do { try StorageMigration.copyVerified(from: source, to: target); fatalError("Existing directory overwritten") } catch {}
        let intact = try Data(contentsOf: source.appendingPathComponent("nested/audio.wav")); precondition(intact == bytes)

        precondition(FillerReducer.reduce("嗯，呃，我们讨论 API，然后确认预算。") == "我们讨论 API，然后确认预算。")
        precondition(FillerReducer.reduce("Um, uh, no, I do not agree.") == "no, I do not agree.")
        precondition(FillerReducer.reduce("The album is human-made. “um” is a filler. 阿里云 API") == "The album is human-made. “um” is a filler. 阿里云 API")
        precondition(FillerReducer.reduce("嗯嗯嗯，啊。") == "")
        precondition(AppSettings.shared.update { $0.interfaceLanguage = "zh-Hans" })
        precondition(AppIdentity.displayName == "澄录" && userFacingError(legacyError) == currentError)
        precondition(userFacingError("TCC: user declined").contains("“仅系统音频录制”"))
        var imported = Meeting()
        imported.segments = [TranscriptSegment(id: "media", source: "imported", start: 2, end: 5, text: "媒体内容", language: "Chinese")]
        for format in ["txt", "md"] {
            let exported = imported.exportText(format: format)
            precondition(exported.contains("[00:02] 媒体内容") && !exported.contains("录音:"))
        }
        precondition(imported.exportText(format: "srt") == "1\n00:00:02,000 --> 00:00:05,000\n媒体内容\n")
        var meeting = Meeting()
        meeting.segments = [TranscriptSegment(id: "original", source: "microphone", start: 900, end: 918, text: "嗯，API 不是这个意思。", language: "Chinese")]
        let raw = meeting.exportText(format: "txt")
        let reduced = meeting.exportText(format: "txt", reduceFillers: true)
        precondition(raw.contains("嗯，API") && !reduced.contains("嗯，API") && reduced.contains("API 不是这个意思。"))
        let microphone = meeting.segments[0].speaker
        precondition(raw.contains("\(microphone): ") && meeting.exportText(format: "srt").contains("[\(microphone)] "))
        precondition(meeting.segments[0].text == "嗯，API 不是这个意思。" && meeting.segments[0].start == 900)

        // A reading filter must agree across the UI/export paths and preserve
        // raw/current/historical source text, timing, and technical content.
        let speech = "嗯，我我我先整理这个这个书签，API API，不不不，不能删掉否定。"
        meeting.segments[0].text = speech
        let filler = TranscriptSegment(id: "filler", source: "microphone", start: 918, end: 920, text: "um, uh.", language: "English")
        meeting.segments.append(filler)
        var run = RefinementRun(); run.state = "complete"
        run.segments = [TranscriptSegment(id: "refined", source: "system", start: 900, end: 918, text: speech, language: "Chinese")]
        run.segments.append(filler)
        meeting.refinement = run
        var older = run; older.id = "earlier-pass"; meeting.refinementHistory = [older]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let beforeReading = try encoder.encode(meeting)
        for version in ["original", "refined", Meeting.historyVersion(older)] {
            let display = meeting.displayText(speech, version: version, reduceFillers: true)
            precondition(display.contains("我先整理这个书签") && display.contains("API API") && display.contains("不不不"))
            precondition(meeting.displayText(speech, version: version, reduceFillers: false) == speech)
            for format in ["txt", "md", "srt"] {
                let cleanExport = meeting.exportText(format: format, version: version, reduceFillers: true)
                let rawExport = meeting.exportText(format: format, version: version)
                precondition(cleanExport.contains(display) && !cleanExport.contains(filler.text))
                precondition(rawExport.contains(speech) && rawExport.contains(filler.text))
            }
            precondition(meeting.visibleSegments(version: version, reduceFillers: true).count == 1)
            precondition(meeting.exportText(format: "srt", version: version, reduceFillers: true).contains("00:15:00,000 --> 00:15:18,000"))
        }
        let afterReading = try encoder.encode(meeting)
        precondition(beforeReading == afterReading, "Reading/export cleanup mutated stored transcripts or timings")

        let began = Date()
        do {
            let _: Bool = try await boundedOperation(seconds: 0.02, message: "timeout") {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { continuation.resume(returning: true) }
                }
            }
            fatalError("Uncooperative callback exceeded the deadline")
        } catch { precondition(Date().timeIntervalSince(began) < 0.15) }
        let pending = Task { @MainActor in
            try await boundedOperation(seconds: 10, message: "timeout") {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { continuation.resume(returning: true) }
                }
            }
        }
        pending.cancel()
        do { _ = try await pending.value; fatalError("Cancellation was ignored") } catch is CancellationError {} catch { fatalError("Unexpected error") }
        try await Task.sleep(nanoseconds: 300_000_000) // Late callbacks must not double-resume.
        print("PASS: blank notes canvas, window appearance, settings migration, language and branding, sidebar metadata, drop routing and suppression, atomic persistence, vocabulary, verified storage copy, original retention, and timeout/cancellation")
    }

    private static func checkCaptureSourcePreferences(_ settings: AppSettings) throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        precondition(settings.options.captureSources == .both, "Legacy settings should record both sources")
        let unknown = try decoder.decode(UserOptions.self, from: Data(#"{"captureSources":"unknown"}"#.utf8))
        precondition(unknown.captureSources == .both)

        let legacyMeeting = try decoder.decode(Meeting.self, from: encoder.encode(Meeting()))
        precondition(legacyMeeting.captureSources == nil && legacyMeeting.audioSources == ["microphone", "system"])
        let cases: [(CaptureSourceMode, String, [String])] = [
            (.both, "both", ["microphone", "system"]),
            (.microphone, "microphone", ["microphone"]),
            (.system, "system", ["system"])
        ]
        for (mode, rawValue, sources) in cases {
            let encoded = try encoder.encode(mode)
            let decoded = try decoder.decode(CaptureSourceMode.self, from: encoded)
            precondition(String(decoding: encoded, as: UTF8.self) == "\"\(rawValue)\"" && decoded == mode)
            precondition(mode.includesMicrophone == sources.contains("microphone"))
            precondition(mode.includesSystem == sources.contains("system"))
            settings.binding(\.captureSources).wrappedValue = mode
            precondition(AppSettings(file: settings.file).options.captureSources == mode)
            var meeting = Meeting()
            meeting.captureSources = mode
            meeting = try decoder.decode(Meeting.self, from: encoder.encode(meeting))
            precondition(meeting.captureSources == mode && meeting.audioSources == sources)
            meeting.importedAudioFilename = "Imported.wav"
            precondition(meeting.audioSources == ["imported"])
        }
    }

    @MainActor private static func checkAppearance() {
        precondition(AppExperience.nsAppearance(for: "light")?.name == .aqua)
        precondition(AppExperience.nsAppearance(for: "dark")?.name == .darkAqua)
        precondition(AppExperience.nsAppearance(for: "system") == nil)
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 160, height: 120)
        let ordinary = NSWindow(contentRect: rect, styleMask: .titled, backing: .buffered, defer: false)
        let statusLevel = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        statusLevel.level = .statusBar
        let namedStatus = TestStatusBarWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        precondition(!AppExperience.isStatusBarWindow(ordinary))
        precondition(AppExperience.isStatusBarWindow(statusLevel))
        precondition(AppExperience.isStatusBarWindow(namedStatus))
        for choice in ["dark", "light", "system"] {
            AppExperience.shared.applyAppearance(for: choice)
            precondition(NSApp.appearance == nil)
            precondition(ordinary.appearance?.name == AppExperience.nsAppearance(for: choice)?.name)
            precondition(statusLevel.appearance == nil && namedStatus.appearance == nil)
        }
    }

    @MainActor private static func checkBlankNotesCanvas() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 420))
        let view = NotesCanvasTextView(frame: host.bounds)
        host.addSubview(view)
        view.isVerticallyResizable = true
        view.minimumCanvasHeight = 420
        view.textContainerInset = NSSize(width: 19, height: 19)
        view.string = ""
        guard let layoutManager = view.layoutManager, let container = view.textContainer else {
            fatalError("Expected a text layout manager and container")
        }
        layoutManager.ensureLayout(for: container)
        view.setFrameSize(NSSize(width: 600, height: 30))

        precondition(view.minSize.height == 420, "AppKit must use the editor's minimum height")
        precondition(view.frame.height >= 420, "The blank editor must keep its minimum height")
        precondition(view.hitTest(NSPoint(x: 200, y: 360)) === view, "The blank area must reach the editor")
        precondition(view.hitTest(NSPoint(x: 2, y: 418)) === view, "The card edge must reach the editor")
    }
}

private final class TestStatusBarWindow: NSWindow {}
