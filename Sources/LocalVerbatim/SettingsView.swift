import SwiftUI
import AVFoundation
import AppKit

struct SettingsView: View {
    @ObservedObject var store: MeetingStore
    var body: some View {
        RefinedSettingsView(store: store)
    }
}

struct MicrophonePicker: View {
    @ObservedObject var diagnostics: AudioDiagnostics
    @ObservedObject private var settings = AppSettings.shared
    var disabled = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledControl(tr("麦克风", "Microphone")) {
                HStack {
                    Picker(tr("麦克风", "Microphone"), selection: settings.binding(\.microphoneID)) {
                        Text(tr("跟随系统默认输入", "Follow system input")).tag("")
                        ForEach(diagnostics.devices) { device in Text(device.name).tag(device.id) }
                        if !settings.options.microphoneID.isEmpty && !diagnostics.devices.contains(where: { $0.id == settings.options.microphoneID }) {
                            Text(tr("已选择的设备未连接", "Selected device disconnected")).tag(settings.options.microphoneID)
                        }
                    }
                    .id(settings.popupPickerID)
                    .disabled(disabled)
                    Button { diagnostics.refresh() } label: { Image(systemName: "arrow.clockwise") }.help(tr("刷新设备", "Refresh devices"))
                }
            }
            Text(tr("设备选择在下一次录音生效。合盖时请使用外接麦克风。", "Device changes apply to the next recording. Use an external microphone with the lid closed.")).uiFont(11).foregroundStyle(.secondary)
        }
    }
}

struct DiagnosticsPanel: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject var diagnostics: AudioDiagnostics
    var allowed: Bool
    var showsTitle = true
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            if showsTitle {
                Text(tr("检查录音声音", "Check your audio")).uiFont(14, weight: .semibold)
            }
            HStack {
                permission(tr("麦克风权限", "Microphone permission"), allowed: diagnostics.microphonePermission == .authorized)
                Spacer(); Button(tr("系统设置…", "System Settings…")) { diagnostics.openPermissionSettings(microphone: true) }
            }
            HStack {
                systemAudioPermission
                Spacer(); Button(tr("系统设置…", "System Settings…")) { diagnostics.openPermissionSettings(microphone: false) }
            }
            Text(tr("试录 10 秒。说一句话，听一声提示音，确认麦克风和电脑声音都能录进去。可在系统设置的“仅系统音频录制”中授权。", "Run a 10-second check. Say a short sentence and let the tone play to verify both tracks. Grant audio access under System Audio Recording Only in System Settings.")).uiFont(11).foregroundStyle(.secondary)
            HStack {
                if diagnostics.running {
                    ProgressView().controlSize(.small)
                    Text(diagnostics.secondsLeft > 0 ? "\(diagnostics.secondsLeft)s" : tr("正在准备…", "Preparing…"))
                    Button(tr("取消测试", "Cancel test")) { Task { await diagnostics.cancel() } }
                } else if !showsTitle && diagnostics.microphonePassed == true && diagnostics.systemPassed == true {
                    Button(tr("再次测试", "Test again")) { diagnostics.start() }.disabled(!allowed)
                } else {
                    Button(tr("开始10秒收音测试", "Run 10-second audio test")) { diagnostics.start() }
                        .buttonStyle(.borderedProminent).tint(AppPalette.accentAction).disabled(!allowed)
                }
                Button(tr("刷新权限", "Refresh permissions")) { diagnostics.refresh() }
            }
            if let message = diagnostics.message { Text(message).uiFont(11).textSelection(.enabled) }
            if let mic = diagnostics.microphonePassed, let system = diagnostics.systemPassed {
                HStack {
                    signal(tr("麦克风", "Microphone"), passed: mic)
                    Button(tr("回放", "Play")) { diagnostics.play("microphone") }
                    Spacer()
                    signal(tr("电脑声音", "System audio"), passed: system)
                    Button(tr("回放", "Play")) { diagnostics.play("system") }
                }.uiFont(11)
            }
        }
    }
    private func permission(_ text: String, allowed: Bool) -> some View {
        Label(text + " · " + (allowed ? tr("已允许", "Allowed") : tr("待授权", "Needs permission")), systemImage: allowed ? "checkmark.circle.fill" : "exclamationmark.circle")
            .uiFont(12).foregroundStyle(allowed ? AppPalette.accent : AppPalette.warning)
    }
    private var systemAudioPermission: some View {
        Group {
            if diagnostics.systemPassed == true {
                Label(tr("系统音频权限 · 已验证", "System audio permission · Verified"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(AppPalette.accent)
            } else if diagnostics.systemPassed == false {
                Label(tr("系统音频权限 · 未检测到声音", "System audio permission · No audio detected"), systemImage: "exclamationmark.circle")
                    .foregroundStyle(AppPalette.warning)
            } else if diagnostics.screenPermission {
                Label(tr("系统音频权限 · 已允许", "System audio permission · Allowed"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(AppPalette.accent)
            } else {
                Label(tr("系统音频权限 · 测试或录音时授权", "System audio permission · Prompted on test or record"), systemImage: "waveform")
                    .foregroundStyle(.secondary)
            }
        }.uiFont(12)
    }
    private func signal(_ text: String, passed: Bool) -> some View {
        Label(text + " · " + (passed ? tr("收到声音", "Audio received") : tr("未检测到声音", "No audio detected")), systemImage: passed ? "checkmark.waveform" : "waveform.slash")
            .foregroundStyle(passed ? AppPalette.accent : AppPalette.warning)
    }
}

struct ModelPanel: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject var store: MeetingStore
    @ObservedObject var manager: ModelManager
    let inSetup: Bool

    init(store: MeetingStore, inSetup: Bool = false) {
        self.store = store
        self.manager = store.modelManager
        self.inSetup = inSetup
    }

    var body: some View {
        let recommended = ModelVariant.recommended()
        let ram = Double(ProcessInfo.processInfo.physicalMemory) / TranscriptionEngine.bytesPerDisplayGB
        VStack(alignment: .leading, spacing: 12) {
            if !inSetup {
                Text(tr("下载语音识别包", "Speech recognition model")).uiFont(14, weight: .semibold)
            }
            Text(String(format: tr("下载一次即可完全离线使用 · 本机共 %g GB 内存", "Download once for fully offline use · %g GB memory installed"), ram))
                .uiFont(11).foregroundStyle(.secondary)
            ForEach([recommended] + ModelVariant.allCases.filter { $0 != recommended }, id: \.self) { variant in
                modelRow(variant, recommended: variant == recommended)
            }
            Picker(tr("模型下载线路", "Download source"), selection: settings.binding(\.modelDownloadSource)) {
                ForEach(ModelDownloadSource.allCases, id: \.self) { source in
                    Text(source.title).tag(source)
                }
            }
            .id(settings.popupPickerID)
            .disabled(manager.busy)
            Text(tr("自动模式会根据网络情况在官方源和国内镜像之间切换。",
                    "Automatic chooses between Hugging Face and the China mirror based on connectivity."))
                .uiFont(11).foregroundStyle(.secondary)
            if let variant = manager.downloadingVariant {
                ModelDownloadProgress(manager: manager, title: variant.title)
            }
            if !manager.lastDownloadWasAligner, let error = manager.error {
                Text(userFacingError(error)).uiFont(11).foregroundStyle(AppPalette.warning).textSelection(.enabled)
            }
        }
    }

    private func modelRow(_ variant: ModelVariant, recommended: Bool) -> some View {
        let downloaded = manager.installed.contains(variant)
        let current = downloaded && manager.activeVariant == variant
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(variant.title + (recommended ? tr(" · 推荐", " · Recommended") : ""))
                    .uiFont(13, weight: .medium)
                Text(variant.plainDescription + " · " + variant.downloadSize)
                    .uiFont(11).foregroundStyle(.secondary)
            }
            Spacer()
            if current {
                Label(tr("使用中", "In use"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(AppPalette.accent).uiFont(12, weight: .medium)
            } else if downloaded {
                Button(tr("切换到此版", "Use this model")) { Task { await store.switchModel(to: variant) } }
                    .buttonStyle(.bordered)
                    .disabled(!store.canSwitchModel)
                    .help(tr("空闲时可以切换模型。", "Switch models when recording and transcription are idle."))
            } else {
                if recommended {
                    Button(tr("下载", "Download")) { manager.start(variant) }
                        .buttonStyle(.borderedProminent).tint(AppPalette.accentAction)
                        .disabled(manager.busy || store.migrating || store.switchingModel)
                } else {
                    Button(tr("下载", "Download")) { manager.start(variant) }
                        .buttonStyle(.bordered)
                        .disabled(manager.busy || store.migrating || store.switchingModel)
                }
            }
        }.padding(10)
            .background(AppPalette.cardSubtle, in: RoundedRectangle(cornerRadius: 8))
    }
}

struct AlignerPanel: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var store: MeetingStore
    @ObservedObject private var manager: ModelManager
    @ObservedObject private var engine: TranscriptionEngine
    let inSetup: Bool

    init(store: MeetingStore, inSetup: Bool = false) {
        self.store = store
        manager = store.modelManager
        engine = store.engine
        self.inSetup = inSetup
    }

    var body: some View {
        let unavailable = store.migrating || store.switchingModel || manager.busy
        VStack(alignment: .leading, spacing: 10) {
            if !inSetup {
                Text(tr("精准时间戳增强包（可选）", "Precise timestamps add-on (optional)"))
                    .uiFont(14, weight: .semibold)
                Text(tr("下载后（约 \(AlignerModel.downloadSize)），二次识别会自动对齐每句话的起止时间，长段落会按句子拆开，点哪句就能精准回放哪一句。不下载也可以正常录音和转写。",
                        "Optional (~\(AlignerModel.downloadSize)). During the second pass, aligns exact start and end times for each sentence so long chunks split cleanly and clicking any line plays that exact sentence. Recording and transcription work without the add-on."))
                    .uiFont(11).foregroundStyle(.secondary)
            }
            if manager.downloadingAligner {
                ModelDownloadProgress(manager: manager)
            } else if manager.alignerInstalled {
                HStack {
                    Label(tr("已安装", "Installed"), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(AppPalette.accent).uiFont(12, weight: .medium)
                    Spacer()
                    if !inSetup {
                        Button(tr("删除", "Remove")) { manager.removeAligner() }
                            .disabled(unavailable || store.recording || engine.pendingCount > 0)
                    }
                }
                Toggle(tr("二次识别时启用精准时间戳", "Use precise timestamps in second pass"),
                       isOn: settings.binding(\.useForcedAligner))
            } else {
                Button(tr("下载", "Download")) { manager.startAligner() }
                    .buttonStyle(.borderedProminent).tint(AppPalette.accentAction).disabled(unavailable)
                if manager.lastDownloadWasAligner && manager.phase == "paused" {
                    Text(manager.status).uiFont(11).foregroundStyle(.secondary)
                }
            }
            if manager.lastDownloadWasAligner, let error = manager.error {
                Text(userFacingError(error)).uiFont(11).foregroundStyle(AppPalette.warning).textSelection(.enabled)
            }
        }
    }
}

private struct ModelDownloadProgress: View {
    @Environment(\.locale) private var locale
    @ObservedObject var manager: ModelManager
    var title: String? = nil

    var body: some View {
        let _ = locale
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: manager.fraction)
            HStack {
                let percent = "\(Int(manager.fraction * 100))%"
                Text([title, manager.status, manager.downloadHost, percent].compactMap { $0 }.joined(separator: " · "))
                    .monospacedDigit()
                Spacer()
                Button(tr("暂停", "Pause")) { manager.pause() }
            }.uiFont(11)
        }
    }
}

struct IdleMemoryUnloadControl: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        let title = tr("空闲多久后自动释放电脑内存", "Free up memory when idle")
        LabeledControl(title) {
            Picker(title, selection: settings.binding(\.idleUnloadMinutes)) {
                Text(tr("从不", "Never")).tag(0)
                Text(tr("1分钟", "1 minute")).tag(1)
                Text(tr("5分钟", "5 minutes")).tag(5)
                Text(tr("15分钟", "15 minutes")).tag(15)
            }
            .id(settings.popupPickerID)
            .frame(maxWidth: 280, alignment: .leading)
        }
    }
}

struct MemoryLimitControl: View {
    @ObservedObject private var settings = AppSettings.shared
    let variant: ModelVariant

    var body: some View {
        let title = tr("电脑内存使用上限", "Memory safety limit")
        let percent = settings.options.memoryLimitPercent
        let totalGB = Double(TranscriptionEngine.installedRAM) / TranscriptionEngine.bytesPerDisplayGB
        let limitGB = Double(TranscriptionEngine.memoryLimitBytes(percent: percent)) / TranscriptionEngine.bytesPerDisplayGB
        let limit = String(format: "%.1f", limitGB)
        let total = String(format: "%g", totalGB)
        let needGB = variant == .bf16 ? 6 : 4
        let slider = Binding<Double>(
            get: { Double(settings.options.memoryLimitPercent) },
            set: { value in settings.update { $0.memoryLimitPercent = Int(value.rounded()) } }
        )

        VStack(alignment: .leading, spacing: 9) {
            Text(title).uiFont(14, weight: .semibold)
            Text(tr("最多使用 \(percent)%（约 \(limit) GB / 共 \(total) GB）", "Up to \(percent)% (~\(limit) GB of \(total) GB)"))
                .uiFont(12, weight: .medium).monospacedDigit()
            HStack(spacing: 10) {
                Text(tr("更省内存", "Save memory"))
                Slider(value: slider, in: 50...95, step: 5) { Text(title) }
                    .labelsHidden().accessibilityValue("\(percent)%")
                Text(tr("速度更快", "Faster"))
            }.uiFont(11).foregroundStyle(.secondary)
            Text(tr("默认 75%，兼顾电脑流畅与转写速度。达到上限时仅自动暂停文字转写，当前录音仍会继续完整保存。调高上限可让二次识别同时处理多段录音。",
                    "The 75% default balances system responsiveness and transcription speed. At the limit, transcription pauses automatically while the current recording continues saving in full. A higher limit can let the second pass process more clips in parallel."))
                .uiFont(11).foregroundStyle(.secondary)
            if limitGB < Double(needGB) {
                Label(tr("当前上限约 \(limit) GB，所选语音包通常需要约 \(needGB) GB，建议适当调高或改用轻量版。",
                         "The current limit (~\(limit) GB) is tight for this speech model (typically ~\(needGB) GB). Consider raising the limit or switching to the Lightweight version."),
                      systemImage: "info.circle")
                    .uiFont(11)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(AppPalette.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }
}

struct SetupView: View {
    @ObservedObject var store: MeetingStore
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var manager: ModelManager
    @ObservedObject private var diagnostics: AudioDiagnostics
    @State private var step = Step.language

    init(store: MeetingStore) {
        self.store = store
        manager = store.modelManager
        diagnostics = store.diagnostics
    }

    private enum Step: Int, CaseIterable {
        case language, speechModel, timestamps, audioCheck

        var label: String {
            switch self {
            case .language: return tr("语言", "Languages")
            case .speechModel: return tr("语音包", "Speech model")
            case .timestamps: return tr("时间戳", "Timestamps")
            case .audioCheck: return tr("收音测试", "Audio check")
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    page
                }
                .padding(.horizontal, 28).padding(.vertical, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(step)
            Divider()
            footer
        }
        .frame(width: 620, height: 540)
        .background(AppPalette.canvas)
        .tint(AppPalette.accent)
        .interfaceTypography(settings.options.interfaceTextSize)
        .interactiveDismissDisabled(manager.busy || diagnostics.running)
        .onAppear {
            step = .language
            diagnostics.refresh()
            manager.refresh()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                Image(nsImage: AppBrand.icon).resizable().interpolation(.high)
                    .frame(width: 36, height: 36).accessibilityHidden(true)
                Text(tr("准备使用澄录", "Set up LucidRec")).uiFont(20, weight: .bold)
            }
            HStack(spacing: 10) {
                ForEach(Step.allCases, id: \.self) { item in
                    let current = item == step
                    let completed = item.rawValue < step.rawValue
                    HStack(spacing: 6) {
                        Group {
                            if completed {
                                Image(systemName: "checkmark").accessibilityHidden(true)
                            } else {
                                Text("\(item.rawValue + 1)").monospacedDigit().accessibilityHidden(true)
                            }
                        }
                        .uiFont(10, weight: .semibold)
                        .frame(width: 21, height: 21)
                        .foregroundStyle(current ? .white : completed ? AppPalette.accent : Color.secondary)
                        .background(current ? AppPalette.accentAction : completed ? AppPalette.accentSoft : AppPalette.cardSubtle, in: Circle())
                        Text(item.label).uiFont(11, weight: current ? .semibold : .regular).fixedSize()
                    }
                    .foregroundStyle(current || completed ? Color.primary : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(item.label)
                    .accessibilityAddTraits(current ? .isSelected : [])
                    .accessibilityValue(completed ? tr("已完成", "Completed") : current ? tr("当前步骤", "Current step") : "")
                }
            }
        }
        .padding(.horizontal, 28).padding(.vertical, 18)
        .background(AppPalette.card)
    }

    @ViewBuilder
    private var page: some View {
        switch step {
        case .language:
            heading(tr("界面语言", "Interface language"))
            Picker(tr("界面语言", "Interface language"), selection: settings.binding(\.interfaceLanguage)) {
                Text(tr("跟随系统", "Follow system")).tag("system")
                Text("简体中文").tag("zh-Hans")
                Text("English").tag("en")
            }
            .labelsHidden().pickerStyle(.segmented).tint(AppPalette.accentAction).frame(maxWidth: 360)
            Text(tr("跟随系统会使用此 Mac 的首选界面语言。", "Follow system uses this Mac’s preferred interface language."))
                .uiFont(11).foregroundStyle(.secondary)
            DefaultSpeechLanguageControl(language: Binding(
                get: { settings.options.defaultLanguage },
                set: { value in
                    let original = settings.options.defaultLanguage
                    let updateInitialDraft = !settings.options.onboardingComplete &&
                        store.selected?.status == "draft" && store.selected?.language == original
                    if settings.update({ $0.defaultLanguage = value }), updateInitialDraft {
                        store.updateLanguage(value)
                    }
                }
            ))
            .padding(.top, 8)
        case .speechModel:
            heading(tr("下载语音识别包", "Download a speech model"))
            ModelPanel(store: store, inSetup: true)
        case .timestamps:
            heading(tr("精准时间戳增强包（可选）", "Precise timestamps · Optional"))
            Text("Qwen3-ForcedAligner-0.6B-8bit · \(AlignerModel.downloadSize)")
                .uiFont(11).foregroundStyle(.secondary)
            Text(tr("安装后，二次识别会精准对齐每句话的起止时间，长段落按句拆开，点哪句就能只回放那一句。跳过也能正常录音转写，以后可以在「设置 → 转写」里补装。",
                    "During the second pass, the add-on splits long passages into sentences and finds their exact start and end times so you can play a single sentence. Recording and transcription work either way. You can install it later in Settings → Transcription."))
                .uiFont(13).foregroundStyle(.secondary)
            AlignerPanel(store: store, inSetup: true)
        case .audioCheck:
            heading(tr("权限与 10 秒收音测试", "Permissions & audio check"))
            MicrophonePicker(diagnostics: diagnostics, disabled: store.recording || store.starting || diagnostics.running)
            Divider()
            DiagnosticsPanel(diagnostics: diagnostics, allowed: store.canStart, showsTitle: false)
        }
    }

    private var canGoBack: Bool {
        switch step {
        case .language: return false
        case .speechModel: return !manager.busy
        case .timestamps: return !manager.downloadingAligner
        case .audioCheck: return !diagnostics.running
        }
    }

    private var audioPassed: Bool { diagnostics.microphonePassed == true && diagnostics.systemPassed == true }

    private var footer: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if let error = settings.error {
                Text(userFacingError(error)).uiFont(11).foregroundStyle(AppPalette.warning)
            }
            HStack(spacing: 10) {
                if step != .language {
                    Button(tr("上一步", "Back")) {
                        if let previous = Step(rawValue: step.rawValue - 1) { step = previous }
                    }
                    .disabled(!canGoBack)
                }
                Spacer(minLength: 8)
                switch step {
                case .language:
                    continueButton(tr("下一步", "Continue"))
                case .speechModel:
                    let ready = manager.available && !manager.busy
                    if !ready {
                        Text(!manager.busy && !manager.installed.isEmpty
                             ? tr("请选择已下载的语音识别包后再继续", "Select an installed speech model to continue")
                             : tr("请先下载语音识别包后再继续", "Download a speech model to continue"))
                            .uiFont(11).foregroundStyle(.secondary)
                    }
                    continueButton(tr("下一步", "Continue")).disabled(!ready)
                case .timestamps:
                    continueButton(manager.alignerInstalled || manager.downloadingAligner
                                   ? tr("下一步", "Continue") : tr("先跳过，下一步", "Skip for now"))
                        .disabled(manager.downloadingAligner)
                case .audioCheck:
                    if !audioPassed {
                        Button(tr("稍后再测，先进入", "Skip test for now"), action: finish)
                            .disabled(diagnostics.running)
                    }
                    Button(tr("完成，进入会议", "Done, open meetings"), action: finish)
                        .buttonStyle(.borderedProminent).tint(AppPalette.accentAction)
                        .disabled(diagnostics.running || !audioPassed)
                }
            }
        }
        .padding(.horizontal, 28).padding(.vertical, 14)
        .background(AppPalette.card)
    }

    private func heading(_ title: String) -> some View {
        Text(title).uiFont(17, weight: .semibold).accessibilityAddTraits(.isHeader)
    }

    private func continueButton(_ label: String) -> some View {
        Button(label) {
            if let next = Step(rawValue: step.rawValue + 1) { step = next }
        }
        .buttonStyle(.borderedProminent).tint(AppPalette.accentAction)
        .keyboardShortcut(.defaultAction)
    }

    private func finish() {
        if settings.update({ $0.onboardingComplete = true }) { store.showSetup = false }
    }
}

struct SpeechLanguageSelector: View {
    @Environment(\.locale) private var locale
    @Binding var language: String
    var inline = false
    @State private var showingChoices = false

    var body: some View {
        let _ = locale
        if inline {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    languageOption(nil)
                    ForEach(SpeechLanguage.allCases) { languageOption($0) }
                }
                helper
            }
        } else {
            Button { showingChoices.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "globe").foregroundStyle(AppPalette.accent).accessibilityHidden(true)
                    Text(SpeechLanguage.summary(for: language))
                    Image(systemName: "chevron.up.chevron.down").uiFont(8, weight: .semibold)
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            .buttonStyle(RefinedCapsuleButtonStyle(fill: AppPalette.card, foreground: .primary,
                                                  hoverFill: AppPalette.cardSubtle, border: AppPalette.hairline,
                                                  horizontal: 10, vertical: 5))
            .accessibilityLabel(tr("识别语言", "Speech language"))
            .accessibilityValue(SpeechLanguage.summary(for: language))
            .fixedSize()
            .popover(isPresented: $showingChoices, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 7) {
                    languageOption(nil)
                    ForEach(SpeechLanguage.allCases) { languageOption($0) }
                    helper.padding(.top, 3)
                }
                .padding(14).frame(width: 310, alignment: .leading)
            }
        }
    }

    private var helper: some View {
        Text(tr("单选一种语言会锁定识别语种；多选或选「自动」时自动识别中英粤混合发言。",
                "One language locks recognition to that language. Multiple selections or Auto detect mixed Mandarin, English, and Cantonese speech."))
            .uiFont(11).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func languageOption(_ option: SpeechLanguage?) -> some View {
        let selection = SpeechLanguage.selected(from: language)
        let chosen = option.map { selection.contains($0) } ?? selection.isEmpty
        let title = option?.label ?? tr("自动", "Auto")
        let binding = Binding(get: { chosen }, set: { _ in
            guard let option else { language = ""; return }
            var updated = SpeechLanguage.selected(from: language)
            if !updated.insert(option).inserted { updated.remove(option) }
            language = SpeechLanguage.encode(updated)
        })
        return Toggle(title, isOn: binding)
            .toggleStyle(.checkbox).tint(AppPalette.accentAction)
            .uiFont(12).fixedSize()
            .padding(.horizontal, inline ? 9 : 2).padding(.vertical, inline ? 5 : 2)
            .background(inline ? (chosen ? AppPalette.accentSoft : AppPalette.cardSubtle) : .clear, in: Capsule())
    }
}

struct DefaultSpeechLanguageControl: View {
    @Environment(\.locale) private var locale
    @Binding var language: String

    var body: some View {
        let _ = locale
        VStack(alignment: .leading, spacing: 7) {
            Text(tr("默认识别语言", "Default speech language")).uiFont(14, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            SpeechLanguageSelector(language: $language, inline: true)
        }
    }
}

struct ReduceFillersControl: View {
    @Environment(\.locale) private var locale
    @Binding var isOn: Bool

    var body: some View {
        let _ = locale
        VStack(alignment: .leading, spacing: 5) {
            Toggle(tr("精简语气词和重复", "Reduce fillers and spoken repeats"), isOn: $isOn)
            Text(tr("阅读和导出时自动隐藏纯语气词段落并合并明显口头重复，不会修改保存的模型原稿。",
                    "Reading and export hide filler-only passages and merge obvious spoken repeats. The saved model transcript stays intact."))
                .uiFont(11).foregroundStyle(.secondary)
        }
    }
}
