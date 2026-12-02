import AppKit
import Foundation
import Combine
import SwiftUI
import Carbon

struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    var display: String
    static let start = Shortcut(keyCode: 15, modifiers: UInt32(controlKey | optionKey), display: "⌃⌥R")
    static let stop = Shortcut(keyCode: 1, modifiers: UInt32(controlKey | optionKey), display: "⌃⌥S")
    static let show = Shortcut(keyCode: 37, modifiers: UInt32(controlKey | optionKey), display: "⌃⌥L")
}

enum InterfaceTextSize: String, Codable, CaseIterable {
    case small, standard, large

    var scale: Double {
        switch self {
        case .small: return 0.90
        case .standard: return 1
        case .large: return 1.18
        }
    }
}

enum ModelDownloadSource: String, Codable, CaseIterable {
    case auto
    case cnMirror = "cn_mirror"
    case official

    var title: String {
        switch self {
        case .auto: return tr("自动选择（推荐）", "Automatic (Recommended)")
        case .cnMirror: return tr("国内镜像 (hf-mirror.com)", "China mirror (hf-mirror.com)")
        case .official: return tr("官方源 (huggingface.co)", "Official (huggingface.co)")
        }
    }
}

enum SettingsCategory: CaseIterable {
    case general, recording, transcription, performance, shortcuts, storage, privacy, about

    var label: String {
        switch self {
        case .general: return tr("通用", "General")
        case .recording: return tr("录音", "Recording")
        case .transcription: return tr("转写", "Transcription")
        case .performance: return tr("性能与内存", "Performance & memory")
        case .shortcuts: return tr("快捷键", "Shortcuts")
        case .storage: return tr("存储", "Storage")
        case .privacy: return tr("隐私与通知", "Privacy & notifications")
        case .about: return tr("关于", "About")
        }
    }

    var icon: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .recording: return "mic"
        case .transcription: return "text.alignleft"
        case .performance: return "memorychip"
        case .shortcuts: return "keyboard"
        case .storage: return "externaldrive"
        case .privacy: return "lock.shield"
        case .about: return "info.circle"
        }
    }
}

struct UserOptions: Codable, Equatable {
    var interfaceLanguage = "system"
    var appearance = "system"
    var textSize: Double = 14
    var interfaceTextSize = InterfaceTextSize.standard
    var modelVariant: ModelVariant?
    var modelDownloadSource = ModelDownloadSource.auto
    var useForcedAligner = true
    var reduceFillers = true
    var recordingsPath: String?
    var modelCachePath: String?
    var recordingBadge = true
    var hideDockForHotkeys = false
    var startShortcut = Shortcut.start
    var stopShortcut = Shortcut.stop
    var showShortcut = Shortcut.show
    var shortcutsEnabled = true
    var microphoneID = ""
    var captureSources: CaptureSourceMode = .both
    var defaultLanguage = ""
    var autoRefine = true
    var startSound = false
    var stopSound = false
    var completionNotifications = true
    var idleUnloadMinutes = 5
    var memoryLimitPercent: Int = 75
    var closeHintShown = false
    var onboardingComplete = false

    enum CodingKeys: String, CodingKey { case interfaceLanguage, appearance, textSize, interfaceTextSize, modelVariant, modelDownloadSource, useForcedAligner, reduceFillers, recordingsPath, modelCachePath, recordingBadge, hideDockForHotkeys, startShortcut, stopShortcut, showShortcut, shortcutsEnabled, microphoneID, captureSources, defaultLanguage, autoRefine, startSound, stopSound, completionNotifications, idleUnloadMinutes, memoryLimitPercent, closeHintShown, onboardingComplete }
    init() {}
    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        interfaceLanguage = try values.decodeIfPresent(String.self, forKey: .interfaceLanguage) ?? interfaceLanguage
        appearance = try values.decodeIfPresent(String.self, forKey: .appearance) ?? appearance
        textSize = try values.decodeIfPresent(Double.self, forKey: .textSize) ?? textSize
        if let size = try values.decodeIfPresent(String.self, forKey: .interfaceTextSize) {
            interfaceTextSize = InterfaceTextSize(rawValue: size) ?? .standard
        }
        if let variant = try values.decodeIfPresent(String.self, forKey: .modelVariant) {
            modelVariant = ModelVariant(rawValue: variant)
        }
        if let source = try values.decodeIfPresent(String.self, forKey: .modelDownloadSource) {
            modelDownloadSource = ModelDownloadSource(rawValue: source) ?? .auto
        }
        useForcedAligner = try values.decodeIfPresent(Bool.self, forKey: .useForcedAligner) ?? true
        reduceFillers = try values.decodeIfPresent(Bool.self, forKey: .reduceFillers) ?? reduceFillers
        recordingsPath = try values.decodeIfPresent(String.self, forKey: .recordingsPath) ?? recordingsPath
        modelCachePath = try values.decodeIfPresent(String.self, forKey: .modelCachePath) ?? modelCachePath
        recordingBadge = try values.decodeIfPresent(Bool.self, forKey: .recordingBadge) ?? recordingBadge
        hideDockForHotkeys = try values.decodeIfPresent(Bool.self, forKey: .hideDockForHotkeys) ?? hideDockForHotkeys
        startShortcut = try values.decodeIfPresent(Shortcut.self, forKey: .startShortcut) ?? startShortcut
        stopShortcut = try values.decodeIfPresent(Shortcut.self, forKey: .stopShortcut) ?? stopShortcut
        showShortcut = try values.decodeIfPresent(Shortcut.self, forKey: .showShortcut) ?? showShortcut
        shortcutsEnabled = try values.decodeIfPresent(Bool.self, forKey: .shortcutsEnabled) ?? shortcutsEnabled
        microphoneID = try values.decodeIfPresent(String.self, forKey: .microphoneID) ?? microphoneID
        if let raw = try values.decodeIfPresent(String.self, forKey: .captureSources), let mode = CaptureSourceMode(rawValue: raw) {
            captureSources = mode
        }
        defaultLanguage = try values.decodeIfPresent(String.self, forKey: .defaultLanguage) ?? defaultLanguage
        autoRefine = try values.decodeIfPresent(Bool.self, forKey: .autoRefine) ?? autoRefine
        startSound = try values.decodeIfPresent(Bool.self, forKey: .startSound) ?? startSound
        stopSound = try values.decodeIfPresent(Bool.self, forKey: .stopSound) ?? stopSound
        completionNotifications = try values.decodeIfPresent(Bool.self, forKey: .completionNotifications) ?? completionNotifications
        idleUnloadMinutes = try values.decodeIfPresent(Int.self, forKey: .idleUnloadMinutes) ?? idleUnloadMinutes
        memoryLimitPercent = try values.decodeIfPresent(Int.self, forKey: .memoryLimitPercent) ?? memoryLimitPercent
        memoryLimitPercent = min(95, max(50, memoryLimitPercent))
        closeHintShown = try values.decodeIfPresent(Bool.self, forKey: .closeHintShown) ?? closeHintShown
        onboardingComplete = try values.decodeIfPresent(Bool.self, forKey: .onboardingComplete) ?? onboardingComplete
        textSize = min(22, max(12, textSize))
        if ![0, 1, 5, 15].contains(idleUnloadMinutes) { idleUnloadMinutes = 5 }
    }
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    @Published private(set) var options: UserOptions
    @Published var error: String?
    let file: URL

    init(file: URL = AppPaths.dataRoot.appendingPathComponent("settings.json")) {
        self.file = file
        if let data = try? Data(contentsOf: file) {
            do { options = try JSONDecoder().decode(UserOptions.self, from: data) }
            catch {
                options = UserOptions()
                // Keep the malformed file intact; never overwrite it silently.
                self.error = "Settings could not be read. The original file is preserved."
            }
        } else { options = UserOptions() }
    }

    @discardableResult
    func update(_ change: (inout UserOptions) -> Void) -> Bool {
        var next = options
        change(&next)
        next.memoryLimitPercent = min(95, max(50, next.memoryLimitPercent))
        guard next != options else { return true }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if error != nil, let previous = try? Data(contentsOf: file) {
                try previous.write(to: file.deletingLastPathComponent().appendingPathComponent("settings-backup-\(UUID().uuidString).json"), options: .withoutOverwriting)
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(next).write(to: file, options: .atomic)
            options = next
            error = nil
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    func binding<T>(_ keyPath: WritableKeyPath<UserOptions, T>) -> Binding<T> {
        Binding(get: { self.options[keyPath: keyPath] }, set: { value in self.update { $0[keyPath: keyPath] = value } })
    }

    var isChinese: Bool { Self.isChinese(for: options.interfaceLanguage) }
    static func isChinese(for interfaceLanguage: String) -> Bool {
        if interfaceLanguage == "zh-Hans" { return true }
        if interfaceLanguage == "en" { return false }
        return Self.systemInterfaceLanguage(Locale.preferredLanguages) == "zh-Hans"
    }
    static func systemInterfaceLanguage(_ preferred: [String]) -> String {
        guard let primary = preferred.first else { return "en" }
        return Locale(identifier: primary).language.languageCode?.identifier == "zh" ? "zh-Hans" : "en"
    }
    var locale: Locale { Locale(identifier: isChinese ? "zh_Hans" : "en") }
    var colorScheme: ColorScheme? {
        switch options.appearance {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }
    var popupPickerID: String { "\(options.appearance)-\(options.interfaceLanguage)" }
    var recordingsDirectory: URL { options.recordingsPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? AppPaths.dataRoot.appendingPathComponent("Recordings", isDirectory: true) }
    var modelCacheDirectory: URL { options.modelCachePath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? AppPaths.dataRoot.appendingPathComponent("Models", isDirectory: true) }
}

func tr(_ chinese: String, _ english: String) -> String { AppSettings.shared.isChinese ? chinese : english }
private let dateFormatterCache = NSCache<NSString, DateFormatter>()

func formattedDate(_ date: Date, time: Bool = false) -> String {
    let locale = AppSettings.shared.locale
    let key = "\(locale.identifier)|\(time)" as NSString
    if let formatter = dateFormatterCache.object(forKey: key) {
        return formatter.string(from: date)
    }
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = .autoupdatingCurrent
    formatter.dateStyle = .medium
    formatter.timeStyle = time ? .short : .none
    dateFormatterCache.setObject(formatter, forKey: key)
    return formatter.string(from: date)
}

func formattedStartDateTime(_ created: Date) -> String {
    let chinese = AppSettings.shared.isChinese
    let key = (chinese ? "meetingStartZH" : "meetingStartEN") as NSString
    let formatter: DateFormatter
    if let cached = dateFormatterCache.object(forKey: key) {
        formatter = cached
    } else {
        formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = chinese ? "yyyy/MM/dd HH:mm" : "yyyy-MM-dd HH:mm"
        dateFormatterCache.setObject(formatter, forKey: key)
    }
    return formatter.string(from: created)
}

func formattedDurationLabel(_ duration: Double) -> String {
    tr("时长 ", "Duration ") + clockText(duration)
}
