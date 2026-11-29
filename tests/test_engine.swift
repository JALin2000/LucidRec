import Foundation
import Darwin
import Combine

@main struct EngineTests {
    @MainActor static func main() async {
        switch ProcessInfo.processInfo.environment["LOCALVERBATIM_TEST_WORKER"] {
        case "exit-newline", "exit-trailing": await immediateExit()
        case "batch": await batchProtocol()
        case "installer": await installerExit()
        default: await legacyProtocol()
        }
    }

    @MainActor private static func eventually(_ message: String, until done: () -> Bool) async {
        for _ in 0..<400 {
            if done() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(done(), message)
    }

    @MainActor private static func immediateExit() async {
        let engine = TranscriptionEngine()
        var fatal: [String] = [], errors: [String] = []
        engine.onFatalError = { fatal.append($0) }
        engine.onError = { errors.append($0) }
        for attempt in 1...6 {
            engine.start()
            await eventually("Immediate-exit worker did not terminate") { !engine.hasRunningProcess }
            precondition(fatal == Array(repeating: "immediate-exit-detail", count: attempt))
            precondition(errors == fatal, "Immediate worker error was replaced by an exit-code message")
        }
        print("PASS: immediate-exit JSON is delivered before process cleanup")
    }

    @MainActor private static func installerExit() async {
        let modelCache = AppPaths.dataRoot.appendingPathComponent("installer-test", isDirectory: true)
        let staging = modelCache.appendingPathComponent(".download-" + ModelVariant.bf16.directory, isDirectory: true)
        try! FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        precondition(AppSettings.shared.update {
            $0.modelCachePath = modelCache.path
            $0.modelDownloadSource = .cnMirror
        })
        let manager = ModelManager()
        manager.start(.bf16)
        await eventually("Mock installer did not terminate") { !manager.busy }
        precondition(manager.phase == "failed" && manager.error == "installer-exit-detail")
        let alignerStage = modelCache.appendingPathComponent(".download-" + AlignerModel.directory, isDirectory: true)
        try! FileManager.default.createDirectory(at: alignerStage, withIntermediateDirectories: true)
        manager.startAligner()
        precondition(manager.busy && manager.downloadingAligner && manager.downloadingVariant == nil)
        await eventually("Aligner installer did not terminate") { !manager.busy }
        precondition(manager.alignerInstalled && AppPaths.installedAligner() != nil)
        precondition(manager.downloadHost == "hf-mirror.com")
        manager.removeAligner()
        precondition(!manager.alignerInstalled && !FileManager.default.fileExists(atPath: alignerStage.path))
        print("PASS: installer error delivery, selected mirror, aligner installation and removal")
    }

    @MainActor private static func batchProtocol() async {
        let gib: UInt64 = 1_073_741_824
        for (variant, base) in [(ModelVariant.bf16, 11 * gib / 2), (.quantized, 7 * gib / 2)] {
            for (headroom, batchSize) in [(7 * gib / 2, 2), (8 * gib, 3)] {
                precondition(TranscriptionEngine.refinementBatchSize(limitBytes: base + headroom - 1, variant: variant) == batchSize - 1)
                precondition(TranscriptionEngine.refinementBatchSize(limitBytes: base + headroom, variant: variant) == batchSize)
            }
        }
        precondition(TranscriptionEngine.memoryLimitBytes(percent: 10, ramBytes: 1000) == 500)
        precondition(TranscriptionEngine.memoryLimitBytes(percent: 100, ramBytes: 1000) == 950)
        precondition(AppSettings.shared.update {
            $0.interfaceLanguage = "en"
            $0.modelVariant = .quantized
            $0.memoryLimitPercent = 95
        })
        let aligner = AppSettings.shared.modelCacheDirectory.appendingPathComponent(AlignerModel.directory)
        try! FileManager.default.createDirectory(at: aligner, withIntermediateDirectories: true)
        for file in ["config.json", "model.safetensors"] { FileManager.default.createFile(atPath: aligner.appendingPathComponent(file).path, contents: Data()) }
        precondition(userFacingError("正在并行二次识别") == "Running parallel second pass")
        precondition(userFacingError("为了防止电脑变卡，转写已在内存达到设定的 65% 上限时自动暂停。录音已经完整保存，释放内存或调高上限后可继续转写。") ==
                     "Transcription paused automatically at your 65% memory limit to keep your Mac responsive. Your recording is safely saved and can resume anytime.")

        precondition(userFacingError(memoryLimitPauseMessage(percent: 65)) ==
                     "To keep your Mac responsive, transcription paused at your 65% memory limit while recording continues safely. Free some memory or raise the limit in Settings, then click Retry to catch up.")

        let engine = TranscriptionEngine()
        func job(_ name: String, run: String? = nil, source: String = "system", path: String = "/unused",
                 context: String = "context", meetingID: String = "fixture") -> TranscriptionJob {
            let chunk = AudioChunk(id: name, source: source, start: 0, end: 1, path: path)
            return TranscriptionJob(meetingID: meetingID, chunk: chunk, language: "English",
                                    vocabulary: "API", context: context, refinementID: run)
        }
        var started: [String] = [], results: [String] = [], modeByID: [String: String] = [:]
        var failed: [String] = [], errors: [String] = [], fatal: [String] = []
        engine.onJobStarted = { started.append($0.identity) }
        engine.onResult = { job, text, _, parts in
            results.append(job.identity)
            modeByID[job.identity] = text
            if job.chunk.path == "/mixed-batch" {
                precondition(parts == [TranscriptionPart(start: 0.1, end: 0.9, text: "Timed words.")])
            } else { precondition(parts.isEmpty) }
        }
        engine.onJobFailure = { job, _ in failed.append(job.identity) }
        engine.onError = { errors.append($0) }
        engine.onFatalError = { fatal.append($0) }
        let first = job("first", run: "mixed", path: "/mixed-batch")
        let second = job("second", run: "mixed")
        let otherHints = job("other-hints", run: "mixed", context: "a different meeting context")
        let otherRun = job("other-run", run: "different")
        let imported = job("imported", source: "imported")
        let live = job("live")
        engine.enqueue([first, otherHints, second, otherRun, imported, live])
        engine.start()
        await eventually("Batch and priority queue did not drain") { engine.pendingCount == 0 }
        precondition(started == [live, imported, first, second, otherHints, otherRun].map(\.identity))
        precondition(results == [live, imported, first, otherHints, otherRun].map(\.identity))
        precondition([live, imported].allSatisfy { modeByID[$0.identity] == "live:95" })
        precondition(modeByID[first.identity] == "refinement_batch")
        precondition([otherHints, otherRun].allSatisfy { modeByID[$0.identity] == "refinement:95" })
        precondition(failed == [second.identity] && errors.count == 1 && errors[0].contains("one failed") && fatal.isEmpty)
        errors.removeAll()

        let partial = job("first-completes", run: "partial", path: "/partial-batch")
        let remaining = job("retry-after-exit", run: "partial")
        let queued = job("queued-after-exit", run: "different")
        engine.enqueue([partial, remaining, queued])
        await eventually("Clean exit lost unfinished work") { engine.pendingCount == 0 }
        precondition(Array(results.suffix(3)) == [partial, remaining, queued].map(\.identity))
        precondition(Array(started.suffix(4)) == [partial, remaining, remaining, queued].map(\.identity))
        precondition(modeByID[partial.identity] == "refinement_batch" && modeByID[remaining.identity] == "refinement:95")

        let slow = job("slow", run: "cancel", path: "/slow-ignore-term", meetingID: "moved-only-when-idle")
        let slowPeer = job("other-clip", run: "cancel", meetingID: slow.meetingID)
        let survivor = job("survivor")
        engine.enqueue([slow, slowPeer, survivor])
        let stopped = job("stopped", run: "cancel", meetingID: slow.meetingID)
        engine.enqueue([stopped])
        await eventually("Batch did not start") { started.contains(slowPeer.identity) }
        let nextLive = job("live-during-batch")
        engine.enqueue([nextLive])
        engine.cancelRefinement(meetingID: slow.meetingID, runID: "cancel", interruptActive: true)
        precondition(engine.hasPendingWork(for: slow.meetingID), "File moves became possible before the cancelled worker exited")
        await eventually("Cancellation stranded independent work") { engine.pendingCount == 0 }
        precondition(!engine.hasPendingWork(for: slow.meetingID), "File moves stayed blocked after worker exit")
        precondition(results.contains(nextLive.identity) && [slow, slowPeer, stopped].allSatisfy { !results.contains($0.identity) })
        precondition(errors.isEmpty && fatal.isEmpty)

        var pressureReported = false
        let memoryWatch = engine.$memoryGB.sink { if $0 >= Double(engine.currentMemoryLimitBytes) * 0.78 / 1e9 { pressureReported = true } }
        precondition(AppSettings.shared.update { $0.memoryLimitPercent = 90; $0.useForcedAligner = false })
        await eventually("The running worker did not receive the new memory limit") { pressureReported }
        memoryWatch.cancel()
        let backoffA = job("after-pressure-a", run: "backoff")
        let backoffB = job("after-pressure-b", run: "backoff")
        engine.enqueue([backoffA, backoffB])
        await eventually("Single-item backoff did not drain") { engine.pendingCount == 0 }
        precondition([backoffA, backoffB].allSatisfy { modeByID[$0.identity] == "refinement:90" })
        precondition(errors.isEmpty && fatal.isEmpty)
        engine.unload()
        await eventually("Batch worker did not unload") { !engine.hasRunningProcess }
        print("PASS: batch protocol, live/import priority, per-item outcomes, partial exit, cancellation, and live memory backoff")
    }

    @MainActor private static func legacyProtocol() async {
        let engine = TranscriptionEngine()
        var results: [String] = [], failures: [String] = []
        let chunk = AudioChunk(id: "same", source: "microphone", start: 0, end: 1, path: "/unused")
        let first = TranscriptionJob(meetingID: "A", chunk: chunk, language: "", refinementID: "run1")
        let second = TranscriptionJob(meetingID: "B", chunk: chunk, language: "", refinementID: "run2")
        let live = TranscriptionJob(meetingID: "C", chunk: chunk, language: "")
        let importedChunk = AudioChunk(id: "imported-0", source: "imported", start: 0, end: 1, path: "/unused")
        let imported = TranscriptionJob(meetingID: "I", chunk: importedChunk, language: "")
        engine.onError = { failures.append($0) }
        engine.onJobStarted = { job in
            if job.identity == first.identity {
                engine.setRefinementsPaused(true)
                engine.enqueue([imported, live, second]) // duplicate refinement must not duplicate work
            }
        }
        engine.onResult = { job, _, _, parts in precondition(parts.isEmpty); results.append(job.identity) }
        engine.enqueue([first, second]); engine.start(); engine.start()
        for _ in 0..<500 {
            if results.count >= 2 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(failures.isEmpty, failures.joined(separator: "; "))
        precondition(results == [first.identity, live.identity], "Live audio did not preempt the refinement queue: \(results)")
        precondition(engine.pendingCount == 2, "Queued import or refinement lost or duplicated")
        engine.setRefinementsPaused(false)
        for _ in 0..<300 {
            if results.count == 4 && engine.pendingCount == 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(results == [first.identity, live.identity, imported.identity, second.identity])

        let deleted = TranscriptionJob(meetingID: "deleted", chunk: chunk, language: "")
        let deletedRefinement = TranscriptionJob(meetingID: "deleted", chunk: chunk, language: "", refinementID: "deleted-run")
        let survivor = TranscriptionJob(meetingID: "survivor", chunk: chunk, language: "")
        engine.onJobStarted = { job in
            if job.meetingID == "deleted" {
                engine.cancelMeeting("deleted")
                engine.enqueue([deleted, deletedRefinement]) // late retries cannot revive it
            }
        }
        engine.enqueue([deleted, deletedRefinement, survivor])
        for _ in 0..<300 {
            if results.last == survivor.identity && engine.pendingCount == 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(results == [first.identity, live.identity, imported.identity, second.identity, survivor.identity], "Deleted jobs returned or another meeting was cancelled")
        precondition(failures.isEmpty && engine.pendingCount == 0)
        let missing = AudioChunk(id: "missing", source: "system", start: 0, end: 1, path: "/force-error")
        let cancelledError = TranscriptionJob(meetingID: "deleted-error", chunk: missing, language: "")
        let survivor2 = TranscriptionJob(meetingID: "survivor2", chunk: chunk, language: "")
        engine.onJobStarted = { job in
            if job.meetingID == "deleted-error" { engine.cancelMeeting(job.meetingID) }
        }
        engine.enqueue([cancelledError, survivor2])
        for _ in 0..<300 {
            if results.last == survivor2.identity && engine.pendingCount == 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(failures.isEmpty && results.last == survivor2.identity, "Late error from a deleted meeting leaked or blocked other work")

        let slowChunk = AudioChunk(id: "slow", source: "system", start: 0, end: 1, path: "/slow-ignore-term")
        let stopped = TranscriptionJob(meetingID: "stop-run", chunk: slowChunk, language: "", refinementID: "stop-id")
        let queued = TranscriptionJob(meetingID: "stop-run", chunk: chunk, language: "", refinementID: "stop-id")
        let sameMeetingLive = TranscriptionJob(meetingID: "stop-run", chunk: chunk, language: "")
        let otherPass = TranscriptionJob(meetingID: "other-pass", chunk: chunk, language: "", refinementID: "other-id")
        var started: [String] = [], fatalErrors: [String] = []
        engine.onJobStarted = { started.append($0.identity) }
        engine.onFatalError = { fatalErrors.append($0) }
        engine.enqueue([stopped, queued, otherPass])
        for _ in 0..<100 {
            if started.contains(stopped.identity) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(started.contains(stopped.identity))
        try? await Task.sleep(nanoseconds: 100_000_000) // Worker has entered its deliberately blocked inference.
        engine.enqueue([sameMeetingLive])
        engine.cancelRefinement(meetingID: "stop-run", runID: "stop-id", interruptActive: true)
        for _ in 0..<400 {
            if results.contains(otherPass.identity) && engine.pendingCount == 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(!results.contains(stopped.identity) && !results.contains(queued.identity), "Stopped second-pass output leaked")
        precondition(Array(results.suffix(2)) == [sameMeetingLive.identity, otherPass.identity], "Cancellation lost original or unrelated transcription")
        precondition(failures.isEmpty && fatalErrors.isEmpty, "Intentional worker interruption was reported as failure")

        let rapid = TranscriptionJob(meetingID: "rapid", chunk: chunk, language: "", refinementID: "same-run")
        engine.enqueue([rapid])
        precondition(started.contains(rapid.identity))
        engine.cancelRefinement(meetingID: "rapid", runID: "same-run", interruptActive: true)
        engine.enqueue([rapid]); engine.start()
        for _ in 0..<300 {
            if results.contains(rapid.identity) && engine.pendingCount == 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(results.filter { $0 == rapid.identity }.count == 1, "Immediate resume lost or duplicated the interrupted job")
        precondition(failures.isEmpty && fatalErrors.isEmpty)

        let qualityRoot = AppPaths.recordings.appendingPathComponent("quality-fixture")
        let qualityChunk = AudioChunk(id: "quality-success", source: "system", start: 0, end: 1, path: MeetingFiles.chunks(in: qualityRoot).appendingPathComponent("part.wav").path)
        let qualityBad = AudioChunk(id: "quality-failure", source: "system", start: 0, end: 1, path: qualityRoot.appendingPathComponent("system.wav").path)
        let recovered = TranscriptionJob(meetingID: "quality", chunk: qualityChunk, language: "")
        let rejected = TranscriptionJob(meetingID: "quality", chunk: qualityBad, language: "", refinementID: "run")
        var failedIDs: [String] = []
        engine.onJobFailure = { job, _ in failedIDs.append(job.identity) }
        engine.enqueue([recovered, rejected])
        for _ in 0..<300 {
            if failedIDs.contains(rejected.identity) && engine.pendingCount == 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(results.contains(recovered.identity) && !results.contains(rejected.identity), "Quality failure was accepted as a transcript")
        let evidence = try! FileManager.default.contentsOfDirectory(at: MeetingFiles.working(in: qualityRoot).appendingPathComponent("quality"), includingPropertiesForKeys: nil)
        precondition(evidence.count == 2, "Recovered/failed raw attempts were not retained")
        precondition(failedIDs == [rejected.identity] && failures.count == 1)
        failures.removeAll()

        engine.unload()
        for _ in 0..<300 {
            if engine.state == "模型待命" && engine.memoryGB == 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        precondition(!engine.ready && engine.memoryGB == 0, "Repeated start during loading caused an unwanted restart")
        engine.enqueue([rapid]); engine.start()
        engine.cancelRefinement(meetingID: "rapid", runID: "same-run", interruptActive: true)
        for _ in 0..<300 {
            if !engine.hasRunningProcess { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(!engine.hasRunningProcess && engine.pendingCount == 0 && failures.isEmpty, "Stop during model startup left work running")
        engine.terminate()
        print("PASS: real process protocol, live priority, active second-pass interruption, unrelated/live job survival, immediate resume, cancellation during startup, duplicate suppression, meeting cancellation, idle unload")
    }
}
