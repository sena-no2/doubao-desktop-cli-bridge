# 豆包桌面控制桥：让 ChatGPT/Codex、DSH 等本地程序调用已登录的豆包客户端（Windows CLI）

> 让 **Codex / ChatGPT 侧的本地代理、DSH 或其他本机程序**把任务交给已经登录的**豆包桌面客户端**，把豆包回复作为纯文本返回。无需火山方舟 API Key，不修改豆包程序文件；它是 Windows UI Automation + 剪贴板输入/文本稳定检测的外部自动化桥。

[English TL;DR] A PowerShell UI-automation bridge for the Windows Doubao desktop app. Local agents invoke `doubao-ask.ps1 -Prompt "..."`; the script finds the signed-in Doubao composer, pastes the request, waits for the real reply to finish, and returns only the reply text on stdout. This is unofficial UI automation, not a Doubao API.

## 解决什么问题

ChatGPT/Codex 本身不能直接调用豆包的闭源客户端。本工具将“在豆包里提问、等它答完、取回答案”封装为一个命令行调用，因此任何能执行本机命令的代理（包括 DSH）都可把豆包当作可委派的桌面助手：

```text
Codex / DSH / 本地脚本 ──启动 PowerShell──▶ doubao-ask.ps1 ──UIA──▶ 豆包桌面客户端
                                                          ◀─纯文本回复─ stdout
```

技能/模型决定“何时交给豆包”，本桥只负责可靠地把一次问题送达并取回一次回复；不会自动拆解长任务或审核答案真伪。

## 用法

```powershell
# 在仓库根目录（命令名可按需要加入 PATH）
powershell.exe -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File ".\doubao-ask.ps1" -Prompt "只回复最终整数，不要过程：25 × 4 = ?"
```

也可用 `doubao-ask.cmd -Prompt "..."`。成功时 stdout 只有豆包答复（UTF-8），退出码0；诊断走 stderr，失败非0。可选 `-TimeoutSec 180`、`-StableMs 3500`、`-NoRestoreFocus`、`-DebugTrace`。开发时实测 `37 × 43 = ?` 返回纯文本 `1591`。

## 工作方式

1. 通过 Win32 `EnumWindows` 找可见的豆包进程主窗口。
2. 使用共享的 [GamepadPttBridge.psm1](GamepadPttBridge.psm1) UIA 逻辑定位当前版本的输入框（ProseMirror/tiptap，旧 doc_editor 到新 input-engine-container 均有兼容处理）并读取现有草稿；有未发送草稿时默认拒绝，避免覆盖。
3. 将 Prompt 送入输入框并发送；轮询回复区域直到任务结束且文本稳定，过滤“用时/消耗”、侧栏等界面噪声，只输出回答正文。
4. 除非 `-NoRestoreFocus`，结束时尽量恢复调用前前台焦点。

## 验证范围与已知限制（务必读）

- **Windows 桌面 UI 自动化，非官方 API、非豆包开源代码。**需要已登录且解锁的豆包桌面版；客户端升级可能改变控件树/文本格式导致失败或过滤不全。
- 开发时在豆包普通「对话」页验证了算术往返；若客户端停在「豆包工作」首页，请先切回顶部「对话」。不要在豆包工作模式运行这个桥；工作连接器是另一类工具。
- 一次只运行一个调用。发送时豆包会短暂到前台；别在用户正使用豆包时并发调用。仅使用本人账号本来可用的额度，不创建 API Key、不自动绕过付费或风控；界面显示消耗由客户端决定。提醒：把内容交给第三方/AI客户端前自行判断隐私与条款。
- `-StableMs` 是文本稳定性启发式，不保证所有长回复都及时/完整提取；Timeout、草稿冲突、窗口变化会报错而非重发猜测。没有针对每版客户端、多显示器 DPI、所有语言或富媒体回答的穷尽测试。自动化日志只写事件/长度，不写正文；本项目不携带日志与用户数据。
- `GamepadPttBridge.psm1` 从同作者的开源项目 [doubao-chatgpt-gamepad-voice](https://github.com/sena-no2/doubao-chatgpt-gamepad-voice) 内置一份以便本仓库独立运行；该模块同时服务手柄语音桥。不同授权许可为 MIT。

## 与“手柄语音”“DSH/LLM 互操作”的关系

- 本仓库是**程序化文本委派**：本地代理可一次提问取回答案；不需要麦克风。
- [doubao-chatgpt-gamepad-voice](https://github.com/sena-no2/doubao-chatgpt-gamepad-voice) 是**实体手柄按住说话**给豆包/ChatGPT：用 Win+H 语音输入，不是让 GPT 自动调用豆包。
- DSH/ChatGPT 桌面原生 computer-use 可操作 GUI；本项目是明确可审计、可取回 stdout 的窄工具，不宣称能替代完整 computer-use，也不包含“DSH 控制 GPT”的源码（那属于通用桌面工具能力，不是本仓库写的代码）。

## 自测与排障

`doubao-ask.ps1` 无真实对话烟测脚本是为了避免误发消息；开发使用 PowerShell 语法解析及真实单次问答。 PowerShell 5.1 + 桌面版 .NET UIA；若报找不到窗口：确认 Doubao.exe 可见非仅托盘、当前页面有输入框；若回复夹带 UI 文本或超时，用 `-DebugTrace` 并适配新版控件。上传到 GitHub 的副本仅调整模块引用为本仓库根目录并移除本机路径，核心逻辑与实测版一致。

[MIT](LICENSE)。豆包、ChatGPT、DSH 是其各自权利人的商标/产品，本项目不隶属、未获其官方背书。
