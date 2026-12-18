# 会议语音助手

在 Apple Silicon Mac 上采集会议音频，实时显示双语字幕，并把会上提到的人物、公司、组织和事件整理为可研究的候选。最新发行版本为 **v0.1.4（构建 49）**。

## 设计理念

- **录音优先。** 录音进程负责采集和写盘。界面、字幕、翻译与研究各自推进，暂停监听和结束会议是独立操作。
- **原文先到，后台再完善。** 实时 ASR 先输出字幕。翻译、长段校订、发言人标记和名称核对可以晚些回填。
- **候选先展示，深研由你启动。** 能定位到名字的实体可直接进入候选，核名结果更新原卡。也可以从字幕中选中文字加入研究。在任务中可以查看工具状态、报告和来源，或者继续追问。

## 安装与第一次使用

1. 从 [GitHub Release v0.1.4](https://github.com/liuyiang-ai/meeting-voice-assistant/releases/tag/v0.1.4) 下载 `MeetingVoiceAssistant-v0.1.4-macOS-arm64.zip`。需要 **Apple Silicon Mac 和 macOS 15 或更新版本**。
2. 解压并将「会议语音助手.app」移到个人「应用程序」文件夹（`~/Applications`）。发行包使用临时签名。如系统阻止启动，在核对下载来源后通过「系统设置 → 隐私与安全性」处理。
3. 打开 App，按 macOS 提示授权麦克风或系统音频。选择「系统音频」「麦克风」或「双路」，开始监听。暂停可继续同一场会议，结束会议后下一次监听会新建会议。
4. 启用下表中的对应后端再使用字幕、翻译或研究。安装包包含 App、适配脚本与分人声辅助程序，模型权重和各服务的登录均需自行配置。

## 功能与依赖

| 功能 | 所需组件 |
| --- | --- |
| 录音及本地归档 | macOS 音频权限 |
| 中文和中英混说字幕 | Python 虚拟环境、Qwen3-ASR 1.7B 8-bit MLX |
| 英语会议字幕 | NeMo-Speech.cpp、Nemotron 3.5 0.6B Q8 GGUF |
| 本地字幕翻译 | HY-MT3 1.8B 与 llama.cpp，或 Apple Translation 语言包 |
| 在线翻译与自动研究候选 | OpenCode Go 凭证 |
| 会中研究、续问与工具编排 | Node.js、Pi Agent、OpenCode Go 凭证 |
| Codex 研究委托 | Codex CLI 和已获 Codex 访问权限的账号 |
| 搜索、本地知识库等工具 | 各工具各自的 MCP 服务及配置 |
| Whisper 校订 | 兼容的 whisper.cpp 服务器、Whisper large-v3 |
| 发言人区分 | FluidAudio 辅助程序及其模型运行环境 |
| 日历匹配与 Obsidian 归档 | 本机 OpenPlaud 日历集成、可写的 Obsidian Vault |

### 语音识别

**中文与混说。** App 会自动拉起本机 MLX 识别进程。以已验证的 `mlx-qwen3-asr==0.4.4` 为起点，在下面的位置建立虚拟环境并下载与该运行时兼容的 1.7B 8-bit 模型。模型目录应包含 `weights.safetensors`、模型配置和分词器文件。下载完成后识别适配器使用本地权重。

```bash
ROOT="$HOME/Library/Application Support/MeetingVoiceAssistant/QwenMLX"
python3 -m venv "$ROOT/venv"
"$ROOT/venv/bin/python" -m pip install 'mlx-qwen3-asr==0.4.4' huggingface_hub
"$ROOT/venv/bin/hf" download mlx-community/Qwen3-ASR-1.7B-8bit --local-dir "$ROOT/model-1.7b-8bit"
```

[MLX Qwen ASR 运行时](https://pypi.org/project/mlx-qwen3-asr/0.4.4/) · [Qwen3-ASR 1.7B 8-bit 模型](https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-8bit)

**英语会议。** App 连接 `127.0.0.1:8080` 上的 Nemotron WebSocket 服务。使用 NeMo-Speech.cpp v0.3.0 的受支持提交和本项目的流式草稿补丁。构建需要 Git、CMake、Xcode Command Line Tools 以及上游的 SentencePiece 静态库。下载对应的 Nemotron 3.5 ASR Streaming 0.6B Q8_0 GGUF 后启动后端。

```bash
git clone --recurse-submodules https://github.com/NVIDIA/NeMo-Speech.cpp.git
git -C NeMo-Speech.cpp checkout 20999cc921d2b14aa58708f61756a8b2e787ba20
git -C NeMo-Speech.cpp submodule update --init --recursive
(cd NeMo-Speech.cpp && bash scripts/build_sentencepiece_static.sh)
bash Scripts/nemo-caption-backend.sh build ./NeMo-Speech.cpp
bash Scripts/nemo-caption-backend.sh serve "/path/to/nemotron-3.5-asr-streaming-0.6b.q8_0.gguf"
```

[NeMo-Speech.cpp 与模型索引](https://github.com/NVIDIA/NeMo-Speech.cpp)

### 翻译、校订和发言人区分

- **HY-MT3。** 使用支持 HY-MT3 GGUF 的 llama.cpp 运行 HY-MT3 1.8B，例如 `llama-server -m "/path/to/Hy-MT3-1.8B-Q4_K_M.gguf" --host 127.0.0.1 --port 18088`。App 使用本机 `/v1/chat/completions`。也可使用已下载中英文语言包的 Apple Translation。启用在线翻译配置后，部分请求可回退到 OpenCode Go。 [HY-MT3 1.8B GGUF](https://huggingface.co/tencent/Hy-MT3-1.8B-GGUF)
- **Whisper。** v0.1.4 按现有本机路径查找 `~/.local/envs/obsidian-heavy/bin/whisper-server` 和 `~/Models/whisper.cpp/ggml-large-v3.bin`。服务需支持 `--request-path`、`/health` 和带时间戳的 `/inference` 响应。缺少组件时可以使用实时字幕，将后台校订保持关闭。 [whisper.cpp](https://github.com/ggml-org/whisper.cpp)
- **发言人区分。** 使用 FluidAudio 辅助程序和本机模型，为字幕回填发言人编号。从源码重建辅助程序时，将独立的 FluidAudio checkout 路径传给 `Scripts/build-speaker-helper.sh`。脚本会将会议分声入口加入该 checkout，再编译 CLI。 [FluidAudio](https://github.com/FluidInference/FluidAudio)

### 研究与 Codex 账号

**Pi 是研究编排器，OpenCode Go 是模型服务，Codex 是 Pi 可以委托的研究工具。** 三者各自配置。本机录音和本地 ASR 可以独立使用。

1. 安装 Node.js。使用 Node 24 和 Pi Agent 1.6.0 的组合做过本机验证。App 从 Homebrew 常用路径或 `~/.local/bin/node` 找 Node，默认从 `~/.npm-global/lib/node_modules/@earendil-works/pi-coding-agent` 载入 Pi。安装在其他位置时可用 `MEETING_PI_PACKAGE` 指向包目录。
2. 在 Pi 中用 `/login` 配置 **OpenCode Go**。App 的在线候选与翻译读取本机 `~/.pi/agent/auth.json` 中的 `opencode-go` 凭证。本版 Pi 使用 DeepSeek V4.1 Flash。
3. 安装 **Codex CLI**，运行 `codex login`，用具有 Codex 使用权限的 ChatGPT 账号登录。用 `codex login status` 检查。Codex 委托还要求这个账号能访问 App 配置的 GPT-6 Luna 模型。App 可发现 Codex 桌面版附带的 CLI，以及相应的用户或 Homebrew 安装路径。
4. 按需通过 `codex mcp add` 配置自己的本机 stdio 工具，用 `codex mcp list` 检查。App 按 `searxng`、`doubao`、`research-engine`、`local-rag` 和 `jev` 查找相关连接。SearXNG 需要可用的实例，豆包需要自己的登录和桥接，Research MCP、检索索引和 Jev 各自需要服务和凭证。内置本地文档搜索还支持 `qmd` CLI，需要先建索引，并通过 `QMD_INDEX` 指定索引名称。没有某项工具时，可按已配置能力选用其他研究路径。

```bash
npm install -g --prefix "$HOME/.npm-global" @earendil-works/pi-coding-agent@1.6.0
"$HOME/.npm-global/bin/pi"
```

[Pi Agent](https://github.com/earendil-works/pi) · [OpenCode Go](https://opencode.ai/docs/go/) · [Codex CLI 安装](https://learn.chatgpt.com/docs/codex/cli) · [Codex 登录](https://learn.chatgpt.com/docs/auth?surface=cli)

## 豆包调用与候选过滤

自动校名优先复用本场证据和公开搜索，仅高价值且有拼写疑点的名称进入豆包合批。后台至少间隔 5 分钟，每小时最多 6 批，每场最多 8 批。会议助手内每日合计最多 20 次，主动研究每项最多 1 次。限流后停止本场后台调用并保存冷却状态。自动候选过滤 X 总、X 哥等称呼，手动添加及已有研究记录保留。跨应用总预算仍需由 Personal MCP Hub 实施。

## 会议记录与数据流向

- App 将音轨、字幕、研究记录与候选保存于 `~/Library/Application Support/MeetingVoiceAssistant/Meetings`。在线翻译、候选发现和研究会按所启用的能力，将相关文本或公开查询问题发给对应服务。请根据会议的保密要求选择功能。
- 研究记忆在后台逐条核验，报告无需等待。应用会复用搜索摘录，必要时访问研究工具返回的公开 HTTPS 网页或 PDF，并可将公开主张与摘录交给 Jev 核验。未确认的线索与已核实事实分开显示。
- 日历匹配依赖另行配置的 OpenPlaud，可用 `MEETING_OPENPLAUD_DIR` 指定其位置。自动标题根据字幕生成，手动标题优先。
- Obsidian 导出在会议结束后执行。v0.1.4 使用固定的 iCloud Vault 路径 `~/Library/Mobile Documents/iCloud~md~obsidian/Documents/Obsidian Vault`，识别到该 Vault 后写入 `20 meeting assistant`。其他 Vault 布局可在源码中的 `MeetingNoteExport.swift` 调整。

## 从源码构建

需要 Swift 6 和支持 macOS 15 的 Xcode 或 Command Line Tools。在仓库根目录执行以下命令，构建与定向测试均使用本项目脚本。

```bash
swift build
bash Scripts/test.sh --filter MeetingResearchStoreTests
MEETING_BUILD_CONFIGURATION=release MEETING_VOICE_APP_OUTPUT="$PWD/.build/会议语音助手.app" bash Scripts/build-app.sh
```

`Sources/MeetingCapture` 负责音频采集和混音，`Sources/MeetingCore` 管理字幕状态，`Sources/MeetingVoiceAssistant` 包含界面、模型连接、会中研究和归档。`Packaging` 保存本机适配脚本和应用资源。

## 许可证

项目源码采用 [MIT 许可证](LICENSE)。发行包所含第三方组件保留各自的许可声明。模型权重按其发布方的许可获取。
