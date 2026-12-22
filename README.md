# 划词翻译（DSH bundle · macOS / Windows）

在任意 macOS 或 Windows App 里选中文字 → 选区旁浮出「译」按钮 → 点开原生翻译窗口。译文由 DSH 调用 DeepSeek 模型（`deepseek-flash`，`reasoningEffort: low`）生成。

翻译窗口新增了 **朗读** 按钮，可以把英文读出来：语音来源可选 **DeepSeek 语音**（DeepSeek 账户或 API Key，按字符计费），也可以选 **系统语音**（macOS `AVSpeechSynthesizer` / Windows `System.Speech`，本地、免费）。

## 安装原生助手

Host 插件加载后还差一个原生助手 App（它负责浮窗、读选区和播放语音）。首次使用、更新了下面的源码之后，都需要重新编译安装：

### macOS

```bash
bash macos/build-app.sh
```

需要 Xcode Command Line Tools（`swiftc`）。脚本会编译 `macos/app/main.swift` 并安装到：

`~/Library/Application Support/DSH/SelectionTranslate/DSHSelectionTranslate.app`

首次使用需要授予 **辅助功能** 权限（**系统设置 → 隐私与安全性 → 辅助功能**）。插件由 DSH 直接启动助手，助手会继承 DSH 已有的辅助功能授权，通常只需在列表里勾选 **DeepSeek Harness**；如果列表中出现 **DSH 划词翻译**，也可以按旧方式为它单独勾选。若没有授权，第一次启动时系统会弹出提示。没有这一步读不到其他 App 的选区。

### Windows

插件自带一个用相同源码预先编译好的 `windows\DSHSelectionTranslate.exe`。首次启用（或重新启用）插件时，Host 会把它复制到 `%LOCALAPPDATA%\DSH\SelectionTranslate\DSHSelectionTranslate.exe`，不需要你额外操作。

如果想从源码重新编译（修改 `windows\app\Program.cs` 之后必须做），在 PowerShell 里、插件目录下运行：

```powershell
powershell -ExecutionPolicy Bypass -File windows\build-app.ps1
```

脚本使用 Windows 自带的 .NET Framework 4.x C# 编译器（`csc.exe`）编译 `windows\app\Program.cs`，生成 `DSHSelectionTranslate.exe`，安装到：

`%LOCALAPPDATA%\DSH\SelectionTranslate\DSHSelectionTranslate.exe`

Windows 10/11 一般已自带所需组件（.NET Framework 4.x、WinForms 和 `System.Speech`）；脚本不需要管理员权限。

重新编译或首次安装之后，请在 DSH 的插件面板里 **停用再启用「划词翻译」**（或重启 DSH）让插件启动新的助手。Windows 版是一个 WinForms 程序，不需要管理员权限。若已经装过旧版，预编译 exe 不会覆盖已存在的本地文件；请用上面的脚本重建，删除本地 exe 后重新启用也可以。

## 使用

1. 在任意 App 里选中文字（≥ 2 个字符）。macOS 用辅助功能读选区、失败时回退剪贴板；Windows 使用全局鼠标监听，配合 `Ctrl+C` 读选区。
2. 选区附近浮出圆形「译」按钮（macOS 在选区右下角，Windows 在鼠标附近）。
3. 点「译」打开翻译窗口：译文、目标语言、**朗读语音来源**、**朗读**、复制。
4. 默认模式是 **点击图标**：先浮出「译」按钮，点它才翻译。可切换为 **划词即译**：选中文字立刻翻译并弹出窗口。macOS 菜单栏的「译」菜单、Windows 托盘菜单里也有同一个开关。

目标语言默认「自动」：中文选区译成英文，其他语言译成简体中文；也可以固定成简体中文 / English / 日本語 / 한국어。

### 朗读

翻译窗口第二行的 **朗读语音** 下拉框有两个来源：

| 来源 | 实现 | 说明 |
| --- | --- | --- |
| DeepSeek 语音 | DeepSeek `/v1/tools/tts`，复用 DSH 的 DeepSeek 账号登录或 API Key | 需要登录 DSH 账号或配置 API Key；按提交字符计费 |
| 系统语音 | macOS `AVSpeechSynthesizer`，Windows `System.Speech.Synthesis` | 本机语音、免费；优先选择与文本语言匹配的已安装语音 |

点击 **朗读** 开始，按钮会变成 **停止**，再点一次或关闭窗口即可停止。

默认会挑英文来读：

- 如果译文是英文（目标语言为 `en`），读译文；
- 否则如果原文是英文，读原文；
- 否则读译文（例如中文原文译成日文时）。

如果你在译文框里选中了一段文字，朗读按钮会读那段选区。DeepSeek 语音一次最多 5000 个字符（超长会分片请求后拼成一段音频）。系统语音的可用音色取决于操作系统已安装的语音包；Windows 若没有对应语言的语音，会回退到第一个可用语音。

## 组件

| 文件 | 作用 |
| --- | --- |
| `index.js` | Host 插件：`127.0.0.1` 回环桥接（随机端口 + 随机 token，写入 `$DSH_HOME/selection-translate/bridge.json`，权限 0600）。`/translate` 用 `ctx.llm` 调 DeepSeek，失败回退宿主 `translator`（Bing）；`/speak` 通过 `ctx.deepseekAuth` 调 DeepSeek 语音接口，返回 WAV。还负责按平台启动/停止 native helper。 |
| `macos/app/main.swift` | 原生 macOS 助手（AppKit）：全局鼠标监听、Accessibility 选区、浮动「译」按钮、翻译窗口、菜单栏、朗读播放。 |
| `macos/build-app.sh` | 编译、打包、ad-hoc 签名并安装 macOS 助手。 |
| `macos/translate.sh` | macOS「服务」菜单脚本（右键 → 服务 → DSH 划词翻译），无辅助功能权限时的兜底。 |
| `macos/install-service.sh` | 安装上述 macOS 服务菜单项。 |
| `macos/watchdog.sh` | macOS 看门狗：DSH 崩溃、桥接失联后结束残留助手。 |
| `windows/app/Program.cs` | 原生 Windows 助手（WinForms，C# 5 兼容）：全局鼠标钩子、`Ctrl+C` 读选区、浮动「译」按钮、翻译窗口、托盘菜单、DeepSeek / 系统语音朗读。 |
| `windows/build-app.ps1` | 用 Windows 自带 `csc.exe` 编译并安装 Windows 助手。 |
| `windows/watchdog.mjs` | Windows 看门狗：DSH 崩溃、桥接失联后结束残留助手。 |

Windows 助手会把偏好（模式、目标语言、朗读语音来源）存到 `%LOCALAPPDATA%\DSH\SelectionTranslate\prefs.txt`，日志在 `helper.log`。macOS 偏好使用 `UserDefaults`。

## 配置（bundle patch 的 `config`）

| 字段 | 默认 | 含义 |
| --- | --- | --- |
| `modelProvider` | `deepseek-account` | 模型路由 |
| `model` | `deepseek-flash` | 模型 id |
| `reasoningEffort` | `low` | `off` / `low` / `high` / `max` |
| `maxTokens` | `4096` | 单次输出上限 |
| `chunkChars` | `4000` | 翻译长文本分片长度 |
| `targetLanguage` | `auto` | `auto` 或语言代码 |
| `timeoutMs` | `60000` | 单次翻译模型请求超时 |
| `port` | `0` | 桥接端口，0 由系统分配 |
| `fallbackToTranslator` | `true` | 模型失败时回退 Bing |
| `ttsVoice` | `stella` | DeepSeek 语音音色：`stella`（女声）/ `tide`（男声） |
| `ttsChunkChars` | `1200` | DeepSeek 语音分片长度（上限 5000） |
| `ttsMaxChars` | `5000` | 一次朗读最多接受的字符数 |
| `ttsTimeoutMs` | `120000` | 单次 DeepSeek 语音请求超时 |

## 限制

- **macOS**：需要辅助功能权限；未授权时选中文字不会出现图标（菜单栏「译 → 检查辅助功能权限…」可重新授权）。助手由 DSH 直接启动，通常会继承 DSH 的辅助功能授权，**重新编译后一般不需要单独重新勾选**；如果你单独用 `open` 启动过旧版助手，历史 TCC 记录可能仍要求对那个 ad-hoc 签名重新授权。只有通过 Accessibility 暴露选区的 App 才读得到；终端类通常读不到。
- **Windows**：Windows 读取选区依赖模拟 `Ctrl+C`：拖动选择或双击单词会触发，读取后会把剪贴板恢复为原来的文本（只恢复文本内容，其他格式可能丢失）。为避免误发 `Ctrl+C` 中断命令，Windows Terminal、`cmd`、PowerShell 等终端进程会被跳过；不支持复制选区的 App 也读不到。Windows 助手未签名，若系统弹出 SmartScreen 提示，选择“仍要运行”即可（这是本机源码编译的 exe）。
- Windows 的本地语音来自 `System.Speech` 可见的 SAPI 语音；Windows 11 的新“讲述人/OneCore”自然音色不一定在列表里。
- 选中的文字会发给 DeepSeek 做翻译（失败时发给 Bing）；**只有选择 DeepSeek 语音时**才会把要朗读的文字发给 DeepSeek 语音接口并产生费用。选择系统语音不会上传文字。选中的内容不落在 DSH 会话里。
- 助手的生命周期由插件管理：插件启用时启动，**在插件面板里停用/卸载插件时退出**。另有看门狗兜底：DSH 崩溃/被强杀导致桥接失联约 30 秒后，自动结束残留助手。Windows 上没有 LaunchAgent / 服务，开机不会自行启动。
- 「划词即译」模式下每次选词都会弹窗，想安静就切回「点击图标」。
