import Foundation
import Combine

@MainActor
final class ModelManager: ObservableObject {
    @Published private(set) var installed: Set<ModelVariant> = []
    @Published private(set) var activeVariant = AppPaths.modelVariant
    @Published private(set) var downloadingVariant: ModelVariant?
    @Published private(set) var alignerInstalled = false
    @Published private(set) var downloadingAligner = false
    @Published private(set) var lastDownloadWasAligner = false
    @Published private(set) var downloadHost: String?
    var available: Bool { installed.contains(activeVariant) }
    @Published private(set) var busy = false
    @Published private(set) var fraction: Double = 0
    @Published private(set) var phase = "idle"
    @Published private(set) var error: String?
    var onReady: (() -> Void)?
    private var process: Process?
    private var paused = false
    private var log: FileHandle?

    init() { refresh() }
    func refresh() {
        installed = Set(ModelVariant.allCases.filter { AppPaths.installedModel($0) != nil })
        activeVariant = AppPaths.modelVariant
        alignerInstalled = AppPaths.installedAligner() != nil
    }
    var status: String {

        switch phase {
        case "downloading": return tr("正在下载模型", "Downloading model")
        case "verifying": return tr("正在校验模型", "Verifying model")
        case "paused": return tr("下载已暂停，可继续", "Download paused; ready to resume")
        case "failed": return tr("模型安装未完成", "Model installation incomplete")
        default: return available ? tr("本地模型已安装", "Local model installed") : tr("选择本地识别模型", "Choose a local model")
        }
    }
    func start(_ variant: ModelVariant) {
        guard process == nil, !busy, !installed.contains(variant) else { return }
        lastDownloadWasAligner = false
        let hadActiveModel = available
        // Installing an alternative must not change the model used by a
        // running worker, including legacy users without a saved choice.
        if hadActiveModel && AppSettings.shared.options.modelVariant == nil,
           !AppSettings.shared.update({ $0.modelVariant = activeVariant }) {
            error = AppSettings.shared.error
            return
        }
        startDownload(variant: variant, key: variant.rawValue, directory: variant.directory, bytes: variant.downloadBytes)
    }

    func startAligner() {
        guard process == nil, !busy, !alignerInstalled else { return }
        lastDownloadWasAligner = true
        startDownload(variant: nil, key: AlignerModel.variantKey, directory: AlignerModel.directory, bytes: AlignerModel.downloadBytes)
    }

    func removeAligner() {
        guard process == nil, !busy else { return }
        lastDownloadWasAligner = true
        error = nil
        do {
            let cache = AppSettings.shared.modelCacheDirectory
            for name in [AlignerModel.directory, ".download-" + AlignerModel.directory] {
                let folder = cache.appendingPathComponent(name, isDirectory: true)
                if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
            }
            phase = "idle"
        } catch {
            self.error = error.localizedDescription
        }
        refresh()
    }

    private func startDownload(variant: ModelVariant?, key: String, directory: String, bytes: Int64) {
        let hadActiveModel = available
        fraction = 0; downloadHost = nil; error = nil
        do {
            try FileManager.default.createDirectory(at: AppPaths.dataRoot, withIntermediateDirectories: true)
            let destination = AppSettings.shared.modelCacheDirectory
            let staging = destination.appendingPathComponent(".download-" + directory)
            let resumed = FileManager.default.fileExists(atPath: staging.path)
            try StorageMigration.checkWritable(destination, minimumFreeBytes: resumed ? 50_000_000 : bytes + 150_000_000)
            let worker = AppPaths.root.appendingPathComponent("engine/manage_model.py")
            let child = Process(), output = Pipe()
            child.executableURL = AppPaths.python
            child.arguments = ["-B", "-u", worker.path, "--destination", destination.path, "--variant", key,
                               "--download-source", AppSettings.shared.options.modelDownloadSource.rawValue]
            var env = ProcessInfo.processInfo.environment
            env["HF_HUB_OFFLINE"] = "0"; env["HF_HUB_DISABLE_TELEMETRY"] = "1"; env["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
            env["HF_HOME"] = AppPaths.dataRoot.appendingPathComponent("cache/model-download").path
            env["PYTHONDONTWRITEBYTECODE"] = "1"; env.removeValue(forKey: "HF_TOKEN")
            child.environment = env; child.standardOutput = output
            let logURL = AppPaths.dataRoot.appendingPathComponent("model-download.log")
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            log = try FileHandle(forWritingTo: logURL); child.standardError = log
            let exitGroup = DispatchGroup()
            exitGroup.enter()
            child.terminationHandler = { _ in exitGroup.leave() }
            downloadingVariant = variant
            downloadingAligner = variant == nil
            paused = false; phase = "downloading"; busy = true
            do { try child.run() }
            catch { exitGroup.leave(); throw error }
            process = child
            exitGroup.enter()
            DispatchQueue(label: "local.verbatim.model-download").async { [weak self] in
                let reader = output.fileHandleForReading
                func deliver(_ line: Data) {
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.process === child,
                                  let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
                            if let phase = event["phase"] as? String { self.phase = phase }
                            if let fraction = event["fraction"] as? Double { self.fraction = fraction }
                            if let endpoint = event["endpoint"] as? String { self.downloadHost = URL(string: endpoint)?.host }
                            if let message = event["message"] as? String { self.error = message }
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
            exitGroup.notify(queue: .main) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.process === child else { return }
                    try? self.log?.close()
                    self.log = nil
                    self.process = nil
                    self.busy = false
                    self.downloadingVariant = nil
                    self.downloadingAligner = false
                    self.refresh()
                    let installed = variant.map { self.installed.contains($0) } ?? self.alignerInstalled
                    if child.terminationStatus == 0 && installed {
                        self.phase = "idle"
                        if variant != nil && !hadActiveModel && self.available { self.onReady?() }
                    } else if self.paused {
                        self.phase = "paused"
                    } else {
                        self.phase = "failed"
                        if self.error == nil { self.error = tr("模型安装未完成。可以重试。", "Model installation did not finish. You can retry.") }
                    }
                }
            }
        } catch {
            try? self.log?.close()
            self.log = nil
            busy = false
            downloadingVariant = nil
            downloadingAligner = false
            phase = "failed"
            self.error = error.localizedDescription
        }
    }
    func pause() { guard let process else { return }; paused = true; process.terminate() }
}
