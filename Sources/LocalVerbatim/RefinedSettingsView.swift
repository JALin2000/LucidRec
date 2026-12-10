import SwiftUI
import AppKit

struct RefinedSettingsView: View {
    @ObservedObject var store: MeetingStore
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var hotkeys = HotkeyManager.shared
    @ObservedObject private var experience = AppExperience.shared
    @State private var hoveredCategory: SettingsCategory?
    private var category: SettingsCategory { store.settingsCategory }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(tr("设置", "Settings")).uiFont(19, weight: .semibold)
                Spacer()
                Button(tr("完成", "Done")) { store.showSettings = false }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(RefinedCapsuleButtonStyle(fill: AppPalette.cardSubtle, horizontal: 14))
            }
            .padding(.horizontal, 19).padding(.vertical, 13)
            .background(AppPalette.card)
            Rectangle().fill(AppPalette.hairline).frame(height: 1)
            HStack(spacing: 0) {
                categories
                Rectangle().fill(AppPalette.hairline).frame(width: 1)
                detail
            }
        }
        .frame(width: 850, height: 660)
        .background(AppPalette.canvas)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(AppPalette.hairline).allowsHitTesting(false) }
        .environment(\.locale, settings.locale)
        .tint(AppPalette.accent)
        .interfaceTypography(settings.options.interfaceTextSize)
        .onAppear { store.diagnostics.refresh(); experience.refreshSystemPreferences() }
    }

    private var categories: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(SettingsCategory.allCases, id: \.self) { item in
                let selected = item == category
                Button { store.settingsCategory = item } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.icon)
                            .uiFont(12, weight: .medium)
                            .foregroundStyle(selected ? AppPalette.accent : Color.secondary)
                            .frame(width: 25, height: 25)
                            .background(selected ? AppPalette.accentSoft : AppPalette.cardSubtle,
                                        in: RoundedRectangle(cornerRadius: 7))
                            .accessibilityHidden(true)
                        Text(item.label)
                            .uiFont(12, weight: selected ? .semibold : .medium)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .refinedSurface(selected ? AppPalette.card : hoveredCategory == item ? AppPalette.cardSubtle : .clear,
                                    radius: 9, border: selected ? AppPalette.accentBorder : .clear)
                    .foregroundStyle(selected ? AppPalette.accent : Color.primary)
                    .contentShape(RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .onHover { hoveredCategory = $0 ? item : hoveredCategory == item ? nil : hoveredCategory }
            }
            Spacer()
        }
        .padding(11)
        .frame(width: 216)
        .background(AppPalette.sidebar)
    }

    private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(category.label).uiFont(24, weight: .bold).accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 2)
                if let error = settings.error ?? experience.error {
                    Label(userFacingError(error), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(AppPalette.warning).uiFont(11).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12).refinedSurface(AppPalette.warningSoft, radius: 11)
                }
                switch category {
                case .general: general
                case .recording: recording
                case .transcription: transcription
                case .performance: performance
                case .shortcuts: shortcuts
                case .storage: storage
                case .privacy: privacy
                case .about: about
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(category)
        .background(AppPalette.canvas)
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard(title: tr("语言与外观", "Language & appearance")) {
                LabeledControl(tr("界面语言", "Interface language")) {
                    Picker(tr("界面语言", "Interface language"), selection: settings.binding(\.interfaceLanguage)) {
                        Text(tr("跟随系统", "Follow system")).tag("system")
                        Text("简体中文").tag("zh-Hans"); Text("English").tag("en")
                    }
                    .pickerStyle(.segmented).tint(AppPalette.accentAction).frame(maxWidth: 420, alignment: .leading)
                }
                Text(tr("只改变界面和导出标签，不翻译会议原文。", "Changes interface and export labels. Meeting content stays in its original language.")).uiFont(11).foregroundStyle(.secondary)
                LabeledControl(tr("外观", "Appearance")) {
                    Picker(tr("外观", "Appearance"), selection: settings.binding(\.appearance)) {
                        Text(tr("跟随系统", "Follow system")).tag("system")
                        Text(tr("浅色", "Light")).tag("light"); Text(tr("深色", "Dark")).tag("dark")
                    }.pickerStyle(.segmented).tint(AppPalette.accentAction).frame(maxWidth: 420, alignment: .leading)
                }
                LabeledControl(tr("界面字号", "Interface text size")) {
                    Picker(tr("界面字号", "Interface text size"), selection: settings.binding(\.interfaceTextSize)) {
                        Text(tr("小", "Small")).tag(InterfaceTextSize.small)
                        Text(tr("标准", "Standard")).tag(InterfaceTextSize.standard)
                        Text(tr("大", "Large")).tag(InterfaceTextSize.large)
                    }.pickerStyle(.segmented).tint(AppPalette.accentAction).frame(maxWidth: 360, alignment: .leading)
                }
                HStack { Text(tr("逐字稿字号", "Transcript text size")).fixedSize(); Slider(value: settings.binding(\.textSize), in: 12...22, step: 1); Text("\(Int(settings.options.textSize)) pt").monospacedDigit().fixedSize() }
            }
            SettingsCard(title: tr("启动与窗口", "Startup & windows")) {
                Toggle(tr("登录 Mac 时启动", "Launch at login"), isOn: Binding(get: { experience.launchAtLogin }, set: experience.setLaunchAtLogin))
                Text(tr("启动应用不会自动录音。关闭窗口后，录音和转写会继续；可从菜单栏或快捷键重新打开。退出应用会先保存录音。", "Launching the app never starts recording. Closing the window keeps recording and transcription running. Reopen it from the menu bar or a shortcut. Quitting saves the recording first.")).uiFont(11).foregroundStyle(.secondary)
                Button(tr("重新查看使用向导", "Show setup guide")) {
                    store.showSettings = false
                    store.showSetup = true
                }
            }
        }
    }

    private var recording: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard(title: tr("输入设备", "Input device")) {
                LabeledControl(tr("录音来源", "Recording sources")) {
                    Picker(tr("录音来源", "Recording sources"), selection: settings.binding(\.captureSources)) {
                        ForEach(CaptureSourceMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .id(settings.options.interfaceLanguage)
                    .pickerStyle(.segmented).tint(AppPalette.accentAction)
                    .disabled(store.recording || store.starting || store.diagnostics.running)
                }
                MicrophonePicker(diagnostics: store.diagnostics, disabled: store.recording || store.starting || store.diagnostics.running)
                Toggle(tr("录音时图标显示红点", "Show a red recording indicator on app icons"), isOn: settings.binding(\.recordingBadge))
                Text(tr("控制 Dock 和菜单栏的应用图标。关闭后图标保持不变，窗口内仍显示录音状态。", "Controls the Dock and menu bar icons. When off, icons stay unchanged; the window still shows recording status.")).uiFont(11).foregroundStyle(.secondary)
                Toggle(tr("开始录音时播放提示音", "Play a sound when recording starts"), isOn: settings.binding(\.startSound))
                Toggle(tr("停止录音时播放提示音", "Play a sound when recording stops"), isOn: settings.binding(\.stopSound))
            }
            SettingsCard {
                DiagnosticsPanel(diagnostics: store.diagnostics, allowed: !store.recording && !store.starting && !store.stopping && !store.migrating && !store.switchingModel)
            }
        }
    }

    private var transcription: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard(title: tr("新会议的默认设置", "Defaults for new meetings")) {
                DefaultSpeechLanguageControl(language: settings.binding(\.defaultLanguage))
                Toggle(tr("录音结束后自动再校对一遍（会保留第一遍原稿）", "Automatically run a second pass after recording (keeps the first draft)"), isOn: settings.binding(\.autoRefine))
                Text(tr("术语和背景仍沿用上一场会议。上述默认设置不改动已有会议。", "Terms and background carry over from your last meeting. These defaults do not change existing meetings.")).uiFont(11).foregroundStyle(.secondary)
            }
            SettingsCard {
                ReduceFillersControl(isOn: settings.binding(\.reduceFillers))
            }
            SettingsCard {
                ModelPanel(store: store)
            }
            SettingsCard {
                AlignerPanel(store: store)
            }
        }
    }

    private var performance: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard {
                MemoryLimitControl(variant: store.modelManager.activeVariant)
            }
            SettingsCard {
                IdleMemoryUnloadControl()
            }
        }
    }

    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard(title: tr("全局快捷键", "Global shortcuts")) {
                Toggle(tr("启用全局快捷键", "Enable global shortcuts"), isOn: Binding(get: { settings.options.shortcutsEnabled }, set: { value in
                    var options = settings.options; options.shortcutsEnabled = value; _ = hotkeys.configure(options, persist: true)
                }))
                shortcutRow(tr("开始录音", "Start recording"), keyPath: \.startShortcut)
                shortcutRow(tr("停止录音", "Stop recording"), keyPath: \.stopShortcut)
                shortcutRow(tr("显示主窗口", "Show main window"), keyPath: \.showShortcut)
                Button(tr("恢复默认快捷键", "Restore default shortcuts")) { hotkeys.restoreDefaults() }
                if let error = hotkeys.error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(AppPalette.warning).uiFont(11) }
            }
            SettingsCard(title: tr("Dock 图标", "Dock icon")) {
                Toggle(tr("快捷键录音时隐藏 Dock 图标", "Hide the Dock icon for shortcut-started recordings"), isOn: settings.binding(\.hideDockForHotkeys))
                Text(tr("仅当本场录音通过快捷键启动时生效。不弹出窗口，停止时也不抢焦点。菜单栏入口始终保留；“显示主窗口”会恢复 Dock 图标。界面按钮启动的录音不受影响。", "Applies only to recordings started with a shortcut. The window stays hidden and stopping does not take focus. The menu bar remains available. Show Main Window restores the Dock icon. Recordings started with the on-screen button are unaffected.")).uiFont(11).foregroundStyle(.secondary)
                Text(tr("macOS 自己的麦克风和系统音频指示由系统管理，仍会显示。", "macOS microphone and system audio privacy indicators remain visible.")).uiFont(11).foregroundStyle(.secondary)
            }
        }
    }

    private func shortcutRow(_ label: String, keyPath: WritableKeyPath<UserOptions, Shortcut>) -> some View {
        HStack { Text(label).fixedSize(); Spacer(); ShortcutRecorder(value: settings.options[keyPath: keyPath]) { hotkeys.change(keyPath, to: $0) }.frame(width: 185, height: 28) }
            .disabled(!settings.options.shortcutsEnabled)
    }

    private var storage: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard(title: tr("录音与会议", "Recordings & meetings")) {
                Text(AppPaths.recordings.path).uiFont(11, design: .monospaced).textSelection(.enabled)
                Text(tr("可用空间：", "Available space: ") + StorageMigration.freeSpace(at: AppPaths.recordings)).uiFont(11).foregroundStyle(.secondary)
                HStack {
                    Button(tr("更改录音库位置…", "Change library location…")) { store.chooseStorageLocation(models: false) }.disabled(!store.canMigrate)
                    Button(tr("在 Finder 中打开", "Show in Finder")) { NSWorkspace.shared.open(AppPaths.recordings) }
                }
                if store.libraryUnavailable { Button(tr("重新读取录音库", "Reconnect recording library")) { store.reloadLibrary() } }
            }
            SettingsCard(title: tr("模型缓存", "Model cache")) {
                Text(AppSettings.shared.modelCacheDirectory.path).uiFont(11, design: .monospaced).textSelection(.enabled)
                Text(tr("当前模型：", "Current model: ") + AppPaths.model.path).uiFont(11).foregroundStyle(.secondary).textSelection(.enabled)
                Button(tr("更改模型位置…", "Change model location…")) { store.chooseStorageLocation(models: true) }.disabled(!store.canMigrate || !store.modelManager.available)
                Text(tr("迁移会复制全部文件并校验，成功后才切换位置。原文件保留，不自动删除。录音、转写或收音测试期间不能迁移。", "Migration copies and verifies every file before changing locations. Original files are retained. Finish recording, transcription or audio tests before migrating.")).uiFont(11).foregroundStyle(.secondary)
                if store.migrating { ProgressView() }
                if let message = store.migrationMessage { Text(userFacingError(message)).uiFont(11).textSelection(.enabled) }
            }
        }
    }

    private var privacy: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard(title: tr("本地处理", "Local processing")) {
                Label(tr("录音和逐字稿保存在本机", "Audio and transcripts stay on this Mac"), systemImage: "lock.shield")
                Text(tr("仅当你选择下载模型时会连接模型托管服务。录音和识别不调用云端转写服务，也不上传会议内容。", "Only a model download connects to the model host. Recording and transcription do not use a cloud transcription service or upload meeting content.")).uiFont(11).foregroundStyle(.secondary)
            }
            SettingsCard(title: tr("通知", "Notifications")) {
                Toggle(tr("逐字稿完成时通知", "Notify when a transcript is ready"), isOn: settings.binding(\.completionNotifications))
                Text(tr("通知只显示通用完成提示，不包含会议名称或逐字稿。", "Notifications use a generic completion message, without meeting names or transcript text.")).uiFont(11).foregroundStyle(.secondary)
                HStack {
                    Text(experience.notificationsAllowed ? tr("系统通知已允许", "System notifications allowed") : tr("尚未允许系统通知", "System notifications not allowed")).uiFont(11)
                    if !experience.notificationsAllowed { Button(tr("允许系统通知…", "Allow system notifications…")) { experience.requestNotifications() } }
                    Button(tr("刷新", "Refresh")) { experience.refreshSystemPreferences() }
                }
            }
        }
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsCard {
                HStack(spacing: 14) {
                    Image(nsImage: AppBrand.icon).resizable().interpolation(.high).frame(width: 60, height: 60).accessibilityHidden(true)
                    Text(AppIdentity.displayName).uiFont(30, weight: .bold)
                    Text(AppSettings.shared.isChinese ? AppIdentity.englishName : AppIdentity.chineseName).uiFont(12).foregroundStyle(.secondary)
                }
                Text((Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.6.2") + tr(" · Mac 试用版", " · Mac preview"))
                Text(tr("本地双路会议录音，支持普通话、英语和粤语转写。", "Local microphone and system-audio recording with Mandarin, English, and Cantonese transcription."))
                Text("Qwen3-ASR-1.7B · MLX").uiFont(11).foregroundStyle(.secondary)
                Text(memorySafetyDescription(percent: settings.options.memoryLimitPercent)).uiFont(11).foregroundStyle(.secondary)
                Button(tr("打开本地数据目录", "Open local data folder")) { NSWorkspace.shared.open(AppPaths.dataRoot) }
                Link(tr("在 GitHub 查看源码和发行版", "View source and releases on GitHub"), destination: URL(string: "https://github.com/JALin2000/LucidRec")!)
                    .uiFont(11)
            }
        }
    }
}

private struct SettingsCard<Content: View>: View {
    var title: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if let title {
                Text(title).uiFont(14, weight: .semibold).accessibilityAddTraits(.isHeader)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .refinedSurface(AppPalette.card, radius: 12)
    }
}
