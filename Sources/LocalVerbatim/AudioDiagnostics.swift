import Foundation
import AppKit
import AVFoundation
import Combine
import CoreGraphics

struct MicrophoneChoice: Identifiable, Equatable, Sendable { let id: String; let name: String }

@MainActor
final class AudioDiagnostics: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var secondsLeft = 0
    @Published private(set) var microphonePassed: Bool?
    @Published private(set) var systemPassed: Bool?
    @Published private var status: Status?
    @Published private(set) var microphonePermission: AVAuthorizationStatus = .notDetermined
    // Full screen access is a positive hint. The audio test verifies audio-only access.
    @Published private(set) var screenPermission = false
    @Published private(set) var devices: [MicrophoneChoice] = []
    @Published private(set) var reportFolder: URL?
    let capture = AudioCapture()
    private var refreshTask: Task<Void, Never>?
    private var task: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var subscriptions: Set<AnyCancellable> = []

    private enum Status {
        case preparing, listening, passed, checkInputs, cancelled, failed(String)
    }

    var message: String? {
        switch status {
        case .preparing: return tr("正在准备设备…", "Preparing audio devices…")
        case .listening: return tr("请说一句话。测试提示音会验证电脑声音。", "Say a short sentence. A test tone will check computer audio.")
        case .passed: return tr("两路都收到声音。可分别回放确认。", "Both sources received audio. Play each track to confirm.")
        case .checkInputs:
            if systemPassed == false {
                return tr("测试已保存。若未录到提示音，请检查输出音量，并在“屏幕与系统音频录制”的“仅系统音频录制”中允许澄录（LucidRec）。若麦克风也无声，请检查输入设备与麦克风权限。",
                          "Test saved. If the tone is missing, check the output volume and allow LucidRec under Screen & System Audio Recording (System Audio Recording Only). If the microphone track is also silent, check the input device and microphone permission.")
            }
            return tr("测试已保存。未收到声音的音轨请检查设备、音量或权限后重试。合盖时请使用外接麦克风。",
                      "Test saved. For a silent track, check the device, volume or permissions and retry. Use an external microphone when the lid is closed.")
        case .cancelled: return tr("测试已取消", "Test cancelled")
        case .failed(let error): return userFacingError(error)
        case nil: return nil
        }
    }

    init() {
        refresh()
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.publisher(for: name).sink { [weak self] _ in Task { @MainActor in self?.refresh() } }.store(in: &subscriptions)
        }
    }
    func refresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            let (microphone, screen, devices) = await Task.detached(priority: .userInitiated) {
                let microphone = AVCaptureDevice.authorizationStatus(for: .audio)
                let screen = CGPreflightScreenCaptureAccess()
                let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external],
                    mediaType: .audio, position: .unspecified).devices.map {
                    MicrophoneChoice(id: $0.uniqueID, name: $0.localizedName)
                }
                return (microphone, screen, devices)
            }.value
            guard !Task.isCancelled, let self else { return }
            if self.microphonePermission != microphone { self.microphonePermission = microphone }
            if self.screenPermission != screen { self.screenPermission = screen }
            if self.devices != devices { self.devices = devices }
        }
    }

    func openPermissionSettings(microphone: Bool) {
        let suffix = microphone ? "Privacy_Microphone" : "Privacy_ScreenCapture"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + suffix) { NSWorkspace.shared.open(url) }
    }
    func start() {
        guard !running else { return }
        running = true; microphonePassed = nil; systemPassed = nil; secondsLeft = 10
        status = .preparing
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            let folder = AppPaths.dataRoot.appendingPathComponent("Diagnostics/\(UUID().uuidString)")
            do {
                try await capture.start(directory: folder, microphoneID: AppSettings.shared.options.microphoneID, includeOwnAudio: true) { _ in }
                status = .listening
                NSSound(named: "Glass")?.play()
                for second in (1...10).reversed() {
                    secondsLeft = second
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
                await capture.stop()
                microphonePassed = Self.hasSignal(folder.appendingPathComponent("microphone.wav"))
                systemPassed = Self.hasSignal(folder.appendingPathComponent("system.wav"))
                reportFolder = folder
                status = microphonePassed == true && systemPassed == true ? .passed : .checkInputs
            } catch {
                await capture.stop()
                status = error is CancellationError ? .cancelled : .failed(error.localizedDescription)
            }
            running = false; secondsLeft = 0; refresh()
        }
    }
    func cancel() async {
        task?.cancel(); capture.cancelPendingStart()
        await task?.value
        task = nil
        player?.stop()
    }
    func play(_ source: String) {
        guard let folder = reportFolder else { return }
        player?.stop(); player = try? AVAudioPlayer(contentsOf: folder.appendingPathComponent(source + ".wav")); player?.play()
    }
    static func hasSignal(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url), data.count > 44 else { return false }
        var loud = 0
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for i in stride(from: 44, to: data.count - 1, by: 2) {
                let sample = Int(Int16(bitPattern: UInt16(bytes[i]) | UInt16(bytes[i+1]) << 8))
                if abs(sample) > 120 { loud += 1 }
            }
        }
        return loud >= 160 // Actual signal, not timestamp padding or mere permission.
    }
}
