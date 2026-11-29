import SwiftUI

struct ContentView: View {
    @ObservedObject var store: MeetingStore
    let engine: TranscriptionEngine
    let capture: AudioCapture
    var body: some View {
        RefinedContentView(store: store, engine: engine, capture: capture)
    }
}

struct EnginePendingStatus: View {
    @Environment(\.locale) private var locale
    @ObservedObject var engine: TranscriptionEngine

    var body: some View {
        let _ = locale
        if engine.pendingCount > 0 {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
                Text(String(engine.pendingCount) + tr(" 个待转写", " pending"))
            }
            .uiFont(10).foregroundStyle(.secondary)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(AppPalette.cardSubtle, in: Capsule())
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(engine.pendingCount) + tr(" 个片段待转写", " segments pending"))
        }
    }
}

struct EngineMemoryMeter: View {
    @Environment(\.locale) private var locale
    let memoryGB: Double
    let percent: Int

    var body: some View {
        let _ = locale
        let memory = memoryGB * 1e9 / TranscriptionEngine.bytesPerDisplayGB
        let limit = Double(TranscriptionEngine.memoryLimitBytes(percent: percent)) / TranscriptionEngine.bytesPerDisplayGB
        let total = Double(TranscriptionEngine.installedRAM) / TranscriptionEngine.bytesPerDisplayGB
        let limitText = String(format: limit.rounded() == limit ? "%.0f" : "%.1f", limit)
        let totalText = String(format: "%g", total)
        let fraction = min(1, max(0, memory / max(0.1, limit)))
        let fill = fraction >= 0.92 ? AppPalette.recording : fraction >= 0.80 ? AppPalette.warning : AppPalette.accent
        let tooltip = tr("内存使用上限：\(percent)%（\(limitText) / \(totalText) GB）",
                         "Memory safety limit: \(percent)% (\(limitText) / \(totalText) GB)")
        HStack(spacing: 7) {
            ZStack(alignment: .leading) {
                Capsule().fill(AppPalette.hairline)
                Capsule().fill(fill).frame(width: 48 * fraction)
            }
            .frame(width: 48, height: 5).accessibilityHidden(true)
            Text(String(format: tr("识别内存 %.2f / %@ GB", "Model memory %.2f / %@ GB"), memory, limitText))
                .monospacedDigit()
        }
        .fixedSize()
        .help(tooltip + "\n" + memorySafetyDescription(percent: percent))
    }
}

struct FooterModelButton: View {
    @Environment(\.locale) private var locale
    let store: MeetingStore
    @State private var showingModels = false

    var body: some View {
        let _ = locale
        let active = store.modelManager.activeVariant
        Button { showingModels.toggle() } label: {
            HStack(spacing: 5) {
                Text("Qwen3-ASR 1.7B · " + active.title)
                Image(systemName: "chevron.up.chevron.down").uiFont(8).accessibilityHidden(true)
            }
            .fixedSize()
        }
        .buttonStyle(RefinedCapsuleButtonStyle(foreground: .secondary, horizontal: 7, vertical: 4))
        .help(tr("切换语音包", "Switch speech model"))
        .popover(isPresented: $showingModels, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(ModelVariant.allCases, id: \.self) { variant in
                    let installed = AppPaths.installedModel(variant) != nil
                    Button {
                        showingModels = false
                        if installed { Task { await store.switchModel(to: variant) } }
                        else { store.openSettings(category: .transcription) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark")
                                .opacity(active == variant ? 1 : 0).accessibilityHidden(true)
                            Text(variant.title)
                            Spacer(minLength: 8)
                            if !installed { Text(tr("未下载", "Not downloaded")).foregroundStyle(.secondary) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active == variant ? .isSelected : [])
                    .disabled(installed && active != variant && !store.canSwitchModel)
                }
                Divider()
                Button(tr("打开语音包设置…", "Open model settings…")) {
                    showingModels = false
                    store.openSettings(category: .transcription)
                }
                .buttonStyle(.link)
            }
            .uiFont(12)
            .padding(13).frame(width: 285)
        }
    }
}

struct FooterMemoryButton: View {
    @Environment(\.locale) private var locale
    let store: MeetingStore
    let memoryGB: Double
    let percent: Int
    @State private var showingLimit = false

    var body: some View {
        let _ = locale
        Button { showingLimit.toggle() } label: {
            EngineMemoryMeter(memoryGB: memoryGB, percent: percent)
        }
        .buttonStyle(RefinedCapsuleButtonStyle(fill: .clear, foreground: .secondary, hoverFill: AppPalette.cardSubtle,
                                              horizontal: 7, vertical: 4))
        .popover(isPresented: $showingLimit, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 12) {
                MemoryLimitControl(variant: store.modelManager.activeVariant)
                Divider()
                Button(tr("打开性能与内存设置…", "Open Performance & memory…")) {
                    showingLimit = false
                    store.openSettings(category: .performance)
                }
                .buttonStyle(.link).uiFont(11)
            }
            .padding(14).frame(width: 320)
        }
    }
}

struct MeetingRefinementStrip: View {
    @Environment(\.locale) private var locale
    let meeting: Meeting
    let store: MeetingStore

    var body: some View {
        let _ = locale
        let changed = store.needsRefinementForUpdatedHints(meeting)
        if let run = meeting.refinement {
            refinementStrip(run, changed: changed)
        } else if !store.recording && meeting.duration > 0 {
            HStack(spacing: 12) {
                Button(tr("用完整录音进行二次识别（保留原稿）", "Run a second pass from the full recording (keep original)")) {
                    store.requestRefinement()
                }
                .buttonStyle(actionStyle(highlighted: changed))
                .disabled(!store.canRequestRefinement)
                .uiFont(11, weight: .medium)
                if changed {
                    Text(tr("术语、背景或语言已更新，改完后点击「二次识别」即可按新设置重新整理。",
                            "Terms, background, or language changed. When finished editing, run a second pass to apply the new settings."))
                        .uiFont(10).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func refinementStrip(_ run: RefinementRun, changed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Label(refinementLabel(run), systemImage: run.state == "complete" ? "checkmark.circle.fill" : "text.magnifyingglass")
                    .foregroundStyle(run.state == "failed" ? AppPalette.warning : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                actions(for: run, changed: changed)
                Spacer(minLength: 0)
            }
            .uiFont(11, weight: .medium)
            if run.isActive {
                ProgressView(value: run.fraction).controlSize(.small)
                    .accessibilityLabel(tr("二次识别进度", "Second-pass progress"))
            } else {
                Text(caption(for: run, changed: changed))
                    .uiFont(10).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = run.error {
                Text(userFacingError(error)).uiFont(10).foregroundStyle(AppPalette.warning).textSelection(.enabled)
            }
        }
        .padding(9)
        .refinedSurface(AppPalette.cardSubtle, radius: 10)
    }

    private func actions(for run: RefinementRun, changed: Bool) -> some View {
        HStack(spacing: 5) {
            if run.isActive {
                Button(tr("停止", "Stop")) { store.stopRefinement() }
                    .buttonStyle(actionStyle())
                    .accessibilityLabel(tr("停止二次识别", "Stop second pass"))
                    .help(tr("保留原稿和已完成部分，之后可以继续。", "Keep the original and completed work. You can resume later."))
            } else {
                if run.state == "paused" || run.state == "failed" {
                    let paused = run.state == "paused"
                    Button(paused ? tr("继续", "Resume") : tr("重试", "Retry")) { store.requestRefinement() }
                        .buttonStyle(actionStyle())
                        .disabled(!store.canRequestRefinement)
                        .accessibilityLabel(paused ? tr("继续二次识别", "Resume second pass") : tr("重试二次识别", "Retry second pass"))
                        .help(tr("沿用上次设置，从剩余部分继续。", "Continue the remaining work with the previous settings."))
                }
                Button(tr("重新识别", "Run again")) { store.restartRefinement() }
                    .buttonStyle(actionStyle(highlighted: changed))
                    .disabled(!store.canRestartRefinement)
                    .accessibilityLabel(tr("重新二次识别", "Run second pass again"))
            }
        }
        .fixedSize()
    }

    private func actionStyle(highlighted: Bool = false) -> RefinedCapsuleButtonStyle {
        RefinedCapsuleButtonStyle(fill: highlighted ? AppPalette.accentSoft : AppPalette.card,
                                  foreground: highlighted ? AppPalette.accent : .primary,
                                  hoverFill: highlighted ? AppPalette.accentSoft : AppPalette.cardSubtle,
                                  border: highlighted ? AppPalette.accentBorder : AppPalette.hairline,
                                  horizontal: 8, vertical: 4)
    }

    private func caption(for run: RefinementRun, changed: Bool) -> String {
        if changed {
            return tr("语言、术语或背景已修改，全部改完后点击「重新识别」即可应用新设置（原稿和此前版本会保留）。",
                      "Language, terms, or background changed. When finished editing, click Run again to apply them (original and earlier versions are kept).")
        }
        if run.state == "paused" || run.state == "failed" {
            return tr("继续或重试沿用上次设置；重新识别使用当前设置，并保留此前版本。",
                      "Resume or retry keeps the previous settings. Run again uses current settings and keeps previous versions.")
        }
        return tr("重新识别使用当前语言、术语和背景，原稿和此前版本保留。",
                  "Run again uses the current language, terms and background. The original and previous versions are kept.")
    }

    private func refinementLabel(_ run: RefinementRun) -> String {
        switch run.state {
        case "waiting": return tr("等待原稿转写完成，再自动二次识别", "Waiting for the original transcript, then running a second pass")
        case "planning": return tr("正在准备二次识别 · 原稿已保留", "Preparing second pass · Original retained")
        case "queued", "running":
            if store.recording { return tr("录音优先，二次识别将在录音后继续", "Recording has priority; second pass resumes afterwards") }
            return tr("二次识别 ", "Second pass ") + "\(run.completedIDs.count) / \(run.chunks.count)" + tr(" · 原稿已保留", " · Original retained")
        case "complete": return tr("二次识别完成 · 原稿已保留", "Second pass complete · Original retained")
        case "paused":
            let progress = run.chunks.isEmpty ? "" : "\(run.completedIDs.count) / \(run.chunks.count) · "
            return tr("二次识别已停止 · ", "Second pass stopped · ") + progress + tr("原稿和进度已保留", "Original and progress retained")
        default: return tr("二次识别已停止 · 原稿与进度已保留", "Second pass stopped · Original and progress retained")
        }
    }
}
