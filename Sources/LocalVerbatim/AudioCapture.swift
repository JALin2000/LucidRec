import Foundation
import Combine
@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import CoreMedia
import UniformTypeIdentifiers
import Synchronization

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

/// Captures system and microphone audio independently on a shared host-clock timeline.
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

    private var systemTap: CoreAudioSystemTap?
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
            let newSink = try CaptureSink(directory: directory, sources: sources, resumeAtFrame: resumeAtFrame,
                                          acceptingAudio: false, isOtherOutputRunning: {
                CoreAudioSystemTap.hasActiveOtherOutputProcess(includeOwnAudio: includeOwnAudio)
            })
            configureCallbacks(for: newSink, onChunk: onChunk)
            sink = newSink
            // Start the microphone before the tap can wait for system audio writers.
            if let microphone {
                try prepareMicrophoneCapture(microphone, sink: newSink)
                try checkStart(attempt)
                if let captureSession, let captureSessionQueue {
                    try await startMicrophoneCapture(captureSession, on: captureSessionQueue, attempt: attempt)
                    try checkStart(attempt)
                }
            }
            if sources.includesSystem {
                let tap = CoreAudioSystemTap(sink: newSink)
                systemTap = tap
                try await boundedOperation(seconds: 25, message: tr(
                    "准备系统音频超时。请在“屏幕与系统音频录制”的“仅系统音频录制”中检查澄录（LucidRec）的权限。",
                    "System audio setup timed out. Check LucidRec’s permission under Screen & System Audio Recording (System Audio Recording Only)."
                )) {
                    try self.checkStart(attempt)
                    try await tap.prepare(includeOwnAudio: includeOwnAudio)
                }
                try checkStart(attempt)
            }
            newSink.setOriginToNow(startWatchdog: false)
            if let systemTap {
                try await boundedOperation(seconds: 15, message: Self.startTimeout) {
                    try self.checkStart(attempt)
                    try await systemTap.start()
                }
                try checkStart(attempt)
            }
            if let error { throw CaptureError.message(error) }
            newSink.startWatching()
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

    private func checkStart(_ attempt: UUID) throws {
        try Task.checkCancellation()
        guard sessionID == attempt else { throw CancellationError() }
    }

    private func resolveMicrophone(_ microphoneID: String, attempt: UUID) async throws -> AVCaptureDevice {
        let allowed = try await boundedOperation(seconds: 30, message: tr("麦克风授权等待超时。请完成系统授权后重试，或打开设置检查权限。", "Microphone permission timed out. Complete the system prompt, then retry or check permissions in Settings.")) {
            await AVCaptureDevice.requestAccess(for: .audio)
        }
        try checkStart(attempt)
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

    private func prepareMicrophoneCapture(_ microphone: AVCaptureDevice, sink: CaptureSink) throws {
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
    }

    private func startMicrophoneCapture(_ session: AVCaptureSession, on queue: DispatchQueue, attempt: UUID) async throws {
        try await boundedOperation(seconds: 15, message: Self.startTimeout) {
            try self.checkStart(attempt)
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
        sink.queue.sync {
            sink.onSystemReconnectNeeded = { [weak self, weak sink] in
                Task { @MainActor in
                    guard let self, let sink, self.sink === sink, self.stopTask == nil else { return }
                    guard self.isRecording, let tap = self.systemTap else {
                        // Audio callbacks can detect chopped audio while the tap is still starting.
                        sink.cancelPendingReconnect()
                        return
                    }
                    let ok = await tap.reconnect()
                    guard self.sink === sink, self.isRecording, self.stopTask == nil else { return }
                    sink.completeSystemReconnect(succeeded: ok)
                }
            }
        }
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
                self.error = tr("录音已停止：", "Recording stopped: ") + failure.localizedDescription
                if self.isRecording && self.stopTask == nil {
                    Task {
                        if self.sink === sink { await self.stop() }
                    }
                }
            }
        }
    }

    private func stopBackend(timeout: Double) async throws {
        sink?.stopWatching()
        if let runtimeErrorObserver { NotificationCenter.default.removeObserver(runtimeErrorObserver) }
        runtimeErrorObserver = nil
        let tap = systemTap
        let microphone = captureSession
        let microphoneQueue = captureSessionQueue
        systemTap = nil
        captureSession = nil
        captureSessionQueue = nil

        let message = tr("停止音频设备超时，已保存收到的录音。", "Stopping the audio device timed out; received audio is saved.")
        // Even a cancelled start must queue and await both stops. Each backend
        // serializes teardown behind any in-flight start on its own queue.
        try await Task { @MainActor in
            try await boundedOperation(seconds: timeout, message: message) {
                async let stopSystem: Void = tap?.stop() ?? ()
                if let microphone, let microphoneQueue {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        microphoneQueue.async {
                            if microphone.isRunning { microphone.stopRunning() }
                            continuation.resume()
                        }
                    }
                }
                try await stopSystem
            }
        }.value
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

private final class CoreAudioSystemTap: @unchecked Sendable {
    // Preserve the same Objective-C block identity for registration and removal.
    // Passing a Swift closure directly can bridge it to a different block each time.
    private typealias PropertyListener = @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void
    private typealias ListenerRegistration = @convention(c) (
        AudioObjectID, UnsafePointer<AudioObjectPropertyAddress>, DispatchQueue?, @escaping PropertyListener
    ) -> OSStatus
    private static let addListener: ListenerRegistration = AudioObjectAddPropertyListenerBlock
    private static let removeListener: ListenerRegistration = AudioObjectRemovePropertyListenerBlock
    private static let systemObject = AudioObjectID(kAudioObjectSystemObject)
    private let controlQueue = DispatchQueue(label: "LocalVerbatim.capture.system", qos: .userInitiated)
    private final class IOContext: @unchecked Sendable {
        let ring = SystemTapRingBuffer()
        let drainSource: DispatchSource & DispatchSourceUserDataAdd

        init(sink: CaptureSink) {
            drainSource = DispatchSource.makeUserDataAddSource(queue: sink.queue) as! (DispatchSource & DispatchSourceUserDataAdd)
            drainSource.setEventHandler { [ring, weak sink] in
                guard let sink else { return }
                sink.drainSystemAudio(ring)
            }
            drainSource.resume()
        }
    }

    private var ioContext: IOContext?
    private static let rtIOProc: AudioDeviceIOProc = { _, _, input, inputTime, _, _, clientData in
        guard let clientData else { return noErr }
        // Stop/destroy owns the lifetime. Explicit borrowing avoids ARC across
        // the framework calls, including when the ring is full.
        Unmanaged<IOContext>.fromOpaque(clientData)._withUnsafeGuaranteedRef { context in
            let ts = inputTime.pointee
            let time = ts.mFlags.contains(.hostTimeValid) && ts.mHostTime > 0
                ? CMClockMakeHostTimeFromSystemUnits(ts.mHostTime).seconds : Double.nan
            if context.ring.push(input, presentationTime: time) {
                // The C entry point behind add(data:) avoids Swift protocol dispatch.
                __dispatch_source_merge_data(context.drainSource, 1)
            }
        }
        return noErr
    }

    // kAudioDeviceProcessorOverload is dispatched synchronously from the HAL IO
    // context, so keep its listener off controlQueue to avoid AB-BA deadlocks
    // during AudioDeviceStop or teardown.
    private let overloadQueue = DispatchQueue(label: "LocalVerbatim.capture.system.overload", qos: .userInteractive)
    private let sink: CaptureSink
    // Resource IDs and listener registrations belong to the control queue.
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var startAttempted = false
    private var includeOwnAudio = false
    // True from successful start until stop, including while recovering the device.
    private var active = false
    private var formatListener: PropertyListener?
    private var restartListener: PropertyListener?
    private var overloadListener: PropertyListener?
    private var defaultOutputListener: PropertyListener?
    private var monitoredOutputDeviceID = AudioObjectID(kAudioObjectUnknown)

    init(sink: CaptureSink) { self.sink = sink }

    deinit {
        // Only possible if HAL rejected both unregistering the IOProc and
        // destroying its device. The still-registered callback owns this lifetime.
        if ioProcID != nil, let ioContext { _ = Unmanaged.passRetained(ioContext) }
    }

    @MainActor
    func prepare(includeOwnAudio: Bool) async throws {
        try await perform {
            self.includeOwnAudio = includeOwnAudio
            try self.prepareResources(includeOwnAudio: includeOwnAudio)
        }
    }

    @MainActor
    func start() async throws {
        try await perform {
            try self.startIO()
            self.active = true
        }
    }

    private func startIO() throws {
        guard let ioProcID else {
            throw CaptureError.message(tr("系统音频设备尚未就绪。", "The system audio device is not ready."))
        }
        startAttempted = true
        try Self.check(AudioDeviceStart(aggregateDeviceID, ioProcID), tr(
            "无法启动系统音频录制。请在“屏幕与系统音频录制”的“仅系统音频录制”中检查权限。",
            "Could not start system audio recording. Check permissions under Screen & System Audio Recording (System Audio Recording Only)."
        ))
    }

    @MainActor
    func reconnect() async -> Bool {
        await withCheckedContinuation { continuation in
            controlQueue.async {
                guard self.active else { continuation.resume(returning: false); return }
                try? self.releaseResources()
                guard self.ioProcID == nil else { continuation.resume(returning: false); return }
                do {
                    try self.prepareResources(includeOwnAudio: self.includeOwnAudio)
                    try self.startIO()
                    continuation.resume(returning: true)
                } catch {
                    try? self.releaseResources()
                    continuation.resume(returning: false)
                }
            }
        }
    }

    @MainActor
    func stop() async throws {
        try await perform {
            self.active = false
            try self.releaseResources()
        }
    }

    @MainActor
    private func perform(_ operation: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            controlQueue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private func prepareResources(includeOwnAudio: Bool) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: includeOwnAudio ? [] : Self.currentProcessObjects())
        description.name = "LucidRecSystemAudioTap"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted
        description.isMixdown = true
        try Self.check(AudioHardwareCreateProcessTap(description, &tapID), tr(
            "无法建立系统音频采集。请在“屏幕与系统音频录制”的“仅系统音频录制”中检查权限。",
            "Could not create the system audio tap. Check permissions under Screen & System Audio Recording (System Audio Recording Only)."
        ))

        let tapID = self.tapID
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "LucidRecSystemAudioAggregate",
            kAudioAggregateDeviceUIDKey: "local.lucidrec.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ]
        ]
        try Self.check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateDeviceID),
                       tr("无法建立系统音频设备。", "Could not create the system audio device."))

        let initialFormat = try Self.initialFormat(of: tapID, reconnecting: active)
        let ioContext = IOContext(sink: sink)
        self.ioContext = ioContext
        ioContext.ring.updateFormat(initialFormat)
        var formatAddress = Self.address(kAudioTapPropertyFormat)
        let formatListener: PropertyListener = { [weak ioContext] _, _ in
            guard let ioContext, let updated = try? Self.readFormat(of: tapID) else { return }
            ioContext.ring.updateFormat(updated)
        }
        try Self.check(Self.addListener(tapID, &formatAddress, controlQueue, formatListener),
                       tr("无法监听系统音频格式变化。", "Could not monitor system audio format changes."))
        self.formatListener = formatListener

        var restartAddress = Self.address(kAudioHardwarePropertyServiceRestarted)
        let restartListener: PropertyListener = { [weak sink] _, _ in
            sink?.fail(CaptureError.message(tr("macOS 音频服务已重启。请检查音频设备后重新开始录音。",
                                               "The macOS audio service restarted. Check your audio devices and start recording again.")))
        }
        try Self.check(Self.addListener(Self.systemObject, &restartAddress, sink.queue, restartListener),
                       tr("无法监听 macOS 音频服务。", "Could not monitor the macOS audio service."))
        self.restartListener = restartListener

        try monitorDisruptions()

        let status = AudioDeviceCreateIOProcID(aggregateDeviceID, Self.rtIOProc,
                                               Unmanaged.passUnretained(ioContext).toOpaque(), &ioProcID)
        try Self.check(status, tr("无法接收系统音频数据。", "Could not set up system audio input."))
    }

    private func monitorDisruptions() throws {
        let overload: PropertyListener = { [weak sink] _, _ in sink?.noteSystemAudioDisruption() }
        var overloadAddress = Self.address(kAudioDeviceProcessorOverload)
        try Self.check(Self.addListener(aggregateDeviceID, &overloadAddress, overloadQueue, overload),
                       tr("无法监听系统音频设备过载。", "Could not monitor system audio device overloads."))
        overloadListener = overload

        let routeChanged: PropertyListener = { [weak self, tapID] _, _ in
            guard let self, self.tapID == tapID, self.defaultOutputListener != nil else { return }
            self.updateOutputOverloadListener()
            self.sink.noteSystemAudioDisruption()
        }
        var routeAddress = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        try Self.check(Self.addListener(Self.systemObject, &routeAddress, controlQueue, routeChanged),
                       tr("无法监听默认输出设备。", "Could not monitor default output device changes."))
        defaultOutputListener = routeChanged
        updateOutputOverloadListener()
    }

    private func updateOutputOverloadListener() {
        guard let overloadListener else { return }
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(Self.systemObject, &address, 0, nil, &size, &device)
        if status != noErr { device = kAudioObjectUnknown }
        guard device != monitoredOutputDeviceID else { return }
        _ = removeOutputOverloadListener()
        address = Self.address(kAudioDeviceProcessorOverload)
        if device != kAudioObjectUnknown, device != aggregateDeviceID,
           Self.addListener(device, &address, overloadQueue, overloadListener) == noErr {
            monitoredOutputDeviceID = device
        }
    }

    private func removeOutputOverloadListener() -> OSStatus {
        guard monitoredOutputDeviceID != kAudioObjectUnknown, let overloadListener else { return noErr }
        var address = Self.address(kAudioDeviceProcessorOverload)
        defer { monitoredOutputDeviceID = kAudioObjectUnknown }
        return Self.removeListener(monitoredOutputDeviceID, &address, overloadQueue, overloadListener)
    }

    private func releaseResources() throws {
        var firstError: OSStatus = noErr
        func record(_ status: OSStatus) {
            // A service restart can invalidate the device and tap before cleanup.
            if firstError == noErr, status != kAudioHardwareBadObjectError { firstError = status }
        }
        if let defaultOutputListener {
            var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
            record(Self.removeListener(Self.systemObject, &address, controlQueue, defaultOutputListener))
            self.defaultOutputListener = nil
        }
        record(removeOutputOverloadListener())
        if let overloadListener {
            var address = Self.address(kAudioDeviceProcessorOverload)
            record(Self.removeListener(aggregateDeviceID, &address, overloadQueue, overloadListener))
            self.overloadListener = nil
        }
        if let ioProcID {
            if startAttempted { record(AudioDeviceStop(aggregateDeviceID, ioProcID)) }
            let status = AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            if status != noErr && status != kAudioHardwareBadObjectError {
                // Keep the callback context alive unless HAL invalidated either
                // the registration or its device. A later stop can retry cleanup.
                let destroyed = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
                if destroyed != kAudioHardwareBadObjectError {
                    try Self.check(destroyed, tr("无法完全释放系统音频设备。", "Could not fully release the system audio device."))
                }
                aggregateDeviceID = kAudioObjectUnknown
            }
            self.ioProcID = nil
        }
        startAttempted = false
        if let formatListener {
            var address = Self.address(kAudioTapPropertyFormat)
            record(Self.removeListener(tapID, &address, controlQueue, formatListener))
            self.formatListener = nil
        }
        if let restartListener {
            var address = Self.address(kAudioHardwarePropertyServiceRestarted)
            record(Self.removeListener(Self.systemObject, &address, sink.queue, restartListener))
            self.restartListener = nil
        }
        if let ioContext {
            ioContext.drainSource.cancel()
            // The sink requests reconnect asynchronously. It never waits on controlQueue.
            sink.queue.sync { sink.drainSystemAudio(ioContext.ring) }
            self.ioContext = nil
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            record(AudioHardwareDestroyAggregateDevice(aggregateDeviceID))
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            record(AudioHardwareDestroyProcessTap(tapID))
            tapID = kAudioObjectUnknown
        }
        try Self.check(firstError, tr("无法完全释放系统音频设备。", "Could not fully release the system audio device."))
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func currentProcessObjects() -> [AudioObjectID] {
        var processID = getpid()
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        let status = AudioObjectGetPropertyData(systemObject, &address, UInt32(MemoryLayout<pid_t>.size),
                                                &processID, &size, &objectID)
        return status == noErr && objectID != kAudioObjectUnknown ? [objectID] : []
    }

    static func hasActiveOtherOutputProcess(includeOwnAudio: Bool) -> Bool {
        let excluded = includeOwnAudio ? [] : currentProcessObjects()
        var listAddress = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let stride = MemoryLayout<AudioObjectID>.stride
        guard AudioObjectGetPropertyDataSize(systemObject, &listAddress, 0, nil, &size) == noErr,
              size > 0, Int(size).isMultiple(of: stride) else { return false }
        var processes = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(size) / stride)
        let status = processes.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(systemObject, &listAddress, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr else { return false }
        var runningAddress = address(kAudioProcessPropertyIsRunningOutput)
        for process in processes.prefix(Int(size) / stride) where !excluded.contains(process) {
            var running: UInt32 = 0
            var bytes = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(process, &runningAddress, 0, nil, &bytes, &running) == noErr else { continue }
            if running != 0 { return true }
        }
        return false
    }

    private static func initialFormat(of tapID: AudioObjectID, reconnecting: Bool) throws -> AudioStreamBasicDescription {
        // The new tap can briefly report a bad object while CoreAudio initializes it.
        for _ in 0..<(reconnecting ? 3 : 9) {
            if let format = try? readFormat(of: tapID) { return format }
            Thread.sleep(forTimeInterval: reconnecting ? 0.005 : 0.025)
        }
        return try readFormat(of: tapID)
    }

    private static func readFormat(of tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = address(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format),
                  tr("无法读取系统音频格式。", "Could not read the system audio format."))
        guard format.mSampleRate.isFinite, format.mSampleRate > 0, format.mChannelsPerFrame > 0 else {
            throw CaptureError.message(tr("系统音频格式无效。", "The system audio format is invalid."))
        }
        return format
    }

    private static func check(_ status: OSStatus, _ message: String) throws {
        guard status == noErr else { throw CaptureError.message("\(message) (CoreAudio \(status))") }
    }
}

/// One HAL producer and one sink-queue consumer. A slot belongs to the
/// consumer until its handler returns, including during converter flushes.
final class SystemTapRingBuffer: @unchecked Sendable {
    private struct Slot {
        var presentationTime = Double.nan
        var asbd = AudioStreamBasicDescription()
        var planeCount = 0
    }

    private struct Plane {
        var channels: UInt32 = 0
        var byteOffset = 0
        var byteSize: UInt32 = 0
    }

    private let slotCount: Int
    private let maxPlanes: Int
    private let maxSlotBytes: Int
    private let bufferOffset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
    private let slotStride: Int
    private let slab: UnsafeMutableRawPointer
    private let slots: UnsafeMutablePointer<Slot>
    private let planes: UnsafeMutablePointer<Plane>
    private let tempList: UnsafeMutableAudioBufferListPointer
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)
    let droppedCount = Atomic<Int>(0)

    // The writer and reader each own a slot. Exchange ownership through a
    // third slot so even two rapid publications cannot overwrite a live read.
    private let formats: UnsafeMutablePointer<AudioStreamBasicDescription>
    private var writerFormatSlot = 1
    private var readerFormatSlot = 2
    private let activeFormatSlot = Atomic<Int>(0)
    private static let unpublishedToReader = 4

    init(slotCount: Int = 64, maxPlanes: Int = 8, maxSlotBytes: Int = 65_536) {
        precondition(slotCount >= 2 && maxPlanes > 0 && maxSlotBytes > 0)
        self.slotCount = slotCount
        self.maxPlanes = maxPlanes
        self.maxSlotBytes = maxSlotBytes
        slotStride = (maxSlotBytes + 15) & ~15
        let capacity = slotCount * slotStride
        slab = .allocate(byteCount: capacity, alignment: 16)
        memset(slab, 0, capacity) // Touch the PCM pages before starting IO.
        slots = .allocate(capacity: slotCount)
        slots.initialize(repeating: Slot(), count: slotCount)
        planes = .allocate(capacity: slotCount * maxPlanes)
        planes.initialize(repeating: Plane(), count: slotCount * maxPlanes)
        formats = .allocate(capacity: 3)
        formats.initialize(repeating: AudioStreamBasicDescription(), count: 3)
        tempList = AudioBufferList.allocate(maximumBuffers: maxPlanes)
    }

    deinit {
        free(tempList.unsafeMutablePointer)
        formats.deallocate()
        planes.deallocate()
        slots.deallocate()
        slab.deallocate()
    }

    // Single writer on the control queue.
    func updateFormat(_ asbd: AudioStreamBasicDescription) {
        formats[writerFormatSlot] = asbd
        let previous = activeFormatSlot.exchange(writerFormatSlot | Self.unpublishedToReader,
                                                 ordering: .acquiringAndReleasing)
        writerFormatSlot = previous & ~Self.unpublishedToReader
    }

    // Single reader in the IOProc. Usually only an atomic load is needed.
    func currentFormat() -> AudioStreamBasicDescription {
        if activeFormatSlot.load(ordering: .acquiring) & Self.unpublishedToReader != 0 {
            let latest = activeFormatSlot.exchange(readerFormatSlot, ordering: .acquiringAndReleasing)
            readerFormatSlot = latest & ~Self.unpublishedToReader
        }
        return formats[readerFormatSlot]
    }

    func push(_ list: UnsafePointer<AudioBufferList>, presentationTime: Double) -> Bool {
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        guard w &- r < slotCount else {
            droppedCount.wrappingAdd(1, ordering: .relaxed)
            return false
        }
        let count = Int(list.pointee.mNumberBuffers)
        guard count > 0, count <= maxPlanes else { return false }
        let input = UnsafeRawPointer(list).advanced(by: bufferOffset).assumingMemoryBound(to: AudioBuffer.self)
        let slot = Int(UInt(bitPattern: w) % UInt(slotCount))
        let base = slab.advanced(by: slot * slotStride)
        var offset = 0
        for i in 0..<count {
            let plane = input[i]
            let size = Int(plane.mDataByteSize)
            offset = (offset + 15) & ~15
            guard let data = plane.mData, size > 0, size <= maxSlotBytes - offset else { return false }
            memcpy(base.advanced(by: offset), data, size)
            planes[slot * maxPlanes + i] = Plane(channels: plane.mNumberChannels, byteOffset: offset,
                                                 byteSize: plane.mDataByteSize)
            offset += size
        }
        slots[slot] = Slot(presentationTime: presentationTime, asbd: currentFormat(), planeCount: count)
        writeIndex.store(w &+ 1, ordering: .releasing)
        return true
    }

    @discardableResult
    func drain(handler: (UnsafePointer<AudioBufferList>, AudioStreamBasicDescription, Double) -> Void) -> Int {
        var r = readIndex.load(ordering: .relaxed)
        var drained = 0
        while r != writeIndex.load(ordering: .acquiring) {
            let slot = Int(UInt(bitPattern: r) % UInt(slotCount))
            let metadata = slots[slot]
            let base = slab.advanced(by: slot * slotStride)
            tempList.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(metadata.planeCount)
            for i in 0..<metadata.planeCount {
                let plane = planes[slot * maxPlanes + i]
                tempList[i] = AudioBuffer(mNumberChannels: plane.channels, mDataByteSize: plane.byteSize,
                                          mData: base.advanced(by: plane.byteOffset))
            }
            handler(tempList.unsafePointer, metadata.asbd, metadata.presentationTime)
            r = r &+ 1
            readIndex.store(r, ordering: .releasing)
            drained += 1
        }
        return drained
    }
}

/// Counts short digital-zero holes bounded by audible samples in 16 kHz mono PCM.
struct SystemAudioChopDetector {
    let digitalZeroThreshold: Float = 0.000_02
    let audibleThreshold: Float = 0.002
    let minZeroGapFrames = 64
    let maxZeroGapFrames = 960

    private var hadAudibleBeforeZero = false
    private var zeroRunFrames = 0
    private var pendingHole = false
    private var chopTimestamps: [Double] = []

    mutating func observe(_ samples: [Float], at now: Double) -> (chopsLast1s: Int, chopsLast2s: Int) {
        for sample in samples {
            let level = abs(sample)
            if level <= digitalZeroThreshold {
                zeroRunFrames = min(zeroRunFrames + 1, maxZeroGapFrames + 1)
                if zeroRunFrames > maxZeroGapFrames {
                    hadAudibleBeforeZero = false
                    pendingHole = false
                }
            } else {
                // A resampled edge can cross the quantization floor several
                // times. Only a sustained zero run separates audible segments.
                if (minZeroGapFrames...maxZeroGapFrames).contains(zeroRunFrames) {
                    pendingHole = hadAudibleBeforeZero
                    hadAudibleBeforeZero = false
                }
                zeroRunFrames = 0
                if level >= audibleThreshold {
                    if pendingHole { chopTimestamps.append(now) }
                    pendingHole = false
                    hadAudibleBeforeZero = true
                }
            }
        }
        chopTimestamps.removeAll { $0 < now - 2 }
        let first = chopTimestamps.firstIndex { $0 >= now - 1 } ?? chopTimestamps.endIndex
        return (chopTimestamps.count - first, chopTimestamps.count)
    }

    mutating func reset() {
        hadAudibleBeforeZero = false
        zeroRunFrames = 0
        pendingHole = false
        chopTimestamps.removeAll(keepingCapacity: true)
    }
}

private final class CaptureSink: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "LocalVerbatim.capture.audio", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    var onChunk: ((AudioChunk) -> Void)?
    var onLevel: ((String, Double) -> Void)?
    var onFrames: ((String, Int64) -> Void)?
    var onFailure: ((Error) -> Void)?
    var onWarning: ((String?) -> Void)?
    var onSystemReconnectNeeded: (() -> Void)?
    private var tracks: [String: CaptureTrack] = [:]
    private var inactiveArchives: [PCM16WaveWriter] = []
    private let baseFrame: Int64
    private let isResuming: Bool
    private var origin = 0.0
    private var acceptingAudio: Bool
    private var finished = false
    private var failed = false
    private var watchdogOrigin: Double?
    private var watchdog: DispatchSourceTimer?
    private let systemCallbackTimeout: Double
    private let systemOnlyQuietThreshold: Double
    private let dualSystemQuietThreshold: Double
    private let midCallQuietWarningThreshold: Double
    private let postDisruptionReconnectDelay: Double
    private let midCallReconnectDelay: Double
    private let reconnectCooldown: Double
    private let chopReconnectCooldown: Double
    private let maxChopReconnectsInWindow: Int
    private let chopWindowSeconds: Double
    private var chopDetector = SystemAudioChopDetector()
    private var chopReconnectTimestamps: [Double] = []
    private var lastChopReconnect = 0.0
    private var systemChopDetected = false
    private let maxReconnectsWithoutSignal: Int
    private let isOtherOutputRunning: () -> Bool
    private let hostTime: () -> Double
    private var lastSystemDisruption = 0.0
    private var lastSystemReconnect = 0.0
    private var systemReconnectInFlight = false
    private var systemReconnectCountSinceSignal = 0
    private var systemReconnectFailed = false
    private var otherOutputActiveSince: Double?
    private var sawOtherOutputWithoutSystemFrames = false
    private var lastMicSignal = 0.0
    private var lastSystemSignal = 0.0
    private var quietMicWarning = false
    private var quietSystemWarning = false

    init(directory: URL, sources: CaptureSourceMode, resumeAtFrame: Int64? = nil,
         acceptingAudio: Bool = true,
         systemCallbackTimeout: Double = 5,
         systemOnlyQuietThreshold: Double = 12, dualSystemQuietThreshold: Double = 25,
         midCallQuietWarningThreshold: Double = 45, postDisruptionReconnectDelay: Double = 4,
         midCallReconnectDelay: Double = 35, reconnectCooldown: Double = 45, maxReconnectsWithoutSignal: Int = 3,
         chopReconnectCooldown: Double = 15, maxChopReconnectsInWindow: Int = 4, chopWindowSeconds: Double = 180,
         isOtherOutputRunning: @escaping () -> Bool = { false },
         hostTime: @escaping () -> Double = { CMClockGetTime(CMClockGetHostTimeClock()).seconds }) throws {
        baseFrame = max(0, resumeAtFrame ?? 0)
        isResuming = resumeAtFrame != nil
        self.acceptingAudio = acceptingAudio
        self.systemCallbackTimeout = systemCallbackTimeout
        self.systemOnlyQuietThreshold = systemOnlyQuietThreshold
        self.dualSystemQuietThreshold = dualSystemQuietThreshold
        self.midCallQuietWarningThreshold = midCallQuietWarningThreshold
        self.postDisruptionReconnectDelay = postDisruptionReconnectDelay
        self.midCallReconnectDelay = midCallReconnectDelay
        self.reconnectCooldown = reconnectCooldown
        self.chopReconnectCooldown = chopReconnectCooldown
        self.maxChopReconnectsInWindow = maxChopReconnectsInWindow
        self.chopWindowSeconds = chopWindowSeconds
        self.maxReconnectsWithoutSignal = maxReconnectsWithoutSignal
        self.isOtherOutputRunning = isOtherOutputRunning
        self.hostTime = hostTime
        super.init()
        queue.setSpecific(key: queueKey, value: true)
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

    func setOriginToNow(startWatchdog: Bool = true) {
        syncOnQueue {
            guard !finished, !failed else { return }
            origin = hostTime()
            acceptingAudio = true
            cancelWatchdog()
            watchdogOrigin = startWatchdog ? origin : nil
            if startWatchdog { scheduleWatchdog() }
        }
    }

    func startWatching() {
        syncOnQueue {
            guard !finished, !failed else { return }
            watchdogOrigin = hostTime()
            scheduleWatchdog()
        }
    }

    private func syncOnQueue(_ operation: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true { operation() }
        else { queue.sync(execute: operation) }
    }

    private func scheduleWatchdog() {
        guard watchdog == nil else { return }
        let watchdog = DispatchSource.makeTimerSource(queue: queue)
        watchdog.schedule(deadline: .now() + 1, repeating: 1)
        watchdog.setEventHandler { [weak self] in
            guard let self else { return }
            self.checkAudio(now: self.hostTime())
        }
        self.watchdog = watchdog
        watchdog.resume()
    }

    func noteSystemAudioDisruption(at timestamp: Double? = nil) {
        let now = timestamp ?? hostTime()
        queue.async { self.recordSystemAudioDisruption(at: now) }
    }

    func recordSystemAudioDisruption(at timestamp: Double) {
        lastSystemDisruption = max(lastSystemDisruption, timestamp)
    }

    func completeSystemReconnect(succeeded: Bool, at timestamp: Double? = nil) {
        queue.async {
            guard !self.finished, !self.failed else { return }
            self.systemReconnectInFlight = false
            let now = timestamp ?? self.hostTime()
            self.lastSystemReconnect = now
            if self.systemChopDetected { self.lastChopReconnect = now }
            if succeeded { self.chopDetector.reset() }
            self.systemReconnectFailed = !succeeded
            if !succeeded {
                if self.tracks["microphone"] == nil {
                    self.reportFailure(Self.missingSystemAudio)
                } else if !self.quietSystemWarning {
                    self.quietSystemWarning = true
                    self.refreshWarning()
                }
            }
        }
    }

    func cancelPendingReconnect() {
        queue.async {
            self.systemReconnectInFlight = false
            self.lastSystemReconnect = 0
            self.systemReconnectCountSinceSignal = 0
        }
    }

    // Runs on the audio queue, including when tests supply a simulated time.
    func checkAudio(now: Double) {
        guard !finished, !failed, let watchdogOrigin else { return }
        let elapsed = now - watchdogOrigin
        let microphone = tracks["microphone"]
        let system = tracks["system"]
        if let microphone, elapsed >= 5,
           microphone.receivedFrames == 0 || now - microphone.lastReceivedTime > 5 {
            let message = system != nil
                ? tr("麦克风没有传入音频数据。请检查系统输入设备和麦克风权限后重新录音；电脑音频已保留。",
                     "No microphone audio arrived. Check the input device and microphone permission, then retry. System audio is retained.")
                : tr("麦克风没有传入音频数据。请检查系统输入设备和麦克风权限后重新录音。",
                     "No microphone audio arrived. Check the input device and microphone permission, then retry.")
            reportFailure(CaptureError.message(message))
            return
        }

        let wasQuietMic = quietMicWarning
        let wasQuietSystem = quietSystemWarning
        if microphone != nil, now - max(watchdogOrigin, lastMicSignal) >= 8 { quietMicWarning = true }
        if let system {
            let callbacksQuiet = system.receivedFrames == 0 || now - system.lastReceivedTime > systemCallbackTimeout
            lazy var outputRunning = isOtherOutputRunning()
            let stalled: Bool
            // A tap can stay idle indefinitely. Time a stall from observed playback.
            if callbacksQuiet && outputRunning {
                let since = otherOutputActiveSince ?? now
                otherOutputActiveSince = since
                stalled = now - since >= systemCallbackTimeout
                if stalled && system.receivedFrames == 0 { sawOtherOutputWithoutSystemFrames = true }
            } else {
                otherOutputActiveSince = nil
                stalled = false
            }
            if !systemReconnectInFlight {
                let attemptsLeft = systemReconnectCountSinceSignal < maxReconnectsWithoutSignal
                let cooldownOver = lastSystemReconnect == 0 || now - lastSystemReconnect >= reconnectCooldown
                let afterDisruption = !callbacksQuiet && lastSystemDisruption > lastSystemSignal &&
                    now - lastSystemDisruption >= postDisruptionReconnectDelay
                let sustainedSilence = !callbacksQuiet && now - max(watchdogOrigin, lastSystemSignal) >= midCallReconnectDelay &&
                    (microphone == nil || lastMicSignal > watchdogOrigin || lastSystemSignal > watchdogOrigin)
                if attemptsLeft, cooldownOver, let onSystemReconnectNeeded,
                   stalled || ((afterDisruption || sustainedSilence) && outputRunning) {
                    systemReconnectInFlight = true
                    systemReconnectCountSinceSignal += 1
                    lastSystemReconnect = now
                    onSystemReconnectNeeded()
                } else if stalled, !attemptsLeft || onSystemReconnectNeeded == nil {
                    if microphone == nil { reportFailure(Self.missingSystemAudio); return }
                    quietSystemWarning = true
                }
            }

            if callbacksQuiet {
                if systemReconnectFailed && outputRunning { quietSystemWarning = true }
            } else if lastSystemSignal == 0 {
                let threshold = microphone == nil ? systemOnlyQuietThreshold : dualSystemQuietThreshold
                if elapsed >= threshold, microphone == nil || lastMicSignal > watchdogOrigin { quietSystemWarning = true }
            } else if !quietSystemWarning, systemReconnectFailed ||
                        (now - max(watchdogOrigin, lastSystemSignal) >= midCallQuietWarningThreshold &&
                         (microphone == nil || (lastMicSignal > lastSystemSignal && outputRunning))) {
                quietSystemWarning = true
            }
        }
        if quietMicWarning != wasQuietMic || quietSystemWarning != wasQuietSystem { refreshWarning() }
    }

    private static var missingSystemAudio: CaptureError {
        .message(tr("没有收到系统音频数据。请检查输出设备，并在“屏幕与系统音频录制”的“仅系统音频录制”中允许澄录（LucidRec）。",
                    "No system audio data arrived. Check the output device and allow LucidRec under Screen & System Audio Recording (System Audio Recording Only)."))
    }

    private func refreshWarning() {
        var warnings: [String] = []
        if quietMicWarning {
            warnings.append(tr("麦克风持续没有声音。使用 MacBook 内置麦克风时请打开屏幕上盖，并检查静音和输入设备。录音仍在继续。",
                               "The microphone has been silent. Open the MacBook lid when using its built-in microphone and check mute and input selection. Recording continues."))
        }
        if quietSystemWarning {
            warnings.append(tr("当前没有检测到电脑声音。请检查播放和输出设备，并在“系统设置 → 隐私与安全性 → 屏幕与系统音频录制”的“仅系统音频录制”中允许澄录（LucidRec）。录音仍在继续。",
                               "Computer audio is silent. Check playback, the output device, and LucidRec’s permission under System Settings → Privacy & Security → Screen & System Audio Recording (System Audio Recording Only). Recording continues."))
        }
        onWarning?(warnings.isEmpty ? nil : warnings.joined(separator: "\n"))
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        handleSampleBuffer(sampleBuffer, source: "microphone")
    }

    func handleSampleBuffer(_ sampleBuffer: CMSampleBuffer, source: String) {
        guard sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        receive(source: source, presentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds) {
            try $0.convert(sampleBuffer, averagingChannels: true)
        }
    }

    func drainSystemAudio(_ ring: SystemTapRingBuffer) {
        ring.drain { list, asbd, time in
            handleAudioBufferList(list, asbd: asbd, presentationTime: time, source: "system")
        }
    }

    func handleAudioBufferList(_ audioBufferList: UnsafePointer<AudioBufferList>, asbd: AudioStreamBasicDescription,
                               presentationTime: Double, source: String) {
        receive(source: source, presentationTime: presentationTime) {
            try $0.convert(audioBufferList: audioBufferList, asbd: asbd, averagingChannels: true)
        }
    }

    private func observeSystemAudio(_ samples: [Float], at now: Double) {
        let (chops1s, chops2s) = chopDetector.observe(samples, at: now)
        let afterRecentDisruption = lastSystemDisruption > 0 && now - lastSystemDisruption <= 10
        let chopped = (afterRecentDisruption && chops1s >= 6) || chops2s >= 12
        if chopped {
            systemChopDetected = true
            chopReconnectTimestamps.removeAll { $0 < now - chopWindowSeconds }
            if !systemReconnectInFlight, let onSystemReconnectNeeded,
               lastChopReconnect == 0 || now - lastChopReconnect >= chopReconnectCooldown,
               chopReconnectTimestamps.count < maxChopReconnectsInWindow {
                systemReconnectInFlight = true
                lastSystemReconnect = now
                lastChopReconnect = now
                chopReconnectTimestamps.append(now)
                chopDetector.reset()
                onSystemReconnectNeeded()
            }
        }
        guard samples.contains(where: { abs($0) > 0.0001 }) else { return }
        // Chopped audio is audible. Keep the silence watchdog from issuing a
        // second reconnect while the chop-specific cooldown or cap is active.
        lastSystemSignal = now
        if !systemReconnectInFlight && chops2s == 0 { systemChopDetected = false }
        guard !systemChopDetected else { return }
        systemReconnectCountSinceSignal = 0
        systemReconnectFailed = false
        if quietSystemWarning {
            quietSystemWarning = false
            refreshWarning()
        }
    }

    private func receive(source: String, presentationTime: Double, convert: (CaptureTrack) throws -> [Float]) {
        guard acceptingAudio, !finished, !failed else { return }
        guard let track = tracks[source] else { return }
        do {
            let samples = try convert(track)
            guard !samples.isEmpty else { return }
            let now = hostTime()
            track.receivedFrames += Int64(samples.count)
            track.lastReceivedTime = now
            if source == "system" {
                otherOutputActiveSince = nil
                sawOtherOutputWithoutSystemFrames = false
                observeSystemAudio(samples, at: now)
            } else if source == "microphone", samples.contains(where: { abs($0) > 0.0001 }) {
                lastMicSignal = now
                if quietMicWarning {
                    quietMicWarning = false
                    refreshWarning()
                }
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
            reportFailure(error)
        }
    }

    func fail(_ error: Error) {
        queue.async { self.reportFailure(error) }
    }

    private func reportFailure(_ error: Error) {
        guard !finished, !failed else { return }
        failed = true
        onFailure?(error)
    }

    func stopWatching() {
        queue.async { self.cancelWatchdog() }
    }

    private func cancelWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }

    func finish(padToNow: Bool, stoppedAt: Double? = nil) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if !self.finished {
                    self.cancelWatchdog()
                    let ending = max(0, (stoppedAt ?? self.hostTime()) - self.origin)
                    if padToNow, !self.failed, ending > 2, let microphone = self.tracks["microphone"], microphone.receivedFrames == 0 {
                        let message = self.tracks["system"] != nil
                            ? tr("本次录音没有收到麦克风数据，电脑音频已保留。请检查输入设备与麦克风权限。",
                                 "This recording received no microphone data. System audio is retained. Check the input device and microphone permission.")
                            : tr("本次录音没有收到麦克风数据。请检查输入设备与麦克风权限。", "This recording received no microphone data. Check the input device and microphone permission.")
                        self.reportFailure(CaptureError.message(message))
                    }
                    if padToNow, !self.failed, ending > 2, self.tracks["microphone"] == nil,
                       self.tracks["system"]?.receivedFrames == 0,
                       self.sawOtherOutputWithoutSystemFrames || self.isOtherOutputRunning() {
                        self.reportFailure(Self.missingSystemAudio)
                    }
                    self.finished = true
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
    private var sourceFormat: AVAudioFormat?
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
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return [] }
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
            throw Self.invalidPCMFormat
        }
        let format: AVAudioFormat
        if CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: nil) == nil {
            format = try Self.pcmFormat(asbd.pointee)
        } else {
            format = AVAudioFormat(cmAudioFormatDescription: description)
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
        guard readStatus == noErr else {
            throw CaptureError.message("读取音频采样失败（\(readStatus)）。")
        }
        // Keep the retained block alive while reading the no-copy PCM buffer.
        defer { withExtendedLifetime(retainedBlock) {} }
        return try convert(audioBufferList: bufferList, format: format, frameLimit: frameCount,
                           averagingChannels: averagingChannels)
    }

    func convert(audioBufferList: UnsafePointer<AudioBufferList>, asbd: AudioStreamBasicDescription,
                 averagingChannels: Bool) throws -> [Float] {
        try convert(audioBufferList: audioBufferList, format: Self.pcmFormat(asbd), averagingChannels: averagingChannels)
    }

    private static var invalidPCMFormat: CaptureError {
        .message(tr("音频设备没有提供有效的 PCM 格式。", "The audio device did not provide a valid PCM format."))
    }

    private static func pcmFormat(_ asbd: AudioStreamBasicDescription) throws -> AVAudioFormat {
        var asbd = asbd
        // Preserve every input channel on devices without speaker labels.
        let layout = asbd.mChannelsPerFrame > 2
            ? AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | asbd.mChannelsPerFrame) : nil
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate.isFinite, asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0, asbd.mBytesPerFrame > 0,
              let format = AVAudioFormat(streamDescription: &asbd, channelLayout: layout) else {
            throw invalidPCMFormat
        }
        return format
    }

    private func convert(audioBufferList: UnsafePointer<AudioBufferList>, format: AVAudioFormat,
                         frameLimit: Int = .max, averagingChannels: Bool) throws -> [Float] {
        let asbd = format.streamDescription.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mBytesPerFrame > 0 else { throw Self.invalidPCMFormat }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        let channelsPerBuffer = format.isInterleaved ? format.channelCount : 1
        let bufferCount = format.isInterleaved ? 1 : Int(format.channelCount)
        // A route change can deliver a buffer with the old layout before the
        // format listener runs. Skip a layout that cannot match the format.
        guard buffers.count == bufferCount, let first = buffers.first,
              buffers.allSatisfy({ $0.mData != nil && $0.mNumberChannels == channelsPerBuffer &&
                  $0.mDataByteSize == first.mDataByteSize }) else { return [] }
        // In planar audio mBytesPerFrame and mDataByteSize describe one plane.
        let frames = min(frameLimit, Int(first.mDataByteSize / asbd.mBytesPerFrame))
        guard frames > 0 else { return [] }
        guard let input = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: audioBufferList, deallocator: nil),
              frames <= input.frameCapacity else { throw Self.invalidPCMFormat }
        input.frameLength = AVAudioFrameCount(frames)
        guard averagingChannels, format.channelCount > 1 else { return try resample(input, sourceFormat: format) }
        return try resample(averageChannels(input), sourceFormat: format)
    }

    private func averageChannels(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        // Decode all channels before mixing, so right-only or other isolated
        // channel content survives even if a mono reader would select channel 0.
        let format = input.format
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
        return mono
    }

    func rollbackToInitial() throws { try archive.rollbackToInitial() }

    private func resample(_ input: AVAudioPCMBuffer, sourceFormat: AVAudioFormat) throws -> [Float] {
        let format = input.format
        var pending: [Float] = []
        if self.sourceFormat != sourceFormat || converter?.inputFormat != format {
            pending = try drainConverter()
            self.sourceFormat = sourceFormat
            converter = AVAudioConverter(from: format, to: targetFormat)
            converter?.downmix = true
            converter?.primeMethod = .none
        }
        guard let converter else {
            throw CaptureError.message(tr("无法将输入格式转换为 16 kHz 音频。", "Could not convert the input format to 16 kHz audio."))
        }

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
        sourceFormat = nil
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
