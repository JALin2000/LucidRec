import Foundation
import Combine
import Darwin

struct TranscriptionPart: Codable, Equatable {
    var start: Double
    var end: Double
    var text: String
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
final class TranscriptionEngine: ObservableObject {
    @Published var state = "模型待命"
    @Published var ready = false
    @Published var pendingCount = 0
    @Published var memoryGB: Double = 0
    @Published var peakGB: Double = 0
    @Published var lastLatency: Double = 0
    @Published private(set) var memoryTestPeakBytes: Double?
    nonisolated static let installedRAM = ProcessInfo.processInfo.physicalMemory
    nonisolated static let bytesPerDisplayGB = 1_073_741_824.0
    nonisolated static func clampMemoryLimitPercent(_ percent: Int) -> Int { min(95, max(50, percent)) }
    nonisolated static func memoryLimitBytes(percent: Int, ramBytes: UInt64 = installedRAM) -> UInt64 {
        ramBytes * UInt64(clampMemoryLimitPercent(percent)) / 100
    }
    nonisolated static func refinementBatchSize(limitBytes: UInt64, variant: ModelVariant) -> Int {
        let baseline = variant == .bf16 ? 5.5 : 3.5
        let headroom = max(0, Double(limitBytes) / bytesPerDisplayGB - baseline)
        if headroom < 3.5 { return 1 }
        if headroom < 8 { return 2 }
        return 3
    }
    var currentMemoryLimitPercent: Int { Self.clampMemoryLimitPercent(AppSettings.shared.options.memoryLimitPercent) }
    var currentMemoryLimitBytes: UInt64 { Self.memoryLimitBytes(percent: currentMemoryLimitPercent) }
    private var memoryGuardMessage: String {
        memoryLimitPauseMessage(percent: currentMemoryLimitPercent)
    }
    var onResult: ((TranscriptionJob, String, String, [TranscriptionPart]) -> Void)?
    var onError: ((String) -> Void)?
    var onJobStarted: ((TranscriptionJob) -> Void)?
    var onJobFailure: ((TranscriptionJob, String) -> Void)?
    var onFatalError: ((String) -> Void)?
    var hasRunningProcess: Bool { process != nil }
    private var process: Process?
    private var input: FileHandle?
    private var queue: [TranscriptionJob] = []
    private var activeBatch: [TranscriptionJob] = []
    private var workerSupportsBatch = false
    private var dynamicBatchCap = 4
    private var workerMemoryLimitPercent = UserOptions().memoryLimitPercent
    private var settingsSubscription: AnyCancellable?
    private var watchdog: Timer?
    private var failure = false
    private var logHandle: FileHandle?
    private var refinementsPaused = false
    private var terminating = false
    private var restartWhenExited = false
    private var interruptingCancelledWork = false
    private var interruptedMeetingID: String?
    private var cancelledRuns: Set<String> = []
    private var cancelledMeetings: Set<String> = []

    init() {
        settingsSubscription = AppSettings.shared.$options.map(\.memoryLimitPercent).removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.checkMemory()
                self?.updateWorkerMemoryLimit()
            }
    }

    func start(testMemory: Bool = false) {
        guard process == nil else {
            if !ready && (failure || input == nil) { restartWhenExited = true }
            return
        }
        failure = false
        terminating = false
        dynamicBatchCap = 4
        peakGB = 0
        memoryTestPeakBytes = nil
        guard FileManager.default.fileExists(atPath: AppPaths.python.path),
              FileManager.default.fileExists(atPath: AppPaths.model.appendingPathComponent("config.json").path) else {
            state = "模型未安装"
            let message = "本地模型或运行环境缺失，请重新安装完整的澄录（LucidRec）应用。"
            onFatalError?(message)
            onError?(message)
            return
        }
        let child = Process(), stdin = Pipe(), stdout = Pipe()
        child.executableURL = AppPaths.python
        child.arguments = ["-B", "-u", AppPaths.worker.path, "--model", AppPaths.model.path]
        if testMemory { child.arguments?.append("--test-memory") }
        child.currentDirectoryURL = AppPaths.dataRoot
        var env = ProcessInfo.processInfo.environment
        env["LOCALVERBATIM_RAM_BYTES"] = String(Self.installedRAM)
        workerMemoryLimitPercent = currentMemoryLimitPercent
        env["LOCALVERBATIM_MEMORY_LIMIT_PERCENT"] = String(workerMemoryLimitPercent)
        env["HF_HUB_OFFLINE"] = "1"
        env["TRANSFORMERS_OFFLINE"] = "1"
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["HF_HOME"] = AppPaths.dataRoot.appendingPathComponent("cache/huggingface", isDirectory: true).path
        child.environment = env
        child.standardInput = stdin
        child.standardOutput = stdout
        let logURL = AppPaths.dataRoot.appendingPathComponent("engine.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        logHandle = try? FileHandle(forWritingTo: logURL)
        child.standardError = logHandle ?? FileHandle.standardError
        state = "正在载入模型…"
        let exitGroup = DispatchGroup()
        exitGroup.enter()
        child.terminationHandler = { _ in exitGroup.leave() }
        do {
            child.qualityOfService = .utility
            try child.run()
            _ = setpriority(PRIO_PROCESS, id_t(child.processIdentifier), 10)
            process = child
            input = stdin.fileHandleForWriting
            exitGroup.enter()
            DispatchQueue(label: "local.verbatim.worker-output").async { [weak self] in
                let reader = stdout.fileHandleForReading
                func deliver(_ line: Data) {
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.process === child else { return }
                            self.receive(line)
                        }
                    }
                }
                var buffer = Data()
                while true {
                    let data = reader.availableData
                    if data.isEmpty { break }
                    buffer.append(data)
                    while let index = buffer.firstIndex(of: 10) {
                        let line = Data(buffer[..<index])
                        buffer.removeSubrange(...index)
                        deliver(line)
                    }
                }
                if !buffer.isEmpty { deliver(buffer) }
                try? reader.close()
                exitGroup.leave()
            }
            // Stdout deliveries and exit cleanup share the main queue's FIFO order.
            exitGroup.notify(queue: .main) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.process === child else { return }
                    let interrupted = self.interruptingCancelledWork
                    self.interruptingCancelledWork = false
                    self.interruptedMeetingID = nil
                    try? self.logHandle?.close()
                    self.logHandle = nil
                    self.process = nil
                    self.input = nil
                    self.ready = false
                    self.workerSupportsBatch = false
                    self.watchdog?.invalidate()
                    self.requeueUnfinishedBatch()
                    self.refreshCount()
                    self.memoryGB = 0
                    if child.terminationStatus != 0 && !self.failure && !self.terminating && !interrupted {
                        self.state = "转写已停止"
                        let message = child.terminationStatus == 75 ? self.memoryGuardMessage :
                            "识别进程退出（\(child.terminationStatus)）。录音和待处理片段已保存，可重试。详情见 engine.log。"
                        self.onFatalError?(message)
                        self.onError?(message)
                    } else if !self.failure {
                        self.state = "模型待命"
                    }
                    if !self.terminating && (self.restartWhenExited || ((child.terminationStatus == 0 || interrupted) && !self.queue.isEmpty)) {
                        self.restartWhenExited = false
                        self.start()
                    }
                }
            }
            // Parent-side check survives a blocked Python inference thread.
            watchdog = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.checkMemory() }
            }
        } catch {
            exitGroup.leave()
            try? logHandle?.close()
            logHandle = nil
            state = "无法启动模型"
            onFatalError?(error.localizedDescription)
            onError?(error.localizedDescription)
        }
    }

    func enqueue(_ jobs: [TranscriptionJob]) {
        for job in jobs where !cancelledMeetings.contains(job.meetingID)
            && !queue.contains(where: { $0.identity == job.identity })
            && !activeBatch.contains(where: { $0.identity == job.identity }) {
            if let run = job.refinementID { cancelledRuns.remove("\(job.meetingID)/\(run)") }
            queue.append(job)
        }
        refreshCount()
        pump()
    }

    private func refreshCount() {
        let count = queue.count + activeBatch.count
        if pendingCount != count { pendingCount = count }
    }

    private func requeueUnfinishedBatch() {
        let queued = Set(queue.map(\.identity))
        queue.insert(contentsOf: activeBatch.filter { !isCancelled($0) && !queued.contains($0.identity) }, at: 0)
        activeBatch.removeAll()
    }

    private func pump() {
        guard ready, activeBatch.isEmpty, !queue.isEmpty, let input, process?.isRunning == true else { return }
        let liveJob = queue.firstIndex { !$0.isRefinement && $0.chunk.source != "imported" }
        let backgroundJob = queue.firstIndex { !$0.isRefinement } ?? queue.indices.first
        guard let index = liveJob ?? (refinementsPaused ? nil : backgroundJob) else {
            state = "后台转写等待录音结束"
            return
        }
        let job = queue.remove(at: index)
        var batch = [job]
        if job.isRefinement && workerSupportsBatch {
            let target = min(dynamicBatchCap, Self.refinementBatchSize(limitBytes: currentMemoryLimitBytes, variant: AppPaths.modelVariant))
            let matches = queue.indices.lazy.filter { index in
                let candidate = self.queue[index]
                return candidate.isRefinement && candidate.meetingID == job.meetingID && candidate.refinementID == job.refinementID
                    && candidate.language == job.language && candidate.vocabulary == job.vocabulary && candidate.context == job.context
            }.prefix(target - 1)
            let indices = Array(matches)
            batch.append(contentsOf: indices.map { queue[$0] })
            for index in indices.reversed() { queue.remove(at: index) }
        }
        activeBatch = batch
        state = batch.count > 1 ? "正在并行二次识别" : job.isRefinement ? "正在二次识别" : "正在转写"
        refreshCount()
        for item in batch {
            guard ready, !activeBatch.isEmpty else { return }
            onJobStarted?(item)
        }
        guard ready, !activeBatch.isEmpty else { return }
        var payload: [String: Any] = ["language": job.language, "vocabulary": job.vocabulary, "context": job.context]
        if job.isRefinement, AppSettings.shared.options.useForcedAligner, let aligner = AppPaths.installedAligner() {
            payload["aligner_path"] = aligner.path
        }
        if batch.count > 1 {
            payload["mode"] = "refinement_batch"
            payload["items"] = batch.map(refinementItem)
        } else if job.isRefinement {
            payload["mode"] = "refinement"
            payload.merge(refinementItem(job)) { _, value in value }
        } else {
            payload["mode"] = "live"
            payload["id"] = job.identity
            payload["path"] = job.chunk.path
        }
        do {
            try write(payload, to: input)
        } catch {
            requeueUnfinishedBatch()
            fail("无法提交音频片段：\(error.localizedDescription)")
        }
    }

    private func refinementItem(_ job: TranscriptionJob) -> [String: Any] {
        ["id": job.identity, "path": job.chunk.path,
         "start_frame": Int64((job.chunk.start * 16_000).rounded()),
         "frame_count": Int64(((job.chunk.end - job.chunk.start) * 16_000).rounded())]
    }

    private func write(_ payload: [String: Any], to input: FileHandle) throws {
        var data = try JSONSerialization.data(withJSONObject: payload)
        data.append(10)
        try input.write(contentsOf: data)
    }

    private func updateWorkerMemoryLimit() {
        let percent = currentMemoryLimitPercent
        // Older workers treat unknown commands as transcription jobs.
        guard ready, workerSupportsBatch, percent != workerMemoryLimitPercent,
              let input, process?.isRunning == true else { return }
        do {
            try write(["command": "set_memory_limit", "percent": percent], to: input)
            workerMemoryLimitPercent = percent
        } catch {
            // The parent keeps enforcing the limit until the worker exits.
        }
    }

    private func receive(_ line: Data) {
        guard !interruptingCancelledWork else { return }
        guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let type = event["type"] as? String else { return }
        if let bytes = event["bytes"] as? Double { observeMemory(bytes) }
        if let bytes = event["peak"] as? Double { peakGB = max(peakGB, bytes / 1e9) }
        let id = event["id"] as? String
        let index = id.flatMap { id in activeBatch.firstIndex { $0.identity == id } }
        if let job = index.map({ activeBatch[$0] }), !isCancelled(job),
           let evidence = event["quality"] as? [String: Any] {
            do {
                let folder = MeetingFiles.qualityFolder(audio: URL(fileURLWithPath: job.chunk.path), refined: job.isRefinement)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let name = MeetingFiles.safeIdentifier(job.chunk.id) + "-" + UUID().uuidString + ".json"
                try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
                    .write(to: folder.appendingPathComponent(name), options: .withoutOverwriting)
            } catch { onError?("无法保存识别重试记录：\(error.localizedDescription)") }
        }
        switch type {
        case "ready":
            workerSupportsBatch = event["supports_batch"] as? Bool ?? false
            ready = true
            state = "模型已就绪"
            updateWorkerMemoryLimit()
            pump()
        case "memory_test":
            memoryTestPeakBytes = event["peak"] as? Double
        case "status": state = event["message"] as? String ?? state
        case "result":
            guard let index else { return }
            let job = activeBatch.remove(at: index)
            lastLatency = event["seconds"] as? Double ?? 0
            if !isCancelled(job) {
                let parts = (event["parts"] as? [[String: Any]] ?? []).compactMap { item -> TranscriptionPart? in
                    guard let start = item["start"] as? Double, start.isFinite,
                          let end = item["end"] as? Double, end.isFinite,
                          let text = item["text"] as? String else { return nil }
                    return TranscriptionPart(start: start, end: end, text: text)
                }
                onResult?(job, event["text"] as? String ?? "", event["language"] as? String ?? "", parts)
            }
            finishItem()
        case "error":
            let message = event["message"] as? String ?? "未知转写错误"
            if event["fatal"] as? Bool == true { fail(message) }
            else {
                // Leave this chunk incomplete in the manifest for an explicit retry.
                guard let index = index ?? (id == nil && activeBatch.count == 1 ? 0 : nil) else { return }
                let job = activeBatch.remove(at: index)
                if !isCancelled(job) {
                    onJobFailure?(job, message)
                    onError?("某个片段转写失败：\(message)。原始音频仍在，稍后可继续转写。")
                }
                finishItem()
            }
        default: break
        }
    }

    private func finishItem() {
        refreshCount()
        if activeBatch.isEmpty && ready {
            state = "模型已就绪"
            pump()
        }
    }

    private func observeMemory(_ bytes: Double) {
        if bytes >= Double(currentMemoryLimitBytes) * 0.78 { dynamicBatchCap = 1 }
        memoryGB = bytes / 1e9
    }

    private func checkMemory() {
        guard !failure, let process, process.isRunning else { return }
        var usage = rusage_info_v2()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(process.processIdentifier, RUSAGE_INFO_V2, $0) }
        }
        guard status == 0 else { return }
        observeMemory(Double(usage.ri_phys_footprint))
        peakGB = max(peakGB, memoryGB)
        if usage.ri_phys_footprint >= currentMemoryLimitBytes { fail(memoryGuardMessage) }
    }

    private func fail(_ message: String) {
        guard !failure else { return }
        failure = true
        ready = false
        state = "转写已停止"
        onFatalError?(message)
        if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
        onError?(message)
    }

    func unload() {
        guard activeBatch.isEmpty && queue.isEmpty else { return }
        ready = false
        try? input?.write(contentsOf: Data("{\"command\":\"shutdown\"}\n".utf8))
        try? input?.close()
        input = nil
    }

    func terminate() {
        terminating = true
        restartWhenExited = false
        watchdog?.invalidate()
        if let process, process.isRunning { process.terminate() }
    }

    func setRefinementsPaused(_ paused: Bool) { refinementsPaused = paused; pump() }

    func cancelRefinement(meetingID: String, runID: String, interruptActive: Bool = false) {
        cancelledRuns.insert("\(meetingID)/\(runID)")
        let matches: (TranscriptionJob) -> Bool = { $0.meetingID == meetingID && $0.refinementID == runID }
        queue.removeAll(where: matches)
        if interruptActive,
           (activeBatch.contains(where: matches) || activeBatch.isEmpty && queue.isEmpty),
           let child = process {
            // Drop the interrupted run's items so it can be enqueued again immediately.
            interruptingCancelledWork = true
            if activeBatch.contains(where: matches) { interruptedMeetingID = meetingID }
            activeBatch.removeAll(where: matches)
            ready = false
            try? input?.close(); input = nil
            if child.isRunning { child.terminate() }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.process === child, self.interruptingCancelledWork, child.isRunning else { return }
                kill(child.processIdentifier, SIGKILL)
            }
        }
        refreshCount()
    }

    func hasPendingWork(for meetingID: String) -> Bool {
        interruptedMeetingID == meetingID ||
            queue.contains { $0.meetingID == meetingID } || activeBatch.contains { $0.meetingID == meetingID }
    }

    func cancelMeeting(_ meetingID: String) {
        cancelledMeetings.insert(meetingID)
        queue.removeAll { $0.meetingID == meetingID }
        // The current bounded inference may finish; its result/error is ignored
        // and it cannot be requeued on process exit. Other meetings keep running.
        refreshCount()
    }

    private func isCancelled(_ job: TranscriptionJob) -> Bool {
        if cancelledMeetings.contains(job.meetingID) { return true }
        guard let run = job.refinementID else { return false }
        return cancelledRuns.contains("\(job.meetingID)/\(run)")
    }
}
