import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct RefinedContentView: View {
    @ObservedObject var store: MeetingStore
    let engine: TranscriptionEngine
    let capture: AudioCapture
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var libraryDropTarget: LibraryDropTarget?
    @State private var libraryDropGeometry = LibraryDropGeometry()
    @State private var libraryDropEventMonitor: Any?
    @State private var expandedLibraryFolders: Set<String> = []
    @State private var showRecognitionHints = false
    @State private var showTemplateSheet = false
    @State private var templateName = ""
    @State private var meetingToDelete: Meeting?
    @State private var showTranscriptVersions = false

    private let pageInset: CGFloat = 25

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: settings.options.interfaceTextSize == .large ? 264 : 244)
            Rectangle().fill(AppPalette.hairline).frame(width: 1)
            VStack(spacing: 0) {
                header
                banners
                GeometryReader { geometry in
                    // Both panes remain mounted. Switching tabs changes visibility,
                    // preserving each scroll view's exact offset and note selection.
                    ZStack(alignment: .topLeading) {
                        readingPane(notes: false, viewportHeight: geometry.size.height)
                            .opacity(store.tab == "transcript" ? 1 : 0)
                            .allowsHitTesting(store.tab == "transcript")
                            .accessibilityHidden(store.tab != "transcript")
                        readingPane(notes: true, viewportHeight: geometry.size.height)
                            .opacity(store.tab == "notes" ? 1 : 0)
                            .allowsHitTesting(store.tab == "notes")
                            .accessibilityHidden(store.tab != "notes")
                    }
                }
                RefinedFooterBar(engine: engine, store: store, memoryLimitPercent: settings.options.memoryLimitPercent, inset: pageInset)
            }
            .background(AppPalette.canvas)
        }
        .background(AppPalette.canvas)
        .frame(minWidth: 980, minHeight: 710)
        .environment(\.locale, settings.locale)
        .tint(AppPalette.accent)
        .onChange(of: store.selectedID) { _, _ in
            showRecognitionHints = false
            showTranscriptVersions = false
            setLibraryDropTarget(nil)
        }
        .onChange(of: store.importingAudio) { _, _ in setLibraryDropTarget(nil) }
        .onChange(of: store.tab) { _, _ in showTranscriptVersions = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            showTranscriptVersions = false
            endLibraryDrag()
        }
        .onDisappear { endLibraryDrag() }
        .alert(tr("删除这场会议？", "Delete this meeting?"), isPresented: Binding(
            get: { meetingToDelete != nil }, set: { if !$0 { meetingToDelete = nil } }
        ), presenting: meetingToDelete) { meeting in
            Button(tr("删除会议及录音", "Delete meeting and audio"), role: .destructive) { store.deleteMeeting(meeting.id) }
            Button(tr("取消", "Cancel"), role: .cancel) {}
        } message: { meeting in
            Text(tr("“", "“") + meeting.title + tr("”的录音、全部逐字稿和笔记将一起移到系统废纸篓，可从废纸篓恢复。", "”: the saved audio, all transcripts and notes will move to Trash, where they can be recovered."))
        }
        .disabled(store.showSettings)
        .accessibilityHidden(store.showSettings)
        .overlay {
            if store.showSettings {
                ZStack {
                    Color.black.opacity(0.18)
                        .contentShape(Rectangle())
                        .onTapGesture { store.showSettings = false }
                        .accessibilityHidden(true)
                    SettingsView(store: store)
                        .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
                }
                .onExitCommand { store.showSettings = false }
            }
        }
        .contentShape(Rectangle())
        .coordinateSpace(name: LibraryDropBounds.coordinateSpace)
        .onPreferenceChange(LibraryDropBounds.self) { libraryDropGeometry.bounds = $0 }
        .onDrop(of: [.fileURL, .utf8PlainText], delegate: libraryDrop)
        .overlay {
            if libraryDropTarget == .main {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(AppPalette.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(AppPalette.accentSoft.opacity(0.35), in: RoundedRectangle(cornerRadius: 14))
                    .padding(8)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .interfaceTypography(settings.options.interfaceTextSize)
        .sheet(isPresented: $store.showSetup) {
            SetupView(store: store)
                .environment(\.locale, settings.locale)
                .preferredColorScheme(settings.colorScheme)
        }
        .sheet(isPresented: $showTemplateSheet) {
            VStack(alignment: .leading, spacing: 18) {
                Text(tr("保存常用术语模板", "Save term template")).uiFont(14, weight: .semibold)
                Text(tr("保存当前会议的术语和背景，之后可直接选用。", "Save the current terms and background for reuse."))
                    .uiFont(12).foregroundStyle(.secondary)
                TextField(tr("模板名称", "Template name"), text: $templateName).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button(tr("取消", "Cancel")) { showTemplateSheet = false }
                    Button(tr("保存", "Save")) { store.saveCurrentAsTemplate(name: templateName); showTemplateSheet = false }
                        .buttonStyle(.borderedProminent).tint(AppPalette.accentAction)
                        .disabled(templateName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(24).frame(width: 380)
                .environment(\.locale, settings.locale)
                .preferredColorScheme(settings.colorScheme)
        }
    }

    private var libraryDrop: LibraryWindowDrop {
        LibraryWindowDrop(geometry: libraryDropGeometry, importsEnabled: store.canQueueMediaImport,
                          highlight: setLibraryDropTarget, acceptFiles: { urls, folder in
            if store.importMediaFiles(urls, intoFolder: folder), let folder {
                expandedLibraryFolders.expandLibraryFolder(folder)
            }
        }, acceptMove: { item, folder in
            if item.hasPrefix("meeting:") {
                let id = String(item.dropFirst("meeting:".count))
                if store.moveMeeting(id, toFolder: folder), let folder {
                    expandedLibraryFolders.expandLibraryFolder(folder)
                }
            } else if item.hasPrefix("folder:") {
                moveLibraryFolder(String(item.dropFirst("folder:".count)), into: folder,
                                  store: store, expanded: &expandedLibraryFolders)
            }
        })
    }

    private func setLibraryDropTarget(_ target: LibraryDropTarget?) {
        libraryDropTarget = target
        if target == nil {
            if let monitor = libraryDropEventMonitor {
                NSEvent.removeMonitor(monitor)
                libraryDropEventMonitor = nil
            }
        } else if libraryDropEventMonitor == nil {
            // Normal input resumes once AppKit finishes or cancels the drag.
            libraryDropEventMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown]
            ) { event in
                endLibraryDrag()
                return event
            }
        }
    }

    private func endLibraryDrag() {
        libraryDropGeometry.endDrag()
        setLibraryDropTarget(nil)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: AppBrand.icon).resizable().interpolation(.high)
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .shadow(color: .black.opacity(0.12), radius: 3, y: 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(AppIdentity.displayName).uiFont(16, weight: .semibold)
                    Text(tr("本地会议笔记", "Local meeting notes")).uiFont(11).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 34)

            HStack(spacing: 6) {
                Button { store.newMeeting() } label: {
                    Label(tr("新建会议", "New meeting"), systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(transportButton(recording: false, horizontal: 9, vertical: 7))
                Button { store.chooseAudioImport() } label: {
                    Label(tr("导入", "Import"), systemImage: "waveform.badge.plus")
                        .fixedSize()
                }
                .buttonStyle(RefinedCapsuleButtonStyle(fill: AppPalette.card, border: AppPalette.hairline,
                                                      horizontal: 9, vertical: 7))
                .help(tr("点击选择，或直接拖入音视频文件（可拖至指定文件夹）",
                         "Click to choose, or drag and drop audio/video files (drop onto a folder to file it)"))
            }
            .uiFont(11, weight: .semibold)
            .disabled(!store.canStart)
            .padding(.horizontal, 14)
            .padding(.top, 18)

            Text(tr("也可直接拖入音视频文件导入", "Or drag & drop audio/video files"))
                .uiFont(10)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 16)
                .padding(.top, 5)

            searchField
                .padding(.horizontal, 14)
                .padding(.top, 8)

            MeetingLibrarySidebar(store: store, dropTarget: libraryDropTarget, expanded: $expandedLibraryFolders,
                                  deleteMeeting: { meetingToDelete = $0 }) { meeting in
                RefinedMeetingRow(meeting: meeting, selected: store.selectedID == meeting.id,
                                  live: store.recordingID == meeting.id, showFolder: !store.query.isEmpty,
                                  select: { store.select(meeting.id) })
            }
            sidebarUtilities
        }
        .background(AppPalette.sidebar)
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(tr("搜索会议", "Search meetings"), text: $store.query).textFieldStyle(.plain)
            if !store.query.isEmpty {
                Button { store.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").padding(2).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(tr("清除搜索", "Clear search"))
                .help(tr("清除搜索", "Clear search"))
            }
        }
        .uiFont(12)
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(AppPalette.card, in: Capsule())
        .overlay { Capsule().strokeBorder(AppPalette.hairline).allowsHitTesting(false) }
    }

    private var sidebarUtilities: some View {
        HStack(spacing: 5) {
            RecordingsRootButton(store: store)
            Spacer(minLength: 0)
            Button { AppExperience.shared.openSettings() } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(RefinedCapsuleButtonStyle(fill: .clear, foreground: .secondary, hoverFill: AppPalette.cardSubtle, horizontal: 8))
            .accessibilityLabel(tr("打开设置", "Open settings"))
        }
        .uiFont(11, weight: .medium)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .overlay(alignment: .top) { Rectangle().fill(AppPalette.hairline).frame(height: 1).allowsHitTesting(false) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                RefinedBadge(title: tr("完全本地处理", "100% Local"), icon: "checkmark.shield.fill",
                             foreground: .secondary, fill: AppPalette.cardSubtle)
                if store.recording {
                    RefinedBadge(title: tr("录音中", "Live"), icon: "record.circle",
                                 foreground: AppPalette.recording, fill: AppPalette.recordingSoft)
                } else if store.importingAudio {
                    RefinedBadge(title: tr("正在导入", "Importing"), icon: "waveform.badge.plus")
                }
                Spacer()
                RefinedExportMenu(store: store)
                Button { meetingToDelete = store.selected } label: {
                    Image(systemName: "trash").frame(width: 13)
                }
                .buttonStyle(RefinedCapsuleButtonStyle(border: AppPalette.hairline, horizontal: 8))
                .disabled(store.selectedID.map { !store.canDeleteMeeting($0) } ?? true)
                .accessibilityLabel(tr("删除会议及录音", "Delete meeting and audio"))
                .help(tr("删除当前会议及全部录音；录音结束后可用", "Delete the meeting and all audio; available after recording stops"))
                Button { AppExperience.shared.openSettings() } label: {
                    Image(systemName: "gearshape").frame(width: 13)
                }
                .buttonStyle(RefinedCapsuleButtonStyle(border: AppPalette.hairline, horizontal: 8))
                .accessibilityLabel(tr("打开设置", "Open settings"))
                .help(tr("设置", "Settings"))
            }
            .uiFont(11, weight: .medium)

            TextField(tr("会议名称", "Meeting title"),
                      text: Binding(get: { store.selected?.title ?? "" }, set: store.updateTitle))
                .textFieldStyle(.plain)
                .uiFont(27, weight: .bold)
                .padding(.top, 4)
                .disabled(store.selected == nil)

            if let meeting = store.selected {
                HStack(spacing: 6) {
                    RefinedBadge(title: formattedDate(meeting.recordingStartedAt ?? meeting.created, time: true), icon: "calendar").fixedSize()
                    if meeting.duration > 0 {
                        RefinedBadge(title: clockText(meeting.duration), icon: "clock").monospacedDigit().fixedSize()
                    }
                    if let filename = meeting.importedAudioFilename {
                        RefinedBadge(title: filename, icon: "waveform").lineLimit(1).truncationMode(.middle).help(filename)
                    }
                }
            }
        }
        .padding(.horizontal, pageInset)
        .padding(.top, 32)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var banners: some View {
        if store.importingAudio {
            HStack(spacing: 9) {
                ProgressView().controlSize(.small)
                Text(tr("正在导入录音…", "Importing recording…"))
                Spacer()
                Button(tr("取消", "Cancel")) { store.cancelAudioImport() }
                    .buttonStyle(RefinedCapsuleButtonStyle(fill: AppPalette.card))
            }
            .uiFont(11)
            .padding(8)
            .refinedSurface(AppPalette.cardSubtle, radius: 10)
            .padding(.horizontal, pageInset)
            .padding(.bottom, 6)
        }
        if let message = store.errorMessage {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(AppPalette.warning)
                    .accessibilityHidden(true)
                Text(userFacingError(message)).textSelection(.enabled)
                Spacer(minLength: 3)
                Button(tr("检查设置", "Check settings")) { AppExperience.shared.openSettings() }
                    .buttonStyle(.link).foregroundStyle(Color.primary).fixedSize()
                Button { store.errorMessage = nil } label: {
                    Image(systemName: "xmark").frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel(tr("关闭提示", "Dismiss message"))
            }
            .uiFont(12)
            .padding(10)
            .refinedSurface(AppPalette.warningSoft, radius: 10)
            .padding(.horizontal, pageInset)
            .padding(.bottom, 6)
        }
    }

    private func transportButton(recording: Bool, horizontal: CGFloat = 13, vertical: CGFloat = 7) -> RefinedCapsuleButtonStyle {
        let color = recording ? AppPalette.recordingAction : AppPalette.accentAction
        return RefinedCapsuleButtonStyle(fill: color, foreground: .white, hoverFill: color.opacity(0.86),
                                         horizontal: horizontal, vertical: vertical)
    }

    private var activeSources: CaptureSourceMode {
        if (store.recording || store.starting), let active = store.activeCaptureSources {
            return active
        }
        return settings.options.captureSources
    }

    private var recordingCard: some View {
        let imported = store.selected?.isImported == true && !store.recording && !store.starting
        let compact = !store.recording && !store.starting && (imported || (store.selected?.duration ?? 0) > 0)
        return VStack(alignment: .leading, spacing: compact ? 9 : 12) {
            transportStatus(imported: imported)
            RefinedAudioMetersView(capture: capture, recording: store.recording, sources: activeSources,
                                   showMeters: !imported, compact: compact)
            transportControls(imported: imported)
            transportProgress
            Rectangle().fill(AppPalette.hairline).frame(height: 1)
            recognitionControls
        }
        .padding(compact ? 13 : 16)
        .refinedSurface(AppPalette.card, radius: 16)
        .shadow(color: colorScheme == .light ? .black.opacity(0.055) : .clear, radius: 8, y: 3)
    }

    private func transportStatus(imported: Bool) -> some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(store.recording ? AppPalette.recordingSoft : AppPalette.cardSubtle)
                if store.recording {
                    RefinedRecordingPulse(size: 15)
                } else {
                    Image(systemName: imported ? "waveform" : "mic.and.signal.meter.fill")
                        .uiFont(21, weight: .medium)
                        .foregroundStyle(Color.secondary)
                }
            }
            .frame(width: 46, height: 46)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(transportTitle(imported: imported)).uiFont(15, weight: .semibold)
                Text(transportSubtitle(imported: imported)).uiFont(11).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Text(clockText(store.recording ? store.elapsed : store.selected?.duration ?? 0))
                .uiFont(25, weight: .light, design: .monospaced).monospacedDigit().fixedSize()
                .foregroundStyle(store.recording ? AppPalette.recording : Color.primary)
        }
    }

    private func transportTitle(imported: Bool) -> String {
        if imported { return tr("已导入录音", "Imported recording") }
        if store.starting { return tr("正在准备录音", "Preparing recording") }
        if store.stopping { return tr("正在保存录音", "Saving recording") }
        if store.recording { return tr("正在录制会议", "Recording meeting") }
        if store.selected == nil || store.selected?.status == "draft" { return tr("准备好，开始记录", "Ready when you are") }
        return tr("会议录音已保存", "Meeting audio saved")
    }

    private func transportSubtitle(imported: Bool) -> String {
        if imported { return store.selected?.importedAudioFilename ?? "" }
        let capturing = store.recording || store.starting
        if !capturing, let meeting = store.selected, meeting.canResumeRecording {
            return tr("继续录制此会议：", "Resume this meeting: ") + activeSources.label
        }
        switch activeSources {
        case .both:
            return capturing
                ? tr("麦克风与电脑声音正在同步录制并保存", "Both audio sources are being recorded and saved")
                : tr("同时收录麦克风与电脑声音", "Capture your microphone and system audio together")
        case .microphone:
            return tr("仅录制你的麦克风", capturing ? "Recording your microphone only" : "Capture your microphone only")
        case .system:
            return tr("仅录制电脑播放的声音", capturing ? "Recording computer audio only" : "Capture computer audio only")
        }
    }

    private func transportControls(imported: Bool) -> some View {
        let recordingControls = HStack(spacing: 9) {
            if !imported {
                recordingTransportButton
                Picker(tr("录音来源", "Recording sources"), selection: settings.binding(\.captureSources)) {
                    ForEach(CaptureSourceMode.allCases, id: \.self) { mode in
                        Text(mode.shortLabel).tag(mode)
                    }
                }
                .id(settings.options.interfaceLanguage)
                .labelsHidden().pickerStyle(.segmented).tint(AppPalette.accentAction).fixedSize()
                .disabled(store.recording || store.starting || store.diagnostics.running)
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 9) {
                recordingControls
                Spacer(minLength: 0)
                playbackTransportButton
            }
            VStack(alignment: .leading, spacing: 9) {
                recordingControls
                playbackTransportButton
            }
        }
        .uiFont(12, weight: .medium)
    }

    @ViewBuilder
    private var recordingTransportButton: some View {
        if store.recording {
            Button { Task { await store.stopRecording() } } label: {
                Label(store.stopping ? tr("正在保存…", "Saving…") : tr("结束录音", "Stop recording"),
                      systemImage: "stop.fill").fixedSize()
            }
            .buttonStyle(transportButton(recording: true))
            .disabled(store.stopping)
        } else {
            let title = store.starting ? tr("正在准备…", "Preparing…")
                : store.selected?.canResumeRecording == true ? tr("继续录音", "Resume recording")
                : tr("开始录音", "Start recording")
            Button { Task { await store.startRecording() } } label: {
                Label(title, systemImage: "record.circle").fixedSize()
            }
            .buttonStyle(transportButton(recording: false))
            .disabled(!store.canStart)
        }
    }

    @ViewBuilder
    private var playbackTransportButton: some View {
        if !store.recording && (store.selected?.duration ?? 0) > 0 {
            Button { store.playing ? store.stopPlayback() : store.play() } label: {
                Label(store.playing ? tr("停止回放", "Stop playback") : tr("回放录音", "Play recording"),
                      systemImage: store.playing ? "stop.fill" : "play.fill").fixedSize()
            }
            .buttonStyle(RefinedCapsuleButtonStyle(fill: store.playing ? AppPalette.accentAction : AppPalette.cardSubtle,
                                                   foreground: store.playing ? .white : .secondary,
                                                   hoverFill: store.playing ? AppPalette.accentAction.opacity(0.85) : AppPalette.card,
                                                   border: AppPalette.hairline))
        }
    }

    @ViewBuilder
    private var transportProgress: some View {
        if store.starting {
            HStack(spacing: 9) {
                ProgressView().progressViewStyle(.linear).frame(width: 56)
                Text(tr("正在检查权限和设备…", "Checking permissions and devices…")).foregroundStyle(.secondary)
                Spacer()
                Button(tr("取消启动", "Cancel start")) { store.cancelStarting() }
                    .buttonStyle(RefinedCapsuleButtonStyle())
            }
            .uiFont(11)
        }
        if !store.recording && store.selected?.status == "processing" {
            RefinedBadge(title: tr("原稿仍在转写", "Original transcript is processing"), icon: "checkmark.shield")
                .help(tr("录音已保存，原稿仍在转写，可以离开此页面。", "Audio is saved. The original transcript is still processing and you can leave this page."))
        }
        if store.diagnostics.running || store.migrating {
            RefinedBadge(title: store.migrating
                         ? tr("正在迁移文件，完成后可录音", "Migrating files. Recording is available afterwards.")
                         : tr("正在收音自检，完成后可录音", "Audio check in progress. Recording is available afterwards."),
                         icon: "hourglass")
        }
    }

    private var recognitionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text(tr("识别语言", "Speech language")).foregroundStyle(.secondary).fixedSize()
                        .accessibilityHidden(true)
                    HStack(spacing: 8) {
                        SpeechLanguageSelector(language: Binding(get: { store.selected?.language ?? "" }, set: store.updateLanguage))
                            .id(store.selectedID ?? "")
                            .disabled(store.recording || store.starting || store.selected == nil)
                        Spacer(minLength: 0)
                    }
                }
                GridRow {
                    Text(tr("常用术语模板", "Term template")).foregroundStyle(.secondary).fixedSize()
                        .accessibilityHidden(true)
                    HStack(spacing: 8) {
                        Picker(tr("常用术语模板", "Term template"),
                               selection: Binding(get: { store.selected?.templateID ?? "" }, set: store.applyTemplate)) {
                            Text(tr("当前会议设置", "Current meeting settings")).tag("")
                            ForEach(store.preferences.templates) { template in Text(template.displayName).tag(template.id) }
                        }
                        .id(settings.popupPickerID)
                        .labelsHidden()
                        .frame(minWidth: 145, idealWidth: 205, maxWidth: 255)
                        Spacer(minLength: 0)
                        Button(tr("另存为模板", "Save as template")) {
                            templateName = ""
                            showTemplateSheet = true
                        }
                        .buttonStyle(RefinedCapsuleButtonStyle())
                        .fixedSize()
                        if let id = store.selected?.templateID, store.preferences.templates.contains(where: { $0.id == id }) {
                            Button(tr("更新此模板", "Update template")) { store.updateCurrentTemplate() }
                                .buttonStyle(RefinedCapsuleButtonStyle())
                                .fixedSize()
                        }
                    }
                }
            }
            .uiFont(11)
            recognitionDisclosure
            if store.selected?.status == "draft" || store.recordingID == store.selectedID {
                Toggle(tr("结束录音后自动二次识别，并保留原稿", "Automatically run a second pass after recording and keep the original"),
                       isOn: Binding(get: { store.selected?.autoRefineRequested == true }, set: store.updateAutoRefine))
                    .uiFont(11)
                    .disabled(store.starting || store.selected == nil)
            }
            if let meeting = store.selected {
                MeetingRefinementStrip(meeting: meeting, store: store)
            }
        }
    }

    private var recognitionDisclosure: some View {
        let terms = Vocabulary.terms(store.selected?.vocabulary ?? "").count
        return VStack(alignment: .leading, spacing: 8) {
            Button { showRecognitionHints.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: showRecognitionHints ? "chevron.down" : "chevron.right")
                        .uiFont(8, weight: .semibold).frame(width: 11).accessibilityHidden(true)
                    Label(tr("会议术语与背景", "Terms & background"), systemImage: "text.book.closed")
                    if terms > 0 {
                        RefinedBadge(title: String(terms), fill: AppPalette.card)
                            .accessibilityLabel("\(terms) " + tr("个术语", "terms"))
                    }
                    Spacer()
                }
                .uiFont(11, weight: .medium)
            }
            .buttonStyle(RefinedCapsuleButtonStyle(fill: AppPalette.cardSubtle, foreground: .primary,
                                                  horizontal: 9, vertical: 5))
            .accessibilityValue(showRecognitionHints ? tr("已展开", "Expanded") : tr("已收起", "Collapsed"))
            if showRecognitionHints {
                TermTokenEditor(store: store)
                TextField(tr("会议背景（选填），例如：讨论项目进度、预算和下一步安排",
                             "Meeting background (optional), e.g. project progress, budget, and next steps"), text: Binding(
                    get: { store.selected?.recognitionContext ?? "" }, set: store.updateRecognitionContext), axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...3)
                    .accessibilityLabel(tr("会议背景", "Meeting background"))
                Text(store.selected?.status == "draft" && store.preferences.lastUsedHints != nil
                     ? tr("已沿用上一场会议的术语和背景，可在开始前修改。修改本场内容不会自动覆盖已保存的模板。", "Terms and background carry over from your last meeting. Edit them before recording; saved templates are only changed with Update Template.")
                     : tr("用于接下来提交的转写片段。修改本场内容不会自动覆盖已保存的模板；原稿保留。", "Used for upcoming transcription jobs. Editing this meeting does not overwrite saved templates or the original transcript."))
                    .uiFont(10).foregroundStyle(.secondary)
            }
        }
    }

    private func readingPane(notes: Bool, viewportHeight: CGFloat) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12, pinnedViews: [.sectionHeaders]) {
                recordingCard.padding(.horizontal, pageInset).padding(.top, 8)
                Section {
                    Group {
                        if notes {
                            GrowingNotesEditor(text: Binding(get: { store.selected?.notes ?? "" }, set: store.updateNotes),
                                               textSize: settings.options.textSize * settings.options.interfaceTextSize.scale,
                                               minimumHeight: max(240, viewportHeight - 100))
                                .refinedSurface(AppPalette.card, radius: 13)
                        } else {
                            transcriptBody
                        }
                    }
                    .frame(maxWidth: 860, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, pageInset)
                    .padding(.bottom, 25)
                } header: {
                    readingHeader(notes: notes)
                }
            }
        }
        .id((store.selectedID ?? "") + (notes ? "-notes" : "-transcript"))
    }

    private func readingHeader(notes: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                HStack(spacing: 2) {
                    tabButton(tr("逐字稿", "Transcript"), id: "transcript", icon: "text.alignleft")
                    tabButton(tr("我的笔记", "My notes"), id: "notes", icon: "square.and.pencil")
                }
                .padding(3)
                .background(AppPalette.cardSubtle, in: Capsule())
                Spacer(minLength: 2)
                EnginePendingStatus(engine: engine)
                if !(store.selected?.outstanding.isEmpty ?? true) {
                    Button(tr("重试转写", "Retry transcription")) { store.retrySelected() }
                        .buttonStyle(.link).foregroundStyle(Color.primary).uiFont(11).fixedSize()
                }
            }
            if !notes && store.selected?.refinement != nil {
                HStack(alignment: .top, spacing: 9) {
                    Text(tr("逐字稿版本", "Transcript version")).uiFont(11).foregroundStyle(.secondary)
                        .padding(.top, 5).accessibilityHidden(true)
                    transcriptVersionPicker
                }
            }
        }
        .padding(.horizontal, pageInset).padding(.vertical, 7)
        .background(AppPalette.canvas.opacity(0.96))
        .overlay(alignment: .bottom) { Rectangle().fill(AppPalette.hairline).frame(height: 1).allowsHitTesting(false) }
    }

    private func tabButton(_ title: String, id: String, icon: String) -> some View {
        let active = store.tab == id
        return Button {
            NSApp.keyWindow?.makeFirstResponder(nil)
            store.tab = id
        } label: {
            Label(title, systemImage: icon).uiFont(12, weight: active ? .semibold : .medium).fixedSize()
        }
        .buttonStyle(RefinedCapsuleButtonStyle(fill: active ? AppPalette.card : .clear,
                                              foreground: active ? AppPalette.accent : .secondary,
                                              hoverFill: active ? AppPalette.card : AppPalette.cardSubtle,
                                              border: active ? AppPalette.hairline : .clear, vertical: 5))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder
    private var transcriptVersionPicker: some View {
        let history = store.selected?.refinementHistory ?? []
        if history.isEmpty {
            Picker(tr("逐字稿版本", "Transcript version"), selection: $store.transcriptVersion) {
                Text(tr("原始逐字稿", "Original transcript")).tag("original")
                Text(tr("二次识别", "Second pass")).tag("refined")
            }
            .id(settings.options.interfaceLanguage)
            .labelsHidden().pickerStyle(.segmented).tint(AppPalette.accentAction).fixedSize(horizontal: true, vertical: false)
        } else {
            Button { showTranscriptVersions.toggle() } label: {
                HStack(spacing: 10) {
                    Text(transcriptVersionTitle(store.transcriptVersion))
                        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.up.chevron.down").uiFont(8, weight: .semibold)
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .padding(.horizontal, 11).frame(minHeight: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tr("逐字稿版本：", "Transcript version: ") + transcriptVersionTitle(store.transcriptVersion))
            .accessibilityValue(showTranscriptVersions ? tr("已展开", "Expanded") : tr("已收起", "Collapsed"))
            .uiFont(12)
            .refinedSurface(AppPalette.card, radius: 8)
            .frame(minWidth: 250, idealWidth: 370, maxWidth: 470)
            .popover(isPresented: $showTranscriptVersions, arrowEdge: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        transcriptVersionOption("original")
                        transcriptVersionOption("refined")
                        ForEach(history.reversed()) { run in transcriptVersionOption(Meeting.historyVersion(run)) }
                    }
                    .padding(6)
                }
                .uiFont(12)
                .frame(minWidth: 280, idealWidth: 360, maxWidth: 440)
                .frame(height: min(CGFloat(history.count + 2) * 34 + 12, 240))
                .environment(\.locale, settings.locale)
                .preferredColorScheme(settings.colorScheme)
            }
        }
    }

    private func transcriptVersionTitle(_ version: String) -> String {
        if version == "original" { return tr("原始逐字稿", "Original transcript") }
        if version == "refined" { return tr("二次识别", "Second pass") }
        let history = store.selected?.refinementHistory ?? []
        guard let index = history.firstIndex(where: { Meeting.historyVersion($0) == version }) else { return tr("原始逐字稿", "Original transcript") }
        let run = history[index]
        return tr("历史二次识别 ", "Previous pass ") + String(index + 1) + " · " + formattedDate(run.created, time: true)
            + (run.state == "complete" ? "" : tr(" · 未完成", " · Partial"))
    }

    private func transcriptVersionOption(_ version: String) -> some View {
        Button {
            store.transcriptVersion = version
            showTranscriptVersions = false
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "checkmark").frame(width: 13)
                    .opacity(store.transcriptVersion == version ? 1 : 0).foregroundStyle(AppPalette.accent).accessibilityHidden(true)
                Text(transcriptVersionTitle(version)).frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.horizontal, 11).frame(minHeight: 32).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityValue(store.transcriptVersion == version ? tr("已选择", "Selected") : "")
    }

    private var transcriptBody: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            let segments = store.visibleTranscriptRows(reduceFillers: settings.options.reduceFillers)
            if segments.isEmpty {
                transcriptEmptyState
            } else {
                ForEach(segments, id: \.segment.id) { row in
                    RefinedTranscriptRow(segment: row.segment, text: row.text, textSize: settings.options.textSize,
                                         active: store.playing && store.playingSegmentID == row.segment.id,
                                         recording: store.recording, togglePlayback: { store.togglePlayback(for: row.segment) })
                }
            }
        }
    }

    private var transcriptEmptyState: some View {
        let imported = store.selected?.isImported == true
        let secondPass = store.transcriptVersion != "original"
        return VStack(spacing: 9) {
            Image(systemName: "waveform")
                .uiFont(20, weight: .medium)
                .foregroundStyle(Color.secondary)
                .frame(width: 40, height: 40)
                .background(AppPalette.cardSubtle, in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            Text(emptyTranscriptTitle(imported: imported, secondPass: secondPass)).uiFont(16, weight: .semibold)
            Text(emptyTranscriptDetail(imported: imported, secondPass: secondPass))
                .uiFont(12).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).lineSpacing(3)
            if !imported && !store.recording && !secondPass && (store.selected?.duration ?? 0) == 0 {
                HStack(spacing: 5) {
                    if settings.options.shortcutsEnabled {
                        RefinedBadge(title: settings.options.startShortcut.display, icon: "keyboard")
                            .help(tr("开始录音", "Start recording"))
                            .accessibilityLabel(tr("开始录音快捷键：", "Start recording shortcut: ") + settings.options.startShortcut.display)
                    }
                    RefinedBadge(title: activeSources.label, icon: "waveform")
                    RefinedBadge(title: tr("无需会议机器人", "No meeting bot"), icon: "person.crop.circle.badge.checkmark")
                }
                .padding(.top, 3)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16).padding(.vertical, 19)
        .refinedSurface(AppPalette.card, radius: 12)
    }

    private func emptyTranscriptTitle(imported: Bool, secondPass: Bool) -> String {
        if secondPass { return tr("二次识别结果会显示在这里", "Second-pass results will appear here") }
        if store.recording { return tr("正在聆听你的会议", "Listening to your meeting") }
        if store.selected?.status == "complete" { return tr("未识别到语音", "No speech transcribed") }
        if imported || store.selected?.status == "processing" {
            return tr("正在转写录音", "Transcribing the recording")
        }
        return tr("让对话留下来", "Keep the conversation")
    }

    private func emptyTranscriptDetail(imported: Bool, secondPass: Bool) -> String {
        if secondPass {
            return tr("可在上方切回原始逐字稿。", "You can switch back to the original transcript above.")
        }
        if store.recording {
            return tr("每约 18 秒转写一段语音。\n你可以一边开会，一边记下想法。",
                      "New text arrives about every 18 seconds.\nYou can take notes as the meeting continues.")
        }
        if store.selected?.status == "complete" {
            return tr("你仍可通过上方控件回放录音。", "You can play the recording using the controls above.")
        }
        if imported || store.selected?.status == "processing" {
            return tr("逐字稿将随转写进度显示。", "Text will appear here as transcription progresses.")
        }
        return tr("开始录音后，逐字稿会出现在这里，带时间戳，支持回放与导出。\n也可以直接将录音或视频文件拖入窗口或左侧文件夹。",
                  "Start recording to see the transcript here, with timestamps, playback and export.\nYou can also drag and drop audio or video files into this window or any folder.")
    }
}

private struct RefinedMeetingRow: View {
    @Environment(\.locale) private var locale
    let meeting: Meeting
    let selected: Bool
    let live: Bool
    let showFolder: Bool
    let select: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    var body: some View {
        let _ = locale
        let fill = selected ? AppPalette.accentSoft : hovered ? AppPalette.cardSubtle : .clear
        return Button(action: select) {
            HStack(alignment: .top, spacing: 9) {
                Group {
                    if live {
                        RefinedRecordingPulse(size: 7)
                    } else {
                        Image(systemName: meeting.isImported ? "waveform" : "doc.text")
                            .uiFont(12, weight: .medium)
                    }
                }
                .frame(width: 25, height: 25)
                .foregroundStyle(live ? AppPalette.recording : selected ? AppPalette.accent : Color.secondary)
                .background(live ? AppPalette.recordingSoft : selected ? AppPalette.card : AppPalette.cardSubtle,
                            in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(meeting.title).uiFont(12, weight: selected ? .semibold : .medium)
                        .lineLimit(2).multilineTextAlignment(.leading)
                    MeetingRowMetadata(meeting: meeting, showFolder: showFolder)
                    meetingStatus(meeting, live: live)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 9)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .refinedSurface(fill, radius: 10, border: selected ? AppPalette.accentBorder : .clear)
            .shadow(color: selected && colorScheme == .light ? .black.opacity(0.06) : .clear, radius: 4, y: 2)
            .overlay(alignment: .leading) {
                if selected {
                    Capsule().fill(AppPalette.accent).frame(width: 3).padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovered = $0 }
    }

    @ViewBuilder
    private func meetingStatus(_ meeting: Meeting, live: Bool) -> some View {
        if live {
            RefinedBadge(title: tr("录音中", "Live"), foreground: AppPalette.recording, fill: AppPalette.recordingSoft)
        } else if meeting.status == "processing" {
            RefinedBadge(title: tr("转写中", "Processing"))
        }
    }
}

private struct RefinedExportMenu: View {
    @Environment(\.locale) private var locale
    let store: MeetingStore
    @State private var hovered = false

    var body: some View {
        let _ = locale
        Menu {
            Button(tr("导出为文本 (.txt)", "Export text (.txt)")) { store.export("txt") }
            Button(tr("导出为 Markdown (.md)", "Export Markdown (.md)")) { store.export("md") }
            Button(tr("导出为字幕 (.srt)", "Export subtitles (.srt)")) { store.export("srt") }
            Divider()
            Button(tr("复制逐字稿", "Copy transcript")) { store.copyTranscript() }
            Button(tr("打开会议文件夹", "Open meeting folder")) { store.revealFolder() }
        } label: {
            Label(tr("导出", "Export"), systemImage: "square.and.arrow.up")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(hovered ? AppPalette.card : AppPalette.cardSubtle, in: Capsule())
        .overlay { Capsule().strokeBorder(AppPalette.hairline).allowsHitTesting(false) }
        .onHover { hovered = $0 }
        .help(tr("复制和导出使用当前显示内容。", "Copy and export use the displayed text."))
    }
}

private struct RefinedAudioMetersView: View {
    @Environment(\.locale) private var locale
    @ObservedObject var capture: AudioCapture
    let recording: Bool
    let sources: CaptureSourceMode
    let showMeters: Bool
    let compact: Bool

    var body: some View {
        let _ = locale
        if showMeters {
            HStack(spacing: 8) {
                RefinedLevelMeter(title: tr("我的麦克风", "My microphone"), icon: "mic.fill",
                                  level: capture.micLevel, active: recording, enabled: sources.includesMicrophone,
                                  color: AppPalette.accent, compact: compact)
                RefinedLevelMeter(title: tr("电脑声音", "System audio"), icon: "speaker.wave.2.fill",
                                  level: capture.systemLevel, active: recording, enabled: sources.includesSystem,
                                  color: AppPalette.participantAccent, compact: compact)
            }
        }
        if let warning = capture.warning, recording {
            Label(userFacingError(warning), systemImage: "mic.badge.xmark")
                .uiFont(11)
                .foregroundStyle(AppPalette.warning)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(AppPalette.warningSoft, in: RoundedRectangle(cornerRadius: 9))
        }
    }
}

private struct RefinedTranscriptRow: View {
    @Environment(\.locale) private var locale
    let segment: TranscriptSegment
    let text: String
    let textSize: Double
    let active: Bool
    let recording: Bool
    let togglePlayback: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    var body: some View {
        let _ = locale
        let (accent, soft) = AppPalette.transcriptColors(source: segment.source)
        let timestamp = clockText(segment.start)
        let playbackLabel = active ? tr("停止播放此段", "Stop playing this segment") : tr("播放这一段", "Play this segment")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if segment.source != "imported" {
                    RefinedBadge(title: segment.speaker, foreground: accent, fill: soft)
                }
                Button(action: togglePlayback) {
                    HStack(spacing: 4) {
                        Image(systemName: active ? "stop.fill" : "play.fill").uiFont(7).accessibilityHidden(true)
                        Text(timestamp).uiFont(10, design: .monospaced).monospacedDigit()
                    }
                }
                .buttonStyle(RefinedCapsuleButtonStyle(fill: active ? AppPalette.accentAction : AppPalette.cardSubtle,
                                                      foreground: active ? .white : .secondary,
                                                      hoverFill: active ? AppPalette.accentAction.opacity(0.86) : AppPalette.card,
                                                      horizontal: 7, vertical: 4))
                .disabled(recording)
                .accessibilityLabel(playbackLabel)
                .accessibilityValue(timestamp)
                .help(playbackLabel)
                Spacer(minLength: 0)
                RefinedSegmentCopy(text: text, hovered: hovered)
            }
            Text(text)
                .font(.system(size: textSize))
                .foregroundStyle(.primary)
                .lineSpacing(6.5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                // Rebuild the selection view when its AppKit colors change.
                .id(colorScheme)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovered ? AppPalette.card : .clear, in: RoundedRectangle(cornerRadius: 9))
        .overlay(alignment: .leading) {
            Capsule().fill(accent).frame(width: 2.5).padding(.vertical, 8).allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .id(segment.id)
    }
}

private struct RefinedFooterBar: View {
    @Environment(\.locale) private var locale
    @ObservedObject var engine: TranscriptionEngine
    @ObservedObject var store: MeetingStore
    let memoryLimitPercent: Int
    let inset: CGFloat

    var body: some View {
        let _ = locale
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                modelStatus
                Spacer(minLength: 6)
                memoryStatus
            }
            VStack(spacing: 5) {
                modelStatus.frame(maxWidth: .infinity, alignment: .leading)
                memoryStatus.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .uiFont(10)
        .foregroundStyle(.secondary)
        .padding(.horizontal, inset).padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(AppPalette.sidebar)
        .overlay(alignment: .top) { Rectangle().fill(AppPalette.hairline).frame(height: 1).allowsHitTesting(false) }
    }

    private var modelStatusLabel: String {
        if store.recording && (engine.state == "模型已就绪" || engine.state == "正在转写") {
            return tr("实时转写中", "Live transcribing")
        }
        return userFacingError(engine.state)
    }

    private var modelStatus: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(engine.hasRunningProcess && !engine.ready ? AppPalette.warning : Color.secondary.opacity(engine.ready ? 1 : 0.55))
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(modelStatusLabel)
                .lineLimit(1).help(modelStatusLabel)
            FooterModelButton(store: store)
            if engine.ready && engine.pendingCount == 0 && !store.recording {
                Button { engine.unload() } label: {
                    Label(tr("释放模型内存", "Unload model"), systemImage: "memorychip")
                }
                .buttonStyle(RefinedCapsuleButtonStyle(fill: AppPalette.card, border: AppPalette.hairline, horizontal: 7, vertical: 4))
            } else if !engine.hasRunningProcess && !store.recording && !store.starting && !store.switchingModel && !store.migrating {
                Button {
                    if store.modelManager.available { engine.start(testMemory: true) }
                    else { store.showSetup = true }
                } label: {
                    Label(store.modelManager.available ? tr("预载并测试内存", "Preload & test memory") : tr("设置模型", "Set up model"),
                          systemImage: "memorychip")
                }
                .buttonStyle(RefinedCapsuleButtonStyle(fill: AppPalette.card, border: AppPalette.hairline, horizontal: 7, vertical: 4))
                .help(preloadSpeechHelp())
            }
        }
    }

    private var memoryStatus: some View {
        HStack(spacing: 7) {
            if let peak = engine.memoryTestPeakBytes, engine.ready {
                RefinedBadge(title: String(format: tr("峰值 %.2f GB", "Peak %.2f GB"), peak / TranscriptionEngine.bytesPerDisplayGB),
                             icon: "checkmark.circle.fill")
                    .help(tr("内存测试通过。实际会议的内存占用可能变化。", "Memory test passed. Usage can vary during a meeting."))
            }
            FooterMemoryButton(store: store, memoryGB: engine.memoryGB, percent: memoryLimitPercent)
        }
        .fixedSize()
    }
}

private struct RefinedLevelMeter: View {
    let title: String
    let icon: String
    let level: Double
    let active: Bool
    let enabled: Bool
    let color: Color
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let signal = active && enabled ? max(0, min(level, 1)) : 0
        let litColor = signal > 0.9 ? AppPalette.recording : signal > 0.75 ? AppPalette.warning : color
        let off = tr("未启用", "Off")
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
            Text(title).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 3)
            if enabled {
                HStack(spacing: 2.5) {
                    ForEach(0..<22) { index in
                        Capsule().fill(Double(index) / 22 < signal ? litColor : color.opacity(0.16))
                            .frame(width: 3.5, height: (compact ? 5 : 8) + CGFloat(index % 5) * 1.5)
                    }
                }
                .accessibilityHidden(true)
            } else {
                Text(off).foregroundStyle(.secondary).fixedSize()
                    .padding(.horizontal, 6)
                    .background(AppPalette.hairline, in: Capsule())
            }
        }
        .uiFont(11, weight: .medium)
        .padding(.horizontal, 9).padding(.vertical, compact ? 6 : 9)
        .refinedSurface(AppPalette.cardSubtle, radius: 8, border: .clear)
        .opacity(enabled ? 1 : 0.45)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: signal)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(enabled ? signal.formatted(.percent.precision(.fractionLength(0))) : off)
    }
}

private struct RefinedRecordingPulse: View {
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
                    let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.7) / 1.7
                    Circle().strokeBorder(AppPalette.recording.opacity(0.34 * (1 - phase)), lineWidth: 1.5)
                        .frame(width: size * (1.15 + phase), height: size * (1.15 + phase))
                }
            }
            Circle().fill(AppPalette.recording).frame(width: size, height: size)
        }
        .frame(width: size * 2.2, height: size * 2.2)
        .accessibilityHidden(true)
    }
}

private struct RefinedSegmentCopy: View {
    @Environment(\.locale) private var locale
    let text: String
    let hovered: Bool
    @FocusState private var focused: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var copied = false

    var body: some View {
        let _ = locale
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .uiFont(10, weight: .medium).frame(width: 12, height: 12)
        }
        .buttonStyle(RefinedCapsuleButtonStyle(foreground: copied ? .primary : .secondary,
                                              horizontal: 6, vertical: 5))
        .focused($focused)
        .opacity(hovered || focused || copied || voiceOverEnabled ? 1 : 0)
        .accessibilityLabel(copied ? tr("已复制片段", "Segment copied") : tr("复制片段", "Copy segment"))
        .help(tr("复制片段", "Copy segment"))
        .task(id: copied) {
            if copied {
                do { try await Task.sleep(for: .seconds(1.2)) }
                catch { return }
                copied = false
            }
        }
    }
}
