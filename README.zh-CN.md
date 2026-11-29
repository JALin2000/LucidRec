<div align="center">

<img src="Resources/Brand/AppIcon.svg" width="96" alt="澄录图标">

# 澄录（LucidRec）

**面向 Apple Silicon Mac 的私密、离线会议录音与普通话 / 英语 / 粤语转写应用。**

`Apple Silicon` · `macOS 15+` · `Qwen3-ASR-1.7B (MLX)` · `Apache-2.0`

**[下载 v0.6.0 安装包（DMG）](https://github.com/JALin2000/LucidRec/releases/download/v0.6.0/LucidRec-0.6.0-mac-arm64.dmg)**（约 115 MB）· [更新说明](https://github.com/JALin2000/LucidRec/releases/tag/v0.6.0) · [English](README.md)

</div>

> [!IMPORTANT]
> **macOS 15 及以上首次打开说明：** 打开 DMG，将 **澄录（LucidRec）** 拖入 **应用程序**。由于免费开源版本未购买付费 Apple 开发者账号进行公证，首次打开时系统可能提示 **“LucidRec.app” 未打开**。请点击 **完成（Done）**（不要点 **移到废纸篓**），然后任选一种方式放行一次即可：
>
> 1. **系统设置（最简单，无需终端）：** 打开 **系统设置 → 隐私与安全性**，向下滚动到 **安全性**，点击 **仍要打开（Open Anyway）** 并输入 Mac 密码确认。[Apple 官方说明](https://support.apple.com/zh-cn/102445)
> 2. **终端（一行命令）：**
>
>    ```sh
>    xattr -dr com.apple.quarantine /Applications/LucidRec.app
>    ```

---

澄录将你的麦克风与电脑播放的声音分别录制为本地音轨，通过 MLX 在本机完成语音识别，并把录音、逐字稿和会议笔记整理在同一个清爽的离线工作区中——无需会议机器人，不上传云端，无订阅费用。

## 核心特性

- **双路录音 + 音视频拖拽导入**
  - 无需会议机器人，自动将麦克风（`我`）和电脑声音（`与会者`）保存为独立 WAV 音轨。
  - 支持导入常见**音频与视频**文件（`mp4`、`mov`、`m4v`、`mp3`、`m4a`、`wav`、`aac`、`flac`、`aiff`、`caf`），点击“导入”或直接**拖入主窗口 / 左侧指定文件夹**即可自动剥离音轨并转写，不会重复复制庞大的原视频文件。
- **完全本地的多语种 AI 识别（`Qwen3-ASR-1.7B` · MLX）**
  - 支持**普通话、英语、粤语及多语种混合发言**，可自动识别，也可按需锁定单一语种。
  - 提供 **标准版（BF16，4.08 GB）** 与 **轻量版（8 位量化，2.47 GB）** 两种语音包，底部状态栏一键切换。
  - **智能下载线路：** 自动模式会根据网络状况在 Hugging Face 官方源与国内镜像（`hf-mirror.com`）之间自动切换与回退。
- **实时初稿 + 并行二次识别 + 精准时间戳**
  - 录音期间持续产出实时初稿；结束后自动或手动基于完整录音并行批量二次识别，配合静音门控与口头重复清理显著提升质量。
  - **原始逐字稿与历次二次识别记录永久保留**，随时下拉切换对比。
  - 可选装 **精准时间戳增强包**（`Qwen3-ForcedAligner-0.6B`，约 1.28 GB），二次识别会自动对齐每句话起止时间，点击任意一句即可**精准回放这一小段**并就地停止。
- **术语模板、会议笔记与无限层文件夹管理**
  - 支持保存常用术语模板和会议背景，修改后自动提示重新二次识别以应用新设置。
  - 侧边栏支持创建**无限层嵌套文件夹**（磁盘目录实时同步），支持拖拽归类、Finder 定位源文件、整张画布点击即写的会议笔记、无损精简语气词/重复，以及 `TXT` / `Markdown` / `SRT` 导出。
- **内存安全保护与原生 macOS 体验**
  - 可自由调节**内存使用上限**（默认 75%，底部状态栏或设置里随时改）。即使内存触及上限，应用也仅会暂停转写，**当前录音仍会完整保存不中断**。
  - 四步式极简新手向导、中英文界面即时切换、浅色/深色/跟随系统外观、全局快捷键、菜单栏快捷控制，以及快捷键录音时可选隐藏 Dock 图标。

## 快速开始

1. **安装应用** — 打开 DMG，将 **澄录（LucidRec）** 拖入 **应用程序**（已内置 Python 与 MLX）。
2. **跟随四步向导** — 选择界面与默认识别语言、下载语音包、按需安装精准时间戳增强包，并授予**麦克风**与**屏幕与系统音频录制**权限。
3. **开始录音或拖入文件** — 跑完 10 秒收音测试即可开始开会录音，或者直接把录音/视频文件拖进窗口转写。

### 从旧版 LocalVerbatim / LocalScribe 升级

你之前保存的所有录音、会议记录、逐字稿、笔记、已下载的语音模型和设置都会**自动保留并直接识别**（沿用同一本地数据目录，无需手动迁移）。升级时先退出旧版应用，将新的 **澄录（LucidRec）** 拖入 **应用程序**，旧版 `.app` 可直接移到废纸篓。由于未公证且应用改名，首次录音时 macOS 可能会要求在 **系统设置 → 隐私与安全性** 中重新勾选一次权限。

## 全局快捷键

| 操作 | 默认快捷键 |
|---|---|
| 开始录音 | `⌃⌥R`（`Control + Option + R`） |
| 停止录音 | `⌃⌥S`（`Control + Option + S`） |
| 显示主窗口 | `⌃⌥L`（`Control + Option + L`） |

所有快捷键均可在 **设置 → 快捷键** 中自定义，也可开启**快捷键录音时隐藏 Dock 图标**（菜单栏图标始终保留）。

## 系统要求

| 项目 | 说明 |
|---|---|
| **机型与系统** | Apple Silicon Mac，macOS 15 或更新版本 |
| **内存** | 建议 16 GB（8 GB 内存可选用 8 位量化版）。内存上限默认 75%，可在 **设置 → 性能与内存** 调整。 |
| **磁盘空间** | 为应用和语音包预留至少 6 GB，可选精准时间戳增强包另需约 1.28 GB；双轨 16 kHz PCM16 录音约 230 MB/小时 |
| **网络** | 仅下载语音包和增强包时需要联网，录音与转写全程离线 |

## 文件组织

每场会议都保存在独立的本地文件夹中，并与侧边栏创建的嵌套文件夹结构保持一致：

```text
Recordings/
└── 自定义文件夹（可选，支持无限嵌套）/
    └── YYYY-MM-DD HH-MM · 会议名称 [ID]/
        ├── microphone.wav          # 完整麦克风音轨（导入音视频时为 imported.wav）
        ├── system.wav              # 完整电脑声音音轨
        ├── Transcripts/            # 自动导出的 TXT、Markdown 与 SRT
        └── .localverbatim/         # 元数据、笔记、分段音频与二次识别历史
```

## 使用小贴士

- **区分音源而非声纹：** `我` 与 `与会者` 分别对应麦克风和电脑系统声音；单轨导入的音视频仅显示时间戳，不附加说话人标签。
- **建议佩戴耳机：** 目前尚未内置声学回声消除，佩戴耳机可避免外放声音被麦克风重复录入。
- **保持纯粹离线：** 本软件刻意不包含云端同步、日历集成或自动更新，让你的会议数据只留在自己的 Mac 上。

## 问题反馈与建议

遇到 Bug、有功能想法，或者觉得哪里用起来别扭，欢迎直接提 **[Issue](https://github.com/JALin2000/LucidRec/issues)**（中英文都可以）。

不需要按复杂格式填写，直接用大白话说一下遇到的问题，或者顺手贴张截图就行。唯一需要注意：**请不要在公开 Issue 中上传包含隐私的真实会议录音或逐字稿**。

## 源码构建与文档

```sh
git clone https://github.com/JALin2000/LucidRec.git && cd LucidRec
bash setup.command
open LucidRec.app
```

| 文档 | 链接 |
|---|---|
| 安装、权限、升级与卸载 | [docs/INSTALL.zh-CN.md](docs/INSTALL.zh-CN.md) · [English](docs/INSTALL.md) |
| 构建、测试与打包 | [docs/DEVELOPMENT.zh-CN.md](docs/DEVELOPMENT.zh-CN.md) · [English](docs/DEVELOPMENT.md) |
| 本地数据与联网说明 | [docs/PRIVACY.md](docs/PRIVACY.md) |
| 版本更新记录 | [CHANGELOG.md](CHANGELOG.md) |

## 许可证

本项目原创代码、文档与图标采用 [Apache-2.0](LICENSE) 许可（署名见 [NOTICE](NOTICE)），第三方依赖及 Qwen3-ASR 权重保留各自许可（见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)）。欢迎随时提 Issue 或 PR（[CONTRIBUTING.md](CONTRIBUTING.md) · [SECURITY.md](SECURITY.md)）。
