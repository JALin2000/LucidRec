import Foundation
import Combine
@preconcurrency import AVFoundation
import AudioToolbox
import ScreenCaptureKit
import CoreMedia
import CoreGraphics
import UniformTypeIdentifiers

/// A short, on-disk ASR input. Times refer to the shared recording timeline.
struct AudioChunk: Codable, Sendable, Identifiable {
    let id: String
    let source: String
    let start: Double
    let end: Double
    let path: String
}

/// Capture and crash recovery inspect identical quantized samples, ensuring
/// that a pause produces the same chunk IDs before and after an interruption.
enum AudioWindowing {
    static let maximumFrames = 288_000 // 18 seconds at 16 kHz
    static let defaultOverlap = 12_000
    struct Boundary {
        let frames: Int
        let overlap: Int
        var advance: Int { frames - overlap }
    }

    static func pcm16(_ samples: [Float]) -> Data {
        let pcm = samples.map { sample -> Int16 in
            let finite = sample.isFinite ? sample : 0
            return Int16((max(-1, min(1, finite)) * 32767).rounded()).littleEndian
        }
        return pcm.withUnsafeBytes { Data($0) }
    }

    static func boundary(pcm16 data: Data) -> Boundary {
        let count = min(maximumFrames, data.count / 2)
        let fallback = Boundary(frames: count, overlap: min(defaultOverlap, max(0, count - 1)))
        guard count == maximumFrames else { return fallback }
        let analysisFrames = 160 // 10 ms; integer PCM makes recovery deterministic
        let minimumGap = 9_600 // 0.6 seconds
        let minimumEnd = 96_000 // 6 seconds
        var gapStart: Int?
        var chosen: Boundary?
        func considerGap(ending end: Int) {
            guard let start = gapStart, end - start >= minimumGap, end >= minimumEnd else { return }
            let gap = end - start
            let overlap = gap >= defaultOverlap ? defaultOverlap : min(defaultOverlap, gap * 9 / 10)
            chosen = Boundary(frames: end, overlap: overlap)
        }
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for block in stride(from: 0, to: count, by: analysisFrames) {
                let end = min(count, block + analysisFrames)
                var energy: Int64 = 0
                var peak = 0
                for frame in block..<end {
                    let raw = UInt16(bytes[frame * 2]) | UInt16(bytes[frame * 2 + 1]) << 8
                    let sample = Int(Int16(bitPattern: raw))
                    energy += Int64(sample * sample)
                    peak = max(peak, abs(sample))
                }
                // RMS <= -54 dBFS and peak <= -40 dBFS: a conservative pause,
                // not a speech detector. The original audio is always retained.
                let quiet = energy <= Int64(end - block) * 65 * 65 && peak <= 328
                if quiet {
                    if gapStart == nil { gapStart = block }
                } else {
                    considerGap(ending: block)
                    gapStart = nil
                }
            }
        }
        considerGap(ending: count)
        return chosen ?? fallback
    }
}

private enum CaptureError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

/// Routes microphone-only recordings through AVFoundation. ScreenCaptureKit
/// handles system audio and keeps both tracks synchronized in dual-source mode.
@MainActor
final class AudioCapture: ObservableObject {
    @Published private(set) var micLevel: Double = 0
    @Published private(set) var systemLevel: Double = 0
    /// Frames actually delivered by the capture APIs; padding never increments these.
    @Published private(set) var micFrames: Int64 = 0
    @Published private(set) var systemFrames: Int64 = 0
    @Published private(set) var isRecording = false
    @Published private(set) var error: String?
    @Published private(set) var warning: String?

    private var stream: SCStream?
    private var captureSession: AVCaptureSession?
    private var captureSessionQueue: DispatchQueue?
    private var runtimeErrorObserver: NSObjectProtocol?
    private var sink: CaptureSink?
    private var isStarting = false
    private var stopTask: Task<Void, Never>?
    private var sessionID: UUID?
    private var deviceTimer: Timer?
    private var selectedMicrophoneID = ""
    private var followsDefault = true
    @Published private(set) var microphoneName = ""

    func cancelPendingStart() { if isStarting { sessionID = nil } }

    func start(directory: URL, microphoneID: String = "", sources: CaptureSourceMode = .both,
               includeOwnAudio: Bool = false, resumeAtFrame: Int64? = nil,
               onChunk: @escaping (AudioChunk) -> Void) async throws {
        guard !isRecording, !isStarting, stopTask == nil else {
            throw CaptureError.message("录音已经开始，请先结束当前会议。")
        }
        isStarting = true
        let attempt = UUID()
        sessionID = attempt
        error = nil
        warning = nil
        micFrames = 0
        systemFrames = 0
        microphoneName = ""
        defer { isStarting = false }

        do {
            let microphone = sources.includesMicrophone ? try await resolveMicrophone(microphoneID, attempt: attempt) : nil
            let configuration = sources.includesSystem
                ? try await screenAudioConfiguration(microphone: microphone, includeOwnAudio: includeOwnAudio, attempt: attempt)
                : nil
            let newSink = try CaptureSink(directory: directory, sources: sources, resumeAtFrame: resumeAtFrame)
            configureCallbacks(for: newSink, onChunk: onChunk)
            sink = newSink
            if let (filter, configuration) = configuration {
                let newStream = SCStream(filter: filter, configuration: configuration, delegate: newSink)
                try newStream.addStreamOutput(newSink, type: .audio, sampleHandlerQueue: newSink.queue)
                if sources.includesMicrophone {
                    try newStream.addStreamOutput(newSink, type: .microphone, sampleHandlerQueue: newSink.queue)
                }
                stream = newStream
                newSink.setOriginToNow()
                try await boundedOperation(seconds: 15, message: Self.startTimeout) {
                    try await newStream.startCapture()
                    if self.sessionID != attempt || Task.isCancelled {
                        try? await newStream.stopCapture()
                        throw CancellationError()
                    }
                }
            } else if let microphone {
                try await startMicrophoneCapture(microphone, sink: newSink)
            }
            try Task.checkCancellation()
            guard sessionID == attempt else { throw CancellationError() }
            if let error { throw CaptureError.message(error) }
            isRecording = true
            if sources.includesMicrophone {
                deviceTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.sessionID == attempt else { return }
                        self.checkDevice()
                    }
                }
            }
        } catch {
            sessionID = nil
            if !(error is CancellationError) { self.error = error.localizedDescription }
            try? await stopBackend(timeout: 4)
            await sink?.finish(padToNow: false)
            sink = nil
            isRecording = false
            micLevel = 0
            systemLevel = 0
            throw error
        }
    }

    private static var startTimeout: String {
        tr("音频设备启动超时，请检查设备和权限后重试。", "The audio device did not start in time. Check the device and permissions, then retry.")
    }

    private func resolveMicrophone(_ microphoneID: String, attempt: UUID) async throws -> AVCaptureDevice {
        let allowed = try await boundedOperation(seconds: 30, message: tr("麦克风授权等待超时。请完成系统授权后重试，或打开设置检查权限。", "Microphone permission timed out. Complete the system prompt, then retry or check permissions in Settings.")) {
            await AVCaptureDevice.requestAccess(for: .audio)
        }
        try Task.checkCancellation()
        guard sessionID == attempt else { throw CancellationError() }
        guard allowed else {
            throw CaptureError.message("请在系统设置 → 隐私与安全性 → 麦克风中允许澄录（LucidRec），然后重新开始录音。")
        }
        let selectedDevice = microphoneID.isEmpty ? AVCaptureDevice.default(for: .audio) : AVCaptureDevice(uniqueID: microphoneID)
        guard let microphone = selectedDevice, microphone.isConnected else {
            throw CaptureError.message("没有找到可用的麦克风。请在系统设置 → 声音 → 输入中选择输入设备。")
        }
        microphoneName = microphone.localizedName
        selectedMicrophoneID = microphone.uniqueID
        followsDefault = microphoneID.isEmpty
        return microphone
    }

    private func screenAudioConfiguration(microphone: AVCaptureDevice?, includeOwnAudio: Bool, attempt: UUID) async throws -> (SCContentFilter, SCStreamConfiguration) {
        let content = try await boundedOperation(seconds: 25, message: tr("系统音频授权等待超时。请在设置中检查屏幕与系统音频录制权限，然后重试。", "System audio permission timed out. Check Screen & System Audio Recording in Settings, then retry.")) {
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }
        try Task.checkCancellation()
        guard sessionID == attempt else { throw CancellationError() }
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw CaptureError.message("没有可用的显示器，无法建立电脑音频采集。")
        }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(seconds: 1, preferredTimescale: 60)
        configuration.queueDepth = 3
        configuration.showsCursor = false
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = !includeOwnAudio
        configuration.sampleRate = 16_000
        configuration.channelCount = 1
        configuration.captureMicrophone = microphone != nil
        if let microphone { configuration.microphoneCaptureDeviceID = microphone.uniqueID }
        return (filter, configuration)
    }

    private func startMicrophoneCapture(_ microphone: AVCaptureDevice, sink: CaptureSink) async throws {
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: microphone)
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input) else {
            throw CaptureError.message(tr("无法连接所选麦克风。请检查输入设备后重试。", "Could not connect the selected microphone. Check the input device and retry."))
        }
        session.addInput(input)
        guard session.canAddOutput(output) else {
            throw CaptureError.message(tr("无法建立麦克风音频输出。", "Could not set up microphone audio output."))
        }
        output.audioSettings = nil // Keep the device's channels for downmixing.
        output.setSampleBufferDelegate(sink, queue: sink.queue)
        session.addOutput(output)

        // Serialize start and stop on a queue owned by this session. A stop
        // requested after a start timeout still runs when startRunning returns.
        let queue = DispatchQueue(label: "LocalVerbatim.capture.microphone", qos: .userInitiated)
        captureSession = session
        captureSessionQueue = queue
        runtimeErrorObserver = NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                                                      object: session, queue: nil) { [weak sink] notification in
            let failure = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
            sink?.fail(failure ?? CaptureError.message(tr("麦克风采集发生错误。", "Microphone capture encountered an error.")))
        }
        sink.setOriginToNow()
        try await boundedOperation(seconds: 15, message: Self.startTimeout) {
            let running = await withCheckedContinuation { continuation in
                queue.async {
                    session.startRunning()
                    continuation.resume(returning: session.isRunning)
                }
            }
            guard running else {
                throw CaptureError.message(tr("无法启动麦克风录音。请检查设备和权限后重试。", "Could not start microphone recording. Check the device and permissions, then retry."))
            }
        }
    }

    private func configureCallbacks(for sink: CaptureSink, onChunk: @escaping (AudioChunk) -> Void) {
        sink.onChunk = { chunk in DispatchQueue.main.async { onChunk(chunk) } }
        sink.onLevel = { [weak self, weak sink] source, level in
            DispatchQueue.main.async {
                guard let self, let sink, self.sink === sink else { return }
                if source == "microphone" { self.micLevel = level }
                else { self.systemLevel = level }
            }
        }
        sink.onFrames = { [weak self, weak sink] source, frames in
            DispatchQueue.main.async {
                guard let self, let sink, self.sink === sink else { return }
                if source == "microphone" { self.micFrames = frames }
                else { self.systemFrames = frames }
            }
        }
        sink.onWarning = { [weak self, weak sink] warning in
            DispatchQueue.main.async {
                guard let self, let sink, self.sink === sink else { return }
                self.warning = warning
            }
        }
        sink.onFailure = { [weak self, weak sink] failure in
            DispatchQueue.main.async {
                guard let self, let sink, self.sink === sink else { return }
                self.error = "录音已停止：\(failure.localizedDescription)"
                if self.isRecording && self.stopTask == nil {
                    Task {
                        if self.sink === sink { await self.stop() }
                    }
                }
            }
        }
    }

    private func stopBackend(timeout: Double) async throws {
        if let runtimeErrorObserver { NotificationCenter.default.removeObserver(runtimeErrorObserver) }
        runtimeErrorObserver = nil
        defer {
            stream = nil
            captureSession = nil
            captureSessionQueue = nil
        }
        let message = tr("停止音频设备超时，已保存收到的录音。", "Stopping the audio device timed out; received audio is saved.")
        if let stream {
            try await boundedOperation(seconds: timeout, message: message) { try await stream.stopCapture() }
        } else if let captureSession, let captureSessionQueue {
            try await boundedOperation(seconds: timeout, message: message) {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    captureSessionQueue.async {
                        if captureSession.isRunning { captureSession.stopRunning() }
                        continuation.resume()
                    }
                }
            }
        }
    }

    /// Drains the audio callback queue and delivers final chunks before returning.
    func stop() async {
        if let stopTask { await stopTask.value; return }
        guard !isStarting, sink != nil else { return }
        let task = Task { await finishRecording() }
        stopTask = task
        await task.value
        stopTask = nil
    }

    private func finishRecording() async {
        sessionID = nil
        deviceTimer?.invalidate()
        deviceTimer = nil
        let stoppedAt = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        do { try await stopBackend(timeout: 8) }
        catch { if self.error == nil { self.error = error.localizedDescription } }
        await sink?.finish(padToNow: true, stoppedAt: stoppedAt)
        sink = nil
        isRecording = false
        micLevel = 0
        systemLevel = 0
    }

    private func checkDevice() {
        guard isRecording else { return }
        if AVCaptureDevice(uniqueID: selectedMicrophoneID)?.isConnected != true {
            warning = tr("麦克风已断开。请结束录音并重新选择输入设备。", "The microphone was disconnected. Stop recording and select an input device again.")
        } else if followsDefault && AVCaptureDevice.default(for: .audio)?.uniqueID != selectedMicrophoneID {
            warning = tr("系统默认麦克风已改变。本场仍使用：", "The default microphone changed. This recording is still using: ") + microphoneName
        }
    }
}

private final class CaptureSink: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "LocalVerbatim.capture.audio", qos: .userInitiated)
    var onChunk: ((AudioChunk) -> Void)?
    var onLevel: ((String, Double) -> Void)?
    var onFrames: ((String, Int64) -> Void)?
    var onFailure: ((Error) -> Void)?
    var onWarning: ((String?) -> Void)?
    private var tracks: [String: CaptureTrack] = [:]
    private var inactiveArchives: [PCM16WaveWriter] = []
    private let baseFrame: Int64
    private let isResuming: Bool
    private var origin = 0.0
    private var finished = false
    private var failed = false
    private var microphoneWatchdog: DispatchSourceTimer?
    private var lastMicSignal = 0.0
    private var quietMicWarning = false

    init(directory: URL, sources: CaptureSourceMode, resumeAtFrame: Int64? = nil) throws {
        baseFrame = max(0, resumeAtFrame ?? 0)
        isResuming = resumeAtFrame != nil
        super.init()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let chunkDirectory = MeetingFiles.chunks(in: directory)
        try FileManager.default.createDirectory(at: chunkDirectory, withIntermediateDirectories: true)
        do {
            for source in sources.sources {
                tracks[source] = try CaptureTrack(source: source, directory: directory, chunks: chunkDirectory,
                                                  baseFrame: baseFrame, appendExisting: isResuming)
            }
            if isResuming {
                for source in CaptureSourceMode.both.sources where tracks[source] == nil {
                    let url = directory.appendingPathComponent("\(source).wav")
                    if FileManager.default.fileExists(atPath: url.path) {
                        inactiveArchives.append(try PCM16WaveWriter(url: url, appendIfExists: true))
                    }
                }
            }
        } catch {
            for track in tracks.values { try? track.rollbackToInitial() }
            // Inactive archives have not received any padding yet.
            throw error
        }
    }

    func setOriginToNow() {
        // Called before capture starts, before callbacks can enter the queue.
        origin = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        guard tracks["microphone"] != nil else { return }
        let watchdog = DispatchSource.makeTimerSource(queue: queue)
        watchdog.schedule(deadline: .now() + 5, repeating: 1)
        watchdog.setEventHandler { [weak self] in
            guard let self, !self.finished, !self.failed, let mic = self.tracks["microphone"] else { return }
            let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            if mic.receivedFrames == 0 || now - mic.lastReceivedTime > 5 {
                self.failed = true
                let message = self.tracks["system"] != nil
                    ? "麦克风没有传入音频数据。请检查系统输入设备和麦克风权限后重新录音；电脑音频已保留。"
                    : tr("麦克风没有传入音频数据。请检查系统输入设备和麦克风权限后重新录音。", "No microphone audio arrived. Check the input device and microphone permission, then retry.")
                self.onFailure?(CaptureError.message(message))
            } else if now - max(self.origin, self.lastMicSignal) >= 8 && !self.quietMicWarning {
                self.quietMicWarning = true
                self.onWarning?("麦克风持续没有声音。使用 MacBook 内置麦克风时请打开屏幕上盖，并检查静音和输入设备。录音仍在继续。")
            }
        }
        microphoneWatchdog = watchdog
        watchdog.resume()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .audio: handleSampleBuffer(sampleBuffer, source: "system")
        case .microphone: handleSampleBuffer(sampleBuffer, source: "microphone")
        default: break
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        handleSampleBuffer(sampleBuffer, source: "microphone")
    }

    func handleSampleBuffer(_ sampleBuffer: CMSampleBuffer, source: String) {
        guard !finished, !failed, sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let track = tracks[source] else { return }
        do {
            let samples = try track.convert(sampleBuffer, averagingChannels: source == "microphone")
            guard !samples.isEmpty else { return }
            let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
            let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            track.receivedFrames += Int64(samples.count)
            track.lastReceivedTime = now
            if source == "microphone" && samples.contains(where: { abs($0) > 0.0001 }) {
                lastMicSignal = now
                if quietMicWarning { quietMicWarning = false; onWarning?(nil) }
            }
            // Use host-clock timestamps when available. The fallback protects
            // file sizes if a driver uses another clock or supplies bad timestamps.
            let timestamp = presentationTime.isFinite && abs(presentationTime - now) < 5
                ? presentationTime : now - Double(samples.count) / CaptureTrack.rate
            try track.append(samples, at: max(0, timestamp - origin), onChunk: { self.onChunk?($0) })
            if now - track.lastMeterUpdate >= 0.08 {
                track.lastMeterUpdate = now
                let rms = sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
                let decibels = 20 * log10(max(rms, 0.000_001))
                onLevel?(source, min(1, max(0, (decibels + 60) / 60)))
                onFrames?(source, track.receivedFrames)
            }
        } catch {
            failed = true
            onFailure?(error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        fail(error)
    }

    func fail(_ error: Error) {
        queue.async {
            guard !self.finished, !self.failed else { return }
            self.failed = true
            self.onFailure?(error)
        }
    }

    func finish(padToNow: Bool, stoppedAt: Double? = nil) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if !self.finished {
                    self.finished = true
                    self.microphoneWatchdog?.cancel()
                    self.microphoneWatchdog = nil
                    let ending = max(0, (stoppedAt ?? CMClockGetTime(CMClockGetHostTimeClock()).seconds) - self.origin)
                    if padToNow, !self.failed, ending > 2, let microphone = self.tracks["microphone"], microphone.receivedFrames == 0 {
                        self.failed = true
                        let message = self.tracks["system"] != nil
                            ? "本次录音没有收到麦克风数据，电脑音频已保留。请检查输入设备与麦克风权限。"
                            : tr("本次录音没有收到麦克风数据。请检查输入设备与麦克风权限。", "This recording received no microphone data. Check the input device and microphone permission.")
                        self.onFailure?(CaptureError.message(message))
                    }
                    if !padToNow && self.tracks.values.allSatisfy({ $0.receivedFrames == 0 }) {
                        for track in self.tracks.values {
                            do { try track.rollbackToInitial() }
                            catch { self.onFailure?(error) }
                        }
                    } else {
                        self.finishTracks(padTo: padToNow && !self.failed
                            ? self.baseFrame + Int64((ending * CaptureTrack.rate).rounded()) : nil)
                    }
                    self.tracks.removeAll()
                    self.inactiveArchives.removeAll()
                }
                // Main-queue FIFO guarantees final chunk delivery before stop()
                // returns to its caller and marks the meeting finished.
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    private func finishTracks(padTo target: Int64?) {
        let deliver: (AudioChunk) -> Void = { self.onChunk?($0) }
        // Draining a resampler can extend a track past the stop timestamp.
        // Align all archives to the longest track after those samples arrive.
        var finalFrame = target ?? baseFrame
        for track in tracks.values {
            onFrames?(track.source, track.receivedFrames)
            do { try track.flushConverter(onChunk: deliver) }
            catch { onFailure?(error) }
            finalFrame = max(finalFrame, track.writtenFrames)
        }
        for archive in inactiveArchives { finalFrame = max(finalFrame, archive.frameCount) }
        for track in tracks.values {
            do { try track.finish(padTo: target != nil || isResuming ? finalFrame : nil, onChunk: deliver) }
            catch { onFailure?(error) }
        }
        for archive in inactiveArchives {
            do {
                try archive.padSilence(frames: finalFrame - archive.frameCount)
                try archive.close()
            } catch { onFailure?(error) }
        }
    }
}

private final class CaptureTrack {
    static let rate = 16_000.0
    private static let windowFrames = 288_000 // 18 seconds
    private static let overlapFrames = 12_000 // 0.75 seconds
    let source: String
    let chunks: URL
    private let archive: PCM16WaveWriter
    private let baseFrame: Int64
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var floatConverter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var rolling: [Float] = []
    private var rollingStart: Int64 = 0
    private(set) var writtenFrames: Int64 = 0
    private var lastEmittedEnd: Int64 = 0
    var lastMeterUpdate: Double = 0
    var lastReceivedTime: Double = 0
    var receivedFrames: Int64 = 0

    init(source: String, directory: URL, chunks: URL, baseFrame: Int64 = 0, appendExisting: Bool = false) throws {
        self.source = source
        self.chunks = chunks
        archive = try PCM16WaveWriter(url: directory.appendingPathComponent("\(source).wav"), appendIfExists: appendExisting)
        writtenFrames = archive.frameCount
        self.baseFrame = max(baseFrame, writtenFrames)
        do { try archive.padSilence(frames: self.baseFrame - writtenFrames) }
        catch {
            try? archive.rollbackToInitial()
            throw error
        }
        writtenFrames = self.baseFrame
        rollingStart = self.baseFrame
        lastEmittedEnd = self.baseFrame
        rolling.reserveCapacity(Self.windowFrames + 8_192)
    }

    func convert(_ sampleBuffer: CMSampleBuffer, averagingChannels: Bool = false) throws -> [Float] {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            throw CaptureError.message("音频设备没有提供有效的 PCM 格式。")
        }
        let format: AVAudioFormat
        if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
           asbd.pointee.mChannelsPerFrame > 2, CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: nil) == nil,
           let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | asbd.pointee.mChannelsPerFrame),
           let discreteFormat = AVAudioFormat(streamDescription: asbd, channelLayout: layout) {
            // Preserve every input channel when a multichannel device omits speaker labels.
            format = discreteFormat
        } else if let describedFormat = AVAudioFormat(cmAudioFormatDescription: description) as AVAudioFormat? {
            format = describedFormat
        } else {
            throw CaptureError.message("音频设备没有提供有效的 PCM 格式。")
        }
        var requiredSize = 0
        var retainedBlock: CMBlockBuffer?
        let sizingStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &requiredSize, bufferListOut: nil,
            bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment), blockBufferOut: &retainedBlock)
        guard requiredSize > 0, sizingStatus == noErr || sizingStatus == kCMSampleBufferError_ArrayTooSmall else {
            throw CaptureError.message("无法读取音频缓冲区（\(sizingStatus)）。")
        }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: requiredSize, alignment: 16)
        defer { storage.deallocate() }
        let bufferList = storage.assumingMemoryBound(to: AudioBufferList.self)
        let readStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: bufferList,
            bufferListSize: requiredSize, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment), blockBufferOut: &retainedBlock)
        guard readStatus == noErr,
              let input = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: bufferList, deallocator: nil) else {
            throw CaptureError.message("读取音频采样失败（\(readStatus)）。")
        }
        input.frameLength = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        // Keep the retained block alive while reading the no-copy PCM buffer.
        defer { withExtendedLifetime(retainedBlock) {} }
        guard averagingChannels, format.channelCount > 1 else { return try convert(input) }

        // Decode all channels before mixing, so right-only or other isolated
        // channel content survives even if a mono reader would select channel 0.
        let mixingError = CaptureError.message(tr("无法混合音频声道。", "Could not mix the audio channels."))
        let mixingInput: AVAudioPCMBuffer
        if input.floatChannelData != nil {
            mixingInput = input
        } else {
            // AVCaptureAudioDataOutput can deliver integer PCM in the device's native format.
            if floatConverter?.inputFormat != format {
                let floatFormat = format.channelLayout.map {
                    AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channelLayout: $0)
                } ?? AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: format.channelCount)
                floatConverter = floatFormat.flatMap { AVAudioConverter(from: format, to: $0) }
            }
            guard let floatConverter,
                  let floatBuffer = AVAudioPCMBuffer(pcmFormat: floatConverter.outputFormat, frameCapacity: input.frameLength) else {
                throw mixingError
            }
            try floatConverter.convert(to: floatBuffer, from: input)
            mixingInput = floatBuffer
        }
        guard let channels = mixingInput.floatChannelData,
              let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                             channels: 1, interleaved: false),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: mixingInput.frameLength),
              let output = mono.floatChannelData?[0] else {
            throw mixingError
        }
        mono.frameLength = mixingInput.frameLength
        let channelCount = Int(format.channelCount)
        let divisor = Float(channelCount)
        let stride = mixingInput.stride
        for frame in 0..<Int(mixingInput.frameLength) {
            var sum: Float = 0
            let offset = frame * stride
            for channel in 0..<channelCount { sum += channels[channel][offset] }
            output[frame] = sum / divisor
        }
        return try convert(mono)
    }

    func rollbackToInitial() throws { try archive.rollbackToInitial() }

    private func convert(_ input: AVAudioPCMBuffer) throws -> [Float] {
        let format = input.format
        var pending: [Float] = []
        if inputFormat != format {
            pending = try drainConverter()
            inputFormat = format
            converter = AVAudioConverter(from: format, to: targetFormat)
            converter?.downmix = true
            converter?.primeMethod = .none
        }
        guard let converter else { throw CaptureError.message("无法将麦克风格式转换为 16 kHz 音频。") }

        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * Self.rate / format.sampleRate)) + 256
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            throw CaptureError.message("无法分配音频转换缓冲区。")
        }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return input
        }
        if let conversionError { throw conversionError }
        guard status != .error, let channel = output.floatChannelData?[0] else {
            throw CaptureError.message("音频采样转换失败。")
        }
        return pending + Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    func append(_ samples: [Float], at seconds: Double, onChunk: (AudioChunk) -> Void) throws {
        let target = baseFrame + Int64((seconds * Self.rate).rounded())
        let tolerance: Int64 = 640 // tolerate up to 40 ms of driver timestamp jitter
        if target > writtenFrames + tolerance { try pad(to: target, onChunk: onChunk) }
        let skip = target < writtenFrames - tolerance ? Int(min(Int64(samples.count), writtenFrames - target)) : 0
        if skip < samples.count { try appendContinuous(Array(samples[skip...]), onChunk: onChunk) }
    }

    func pad(to target: Int64, onChunk: (AudioChunk) -> Void) throws {
        // Bounded scratch buffers even after a long period of source silence.
        while writtenFrames < target {
            let count = Int(min(16_000, target - writtenFrames))
            try appendContinuous([Float](repeating: 0, count: count), onChunk: onChunk)
        }
    }

    func appendContinuous(_ samples: [Float], onChunk: (AudioChunk) -> Void) throws {
        try archive.append(samples)
        writtenFrames += Int64(samples.count)
        rolling.append(contentsOf: samples)
        while rolling.count >= Self.windowFrames {
            let window = Array(rolling.prefix(Self.windowFrames))
            let boundary = AudioWindowing.boundary(pcm16: AudioWindowing.pcm16(window))
            try emit(Array(window.prefix(boundary.frames)), start: rollingStart, onChunk: onChunk)
            let advance = boundary.advance
            rolling.removeFirst(advance)
            rollingStart += Int64(advance)
        }
    }

    private func emit(_ samples: [Float], start: Int64, onChunk: (AudioChunk) -> Void) throws {
        let end = start + Int64(samples.count)
        lastEmittedEnd = end
        // Skip only digital silence. All captured audio remains in the archive.
        // Speech/VAD decisions are deliberately left to the ASR worker.
        guard samples.contains(where: { abs($0) > 0.000_02 }) else { return }
        let id = "\(source)-\(start)"
        let url = chunks.appendingPathComponent("\(id).wav")
        let writer = try PCM16WaveWriter(url: url)
        try writer.append(samples)
        try writer.close()
        onChunk(AudioChunk(id: id, source: source, start: Double(start) / Self.rate,
                           end: Double(end) / Self.rate, path: url.path))
    }

    private func drainConverter() throws -> [Float] {
        guard let converter else { return [] }
        var samples: [Float] = []
        for _ in 0..<16 {
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4_096) else {
                throw CaptureError.message("无法分配音频转换缓冲区。")
            }
            var failure: NSError?
            let status = converter.convert(to: output, error: &failure) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            if let failure { throw failure }
            if let channel = output.floatChannelData?[0], output.frameLength > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            }
            if status == .endOfStream || output.frameLength == 0 { break }
        }
        self.converter = nil
        inputFormat = nil
        return samples
    }

    func flushConverter(onChunk: (AudioChunk) -> Void) throws {
        let tail = try drainConverter()
        if !tail.isEmpty { try appendContinuous(tail, onChunk: onChunk) }
    }

    func finish(padTo target: Int64? = nil, onChunk: (AudioChunk) -> Void) throws {
        try flushConverter(onChunk: onChunk)
        if let target { try pad(to: target, onChunk: onChunk) }
        if !rolling.isEmpty && writtenFrames > lastEmittedEnd {
            try emit(rolling, start: rollingStart, onChunk: onChunk)
        }
        rolling.removeAll(keepingCapacity: false)
        try archive.close()
    }
}

/// A checkpointed WAV writer, deliberately independent of the ASR process.
/// The file always has a playable header, refreshed at most two seconds apart.
private final class PCM16WaveWriter {
    private let handle: FileHandle
    private let url: URL
    private let initialByteCount: UInt32
    private var byteCount: UInt32 = 0
    private var lastCheckpointBytes: UInt32 = 0
    private var closed = false

    convenience init(url: URL) throws {
        try self.init(url: url, appendIfExists: false)
    }

    init(url: URL, appendIfExists: Bool) throws {
        self.url = url
        if appendIfExists && FileManager.default.fileExists(atPath: url.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.uint64Value, size >= 44 else {
                throw Self.invalidArchive(url)
            }
            let fullSampleBytes = (size - 44) / 2 * 2
            guard fullSampleBytes <= UInt64(UInt32.max) - 36 else { throw Self.sizeLimitError }
            let opened = try FileHandle(forUpdating: url)
            do {
                let expected = Self.header(dataBytes: UInt32(fullSampleBytes))
                guard let header = try opened.read(upToCount: 44), header.count == 44,
                      header.prefix(4) == expected.prefix(4),
                      header[8..<40] == expected[8..<40] else { throw Self.invalidArchive(url) }
                if header != expected || size != 44 + fullSampleBytes {
                    try opened.truncate(atOffset: 44 + fullSampleBytes)
                    try opened.seek(toOffset: 0)
                    try opened.write(contentsOf: expected)
                    try opened.synchronize()
                }
                try opened.seek(toOffset: 44 + fullSampleBytes)
            } catch {
                try? opened.close()
                throw error
            }
            handle = opened
            initialByteCount = UInt32(fullSampleBytes)
            byteCount = initialByteCount
            lastCheckpointBytes = initialByteCount
            return
        }

        // Never truncate an earlier recording, including a retry after failure.
        try Data().write(to: url, options: .withoutOverwriting)
        initialByteCount = 0
        do {
            handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: Self.header(dataBytes: 0))
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    var frameCount: Int64 { Int64(byteCount / 2) }

    func append(_ samples: [Float]) throws {
        try appendPCM(AudioWindowing.pcm16(samples))
    }

    func padSilence(frames: Int64) throws {
        guard frames > 0 else { return }
        guard UInt64(frames) <= (UInt64(UInt32.max) - 36 - UInt64(byteCount)) / 2 else {
            throw Self.sizeLimitError
        }
        let silence = Data(repeating: 0, count: 32_000)
        var remaining = frames
        while remaining > 0 {
            let count = min(16_000, remaining)
            try appendPCM(silence.prefix(Int(count) * 2))
            remaining -= count
        }
    }

    private func appendPCM(_ data: Data) throws {
        guard !closed else { throw CaptureError.message("录音文件已经关闭。") }
        let bytes = UInt64(data.count)
        guard UInt64(byteCount) + bytes <= UInt64(UInt32.max) - 36 else {
            throw Self.sizeLimitError
        }
        try handle.write(contentsOf: data)
        byteCount += UInt32(bytes)
        if byteCount - lastCheckpointBytes >= 64_000 { try checkpoint() }
    }

    private func checkpoint() throws {
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Self.header(dataBytes: byteCount))
        try handle.seekToEnd()
        try handle.synchronize()
        lastCheckpointBytes = byteCount
    }

    func close() throws {
        guard !closed else { return }
        try checkpoint()
        try handle.close()
        closed = true
    }

    var isEmpty: Bool {
        guard initialByteCount == 0, byteCount == 0,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return size <= 44
    }

    func rollbackToInitial() throws {
        if initialByteCount == 0 {
            if !closed { try? handle.close(); closed = true }
            try FileManager.default.removeItem(at: url)
        } else if !closed {
            try handle.truncate(atOffset: 44 + UInt64(initialByteCount))
            byteCount = initialByteCount
            try close()
        }
    }

    deinit { if !closed { try? close() } }

    private static var sizeLimitError: CaptureError {
        .message("单次录音超过 WAV 文件大小上限，请开始新的会议。")
    }

    private static func invalidArchive(_ url: URL) -> CaptureError {
        .message(tr("无法继续录音：\(url.lastPathComponent) 不是有效的 16 kHz 单声道 PCM16 WAV 文件。",
                    "Cannot resume recording: \(url.lastPathComponent) is not a valid 16 kHz mono PCM16 WAV file."))
    }

    private static func header(dataBytes: UInt32) -> Data {
        var data = Data()
        func fourCC(_ value: String) { data.append(contentsOf: value.utf8) }
        func u16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        fourCC("RIFF"); u32(36 + dataBytes); fourCC("WAVE")
        fourCC("fmt "); u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
        fourCC("data"); u32(dataBytes)
        return data
    }
}

/// Decodes local files in bounded buffers and uses the same archive and chunk
/// format as live capture. The caller publishes the staging folder atomically.
enum AudioImport {
    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    static let supportedExtensions = videoExtensions.union(["mp3", "m4a", "wav", "aac", "flac", "aiff", "aif", "caf"])
    static let allowedContentTypes: [UTType] = [.mp3, .mpeg4Audio, .wav, .aiff, .mpeg4Movie, .quickTimeMovie]
        + ["m4v", "aac", "flac", "caf"].compactMap { UTType(filenameExtension: $0) }

    static var unsupportedMessage: String {
        tr("请选择受支持的音视频文件，例如 MP3、M4A、WAV、MP4 或 MOV。",
           "Choose a supported audio or video file such as MP3, M4A, WAV, MP4 or MOV.")
    }

    static func isSupported(_ url: URL) -> Bool {
        url.isFileURL && supportedExtensions.contains(url.pathExtension.lowercased())
    }

    static func prepare(from source: URL, in folder: URL) async throws -> (duration: Double, chunks: [AudioChunk]) {
        guard isSupported(source) else { throw CaptureError.message(unsupportedMessage) }
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let resolvedSource = source.resolvingSymlinksInPath()
        guard try resolvedSource.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CaptureError.message(tr("请选择一个音视频文件。", "Choose an audio or video file."))
        }
        try Task.checkCancellation()

        let asset = AVURLAsset(url: resolvedSource)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let firstTrack = audioTracks.first else {
            if videoExtensions.contains(source.pathExtension.lowercased()) {
                throw CaptureError.message(tr("该视频不包含可转写的音轨。", "This video does not contain an audio track to transcribe."))
            }
            throw CaptureError.message(tr("文件没有可转写的音频。", "The file contains no audio to transcribe."))
        }

        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: true
        ]
        let output: AVAssetReaderOutput = audioTracks.count == 1
            ? AVAssetReaderTrackOutput(track: firstTrack, outputSettings: settings)
            : AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: settings)
        output.alwaysCopiesSampleData = false
        let decodeError = CaptureError.message(tr("无法解码音频。", "Could not decode the audio."))
        guard reader.canAdd(output) else { throw decodeError }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? decodeError }
        defer { if reader.status == .reading { reader.cancelReading() } }

        let directory = MeetingFiles.chunks(in: folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let track = try CaptureTrack(source: "imported", directory: folder, chunks: directory)
        var chunks: [AudioChunk] = []
        while true {
            try Task.checkCancellation()
            guard let sample = output.copyNextSampleBuffer() else { break }
            if CMSampleBufferGetNumSamples(sample) == 0 { continue }
            let mono = try track.convert(sample, averagingChannels: true)
            try track.appendContinuous(mono) { chunks.append($0) }
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? decodeError }
        try track.finish { chunks.append($0) }
        guard track.writtenFrames > 0 else {
            throw CaptureError.message(tr("文件没有可转写的音频。", "The file contains no audio to transcribe."))
        }
        return (Double(track.writtenFrames) / CaptureTrack.rate, chunks)
    }
}
