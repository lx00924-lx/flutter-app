# 待办事项（Backlog）

> 这里放**已确认要做、但还没做**的改动。用户口头交代"先记一下、下次再做"的条目也记在这。
> 做完一条就把对应小节删掉（别留"已完成"的历史 —— 那属于 git log 的职责）。

---

**当前有 1 条待办**（第 1 条，用户 2026-10-14 报的「回复推不到 App」，确认要修但先不动）。
下面三条是**已完结或"以后再做"**的规划项，留在这里只为备查：
第 2 条是将来才启动的 Linux 适配，第 3 条是安装器的收尾记录（提权那条代码已写完，已决定不单独实测），
第 4 条是 M5 的评估结论（**已决定先不做**）。

---

## 1. 回复推不到 App（用户 2026-10-14 报，先记不改）

**要什么**：一轮里只要出现过工具调用，**最后产出的回复要能可靠送到 App**。现在它会静默丢掉，
而且 App 上看不出"丢了"——只看到角色没说话。

**为什么**：用户 2026-10-14 一上午撞了三次，原话是「又发送失败了，先记一下吧，以后修」。
代价最大的一次是 10-13 21:51 那条打包含令：中继把它判成"等待用户处理"、超时顺延 30 分钟后
`[Agent Execution Failed]: 本地 Agent 执行超时`，用户在浏览器里盯着以为角色没收到，最后在手机上打断重发。

**已确认的事实**（别再重新查一遍）：

- **回复是产出过的**：中继日志里那轮末尾有
  `[Server Background Gen] 跳过二次润色：用户已关闭该功能（直接用电脑端输出）`
  —— 模型输出已经拿到，丢在**推送**那一段。
- **下拉刷新救不回来**：用户实测过，App 的增量补拉不带这类消息。所以它不是"补拉"能修的，
  只能从发送端修（这条推翻过一次"刷新一下就好"的建议，别再提）。
- **桥接的中继连接每 ~23 秒断一次重连**（`bridge-run.log`，形态固定）：
  `[↻ 恢复] → [WS 握手受阻 WinError 64] → [✗ 注册被拒] HTTP 403 → [✓ 监听中]`。
  可疑点在「中继 → 桥接」这一跳：中继把结果塞进 `pendingPollResolvers` / `queuedTasks`
  （`server.ts` 里 `/api/agent/answer-question` 和任务派发两处同构），
  **若正好塞在桥接重连的窗口里，payload 可能落进一个马上被替换掉的对象**。⚠️ **这条尚未证死。**

**怎么做 / 注意事项**：

- 先把**三个**症状分清（现在混在一起）：① 回复丢 ② 选择框答复到不了宿主 ③ 僵尸待办拖死任务。
  ②③ 已能定性 —— **待办的生命周期没跟宿主同步**（宿主被重启打断、没机会发 resolved，
  中继就留着 24 小时，`server.ts` 的 `pendingQuestions` 与 `QUESTION_TTL_MS`）。
  **① 还没定位**，是这次的真正目标。
- ⚠️ **别用"再加一层重试"糊过去**：这三条都是"状态没同步"的形状（旧任务/旧快照盖住新状态），
  重试只会把重复消息一起带进来。
- 复现入口：App 发一条会让角色调工具的消息，然后对照 `server-run.log` 的 `跳过二次润色`
  与手机上是否出现回复。

## 2. Linux 桌面适配（以后再计划）

**要什么**：让 App 能在 Linux 桌面跑起来（`flutter build linux`），并产出 `.deb` / AppImage。

**为什么现在不做**：安装器选型（见下）已确定**只管 Windows**，Linux 那边不需要"安装向
导"这种东西，所以不阻塞当前开发。等 Linux 真成为目标再启动。

**先说结论，免得下次走弯路**：

- **Linux 不需要"再开发一个安装器"**。那边没有"下一步、下一步"的向导文化，用户通过
  包管理器装。对应物是**打安装包**，不是写安装程序：

  | 格式 | 怎么产出 | 要写 UI 吗 | 用户怎么装 |
  | :--- | :--- | :---: | :--- |
  | `.deb`（Debian/Ubuntu） | `dpkg-deb --build` 或 `fpm`，一条命令 | ✗ | `apt install ./x.deb` 或软件中心双击 |
  | `.rpm`（Fedora/RHEL） | `rpmbuild` 或 `fpm` | ✗ | `dnf install ./x.rpm` |
  | **AppImage** | `linuxdeploy` + `appimagetool` | ✗ | **双击直接运行，不用安装** |

- **AppImage 天然满足"单文件"**，而且比 Windows 更彻底（不是"一个文件安装"，是"一个文件直接跑"）。
- ⚠️ **Linux 包必须在 Linux 上构建**（`dpkg-deb` 是 Debian 的工具，Windows 上产不出）。
  推荐放 **GitHub Actions 的 ubuntu runner**，tag 一推自动出 `.deb` + AppImage，本机不用装 Linux 环境。
- ⚠️ WebView2 是 Windows 独有的；Linux 上渲染 HTML 的等价物是 **WebKitGTK**（Tauri 在 Linux
  就是这么做的）。但既然 Linux 不需要自定义向导，这条基本不会用到。

**真正的工作量在"App 根本没移植过 Linux"**（2026-10-04 实测，非推测）：

```
flutter_app/linux/ 平台目录   ✘ 不存在（从未为 Linux 构建过）
Platform.isWindows           27 处
Platform.isAndroid           29 处
Platform.isLinux             15 处   ← 当初留过口子，但没成体系
```

插件支持逐个核过 `pubspec.yaml` 的平台声明，**大部分没问题**：

| ✅ 声明了 Linux | ❌ 没有 Linux 实现 |
| :--- | :--- |
| `window_manager`、`flutter_local_notifications`、`record`、`audioplayers`、`image_picker`、`file_picker`、`path_provider`、`shared_preferences` | **`flutter_tts`** → 朗读功能要另找方案<br>**`mobile_scanner`** → 扫码配对要另想办法（或 Linux 上只支持手输 Token） |

- ⚠️ `tray_manager 0.7` 只是个**兼容壳**（底层已换成 nativeapi 那套，见
  `lib/services/tray_service.dart` 顶部注释），它的 Linux 托盘支持**要单独确认**。
  不过 App 里 `TrayService.supported` 现在写死 `Platform.isWindows`，本来也要补分支。
- 要重写的 Windows 专属逻辑：**托盘、开机自启（注册表 `HKCU\...\Run` →
  `~/.config/autostart/*.desktop`）、桥接进程管理**。

**好消息**：后端天然跨平台 —— 中继是 Node、桥接是 `lxai_bridge.py`（Python），**一行都不用改**。

**建议的顺序**（打包是整条链里最省事的一步，别和"移植 App"混在一起估工作量）：

1. **App 移植**：`flutter create --platforms=linux .` 生成平台目录 → 补上面那些平台分支 →
   解决 `flutter_tts` / `mobile_scanner` 两个缺口；
2. **打包**：`.deb` + AppImage，几十行脚本，放 CI 跑；
3. **自定义 UI 的安装向导只做 Windows**，Linux 走包管理器那套标准流程。

## 3. Windows 安装器：已完结，只剩一条未实测

主仓库的 `installer/` 是**旧的 Inno Setup 版**，已不再迭代；自研安装器在**独立仓库**
`F:\ai\flutter\lxai-setup-flutter`（GitHub `lx00924-lx/lxai-setup-flutter`），
**D 方案（C++ 安装逻辑 + WebView2 渲染 HTML/CSS 界面）已实现并发布** ——
`tool\build-installer.ps1` 一键出单文件 `output\LxAI-Setup-<版本>.exe`（约 25.5 MB），
单文件、卸载器、注册表卸载项、快捷方式、开机自启全部落地并实测过。

⚠️ 但 `installer/runtime/python` **不能删也不能挪**：新安装器的
`tool/build-payload.ps1` 硬编码从这里取私有 Python 运行时（`$RepoRoot\installer\runtime\python`）。
（完整口径见根 `AGENTS.md` §8 的安装器一节。）

**已有但未实测**：UAC 提权路径（`RelaunchElevated`，`ShellExecuteEx` + `runas`）。**代码是完整的，已决定不专门去测。**

- 链路：安装报"没权限"→ 界面露出「以管理员身份重试」→ `elevate` 消息 → 原生 `ShellExecuteEx(runas)`
  带 `--elevated --auto --dir` 把自己重新拉起 → 新进程自动开装并关掉旧窗口。参数解析、自动安装触发
  都在（`native/src/main.cpp` 的 `RelaunchElevated` / `g_autoInstallDir`，界面在 `native/ui/index.html`）。
- **为什么不必测**：默认装到 `%LOCALAPPDATA%\Programs\LxAI`（免管理员、不弹 UAC），用户不改路径就永远走不到
  这条分支；真走到时的行为也是良性的（UAC 点"否"→ 旧窗口原地不动、错误说明还在，用户仍可改目录）。
- 真要验证时再按 `AGENTS.md` §8 的沙箱流程隔离跑，别拿真机当试验场。

## 4. Windows 安装器 M5：评估过，**决定先不做**

M5 的原始定义在**同一层的研究目录** `lxai-installer-research`（与 `123`、`lxai-setup-flutter` 并列）
的 `笔记-04-自研安装器方案.md` 里程碑表里：**代码签名 + 与 App 自更新链路对接**，
验收是"首次运行无 SmartScreen；老用户能一键升级"。

**拆开看，一半其实早就做完了** —— 自更新侧现在是通的（2026-10-04 核对）：

`update_service.dart` 的 `checkUpdate()` 拉 GitHub Releases 并按平台匹配 asset → 设置页弹更新对话框
→ **应用内流式下载**（有进度/可取消/通知栏，不是开浏览器）→ 下载完自动拉起本地安装包
→ `launchWindowsInstaller()` 脱钩启动后 App 自己 `exit(0)` 释放句柄 → 安装器覆盖安装。
浏览器兜底只在 GitHub 里匹配不到 asset 时才走。

**真正的缺口只剩两项**：

| 缺口 | 现状 |
| :--- | :--- |
| **代码签名** | 没买证书。唯一作用是消掉用户**首次下载运行时**的 SmartScreen「未知发布者」 |
| **静默升级（`/S`）** | **完全没有**。原生安装器命令行只认 `--uninstall` / `--elevated` / `--auto` / `--dir`；`registry.cpp` 的注释直说了"我们没做静默模式"。差别是：现在下载完会**弹出四步向导**，用户还要点「下一步 → 安装」 |

**为什么先不做**：

- **签名不影响"能不能替换原文件"**。Windows 上未签名的 exe 照样运行、照样能覆盖自己的安装目录；
  签名只影响下载时的信任提示。代价就是首次那一次警告，点「更多信息 → 仍要运行」即可，
  日常使用和之后每次覆盖更新都不受影响。**Android 才有硬约束**（换了签名密钥的 APK 无法覆盖安装）。
- **静默模式省不了多少**：用户点「立即下载更新」之后，只比"一键"多两下点击。要换来的是一条无界面
  安装分支 + 进度反馈 + 出错兜底，还得处理"装到 `Program Files` 时弹 UAC 打断静默"这个分叉。
- **包完整性校验目前是缺的**（Windows 侧没有 hash 比对，Android 侧有）：下载走 GitHub HTTPS，
  实际风险低，跟签名一样属于"要不要投入"的取舍。

**将来真要开工的顺序**：先补 `/S` 静默模式 + 包完整性校验（**纯代码、不花钱**），签名等有证书了随时补
（它不影响前两者的实现）。

---

## 5. 改完但**还没验**的（2026-11-18 02:2x 清空）

> ⚠️ 这一节和上面几条性质不同：上面是"还没做"，这里**代码已经写完、包也装过**，只是没实测。
> **验过一条就从表里删掉那一行** —— 留着会让人以为它还是坏的。
> 标"服务端已部署"的，说明 `F:\ai\flutter-app` 那份运行副本已经重编重启过了（不用再部署）。

| # | 改了什么 | 提交 | 怎么验 | 备注 |
| :--- | :--- | :--- | :--- | :--- |





**2026-11-17 凌晨实测通过（已从表里删，结论留档）**：

- **改密码真调服务端**（`097fa5e`）：改完能用新密码登上 ✅
- **离线登录兜底已删**（`097fa5e`）：停中继后登录明确报错、没有静默进 App ✅
  （文案是「请检查网络设置」这一类，不是「连接不到服务器」，语义对但不够准）
- **录音文件出公共目录**（`c9413ff`）✅
- **#18 ⑥ 崩溃迁移恢复**（`4a3addf`）✅ —— 中途强杀后重开是**前滚**，路径切到新目录、标记被清
- **#13 桥接端点**（`/v1/user-questions`）✅ —— 2026-11-17 扫码直连后桥接窗口打出三重证据：`[✓ 成功上线] WebSocket 长连接` + `[✓ 会话同步] 本地 **1** 个宿主会话、**18** 个可用模型`（原来是 `Synced 0 sessions`）+ `[选择框] 轮询已启动：ask_user_question 会经中继转发到 App`。长轮询模式下永远不会跑会话同步，所以「打出会话同步」本身就是走 WS 的证据。
- **#35 CAS 登录时序**（`e9b6390`）✅ —— 2026-11-17 实测两组路径：真实双机同时登录（V60/V30 都登进去、V30 被顶后**明确弹「账号已下线」**，不是静默 403），外加脚本打三组 `baseVersion`（0→409、999→409、正确值→200 且 version 递增）。**关键：409 分支在写槽位之前 return，冲突不会改动槽位。**
- **#36 扫码配对误报**（`57261c1`）✅ —— 用户原话：「之前是百分百报错，连上桥接了，报错也是必提示」；这次扫码**直接提示配对成功、零报错**。说明 8s→60s 的超时放宽确实盖住了隧道往返

- **设置页锁退不回**（`a5d4f44`）✅
- **语音没转成文字就拦下**（`4947155`）✅
- **改密码后弹「去登录」**（`4b2ff34`）✅

**✅ 2026-11-17 04:05 状态：这一节已经清空 —— 没有任何"改完没验"的东西了。**

> 唯一一个测不了的（`a82d09b` 的 `flush: true`，只有突然断电才触发）已由用户决定按「已修」记档。
> 以后再往这里加东西时，**验完立刻删行**，别再攒。
⚠️ **同一晚补的一处**（`a82d09b`）：`_writeMarker` 加 `flush: true`。

> **2026-11-17 用户决定按「已修」记档**：它的作用场景是突然断电，正常使用触发不了、没法实测；代码改动本身是确定的一行（`flush: true`），风险接受。
理由见下 —— 强杀能恢复不代表断电也能，标记本身不落盘就白搭：

> `writeAsString` 默认 flush=false，数据只进 OS 页缓存。强杀没事（OS 会刷），
> **断电时标记可能根本没落盘** → 下次开机读不到 → 「以为从没迁过」，
> 而现场是「旧目录搬一半 + 新目录一堆孤儿 + 设置指旧目录」——正是要防的三不像。
> 清标记那侧不用改：清完断电只会多跑一次幂等的恢复。

**语音消息这一整块（2026-11-16 凌晨）已验完**，不用再查：
底色/固定长度/进度竖线/20 根柱子的已播未播分色/暂停继续/长按重新播放/不落盘播放（`BytesSource` 在 Windows 后端可用）。
关键坑记两条：① `audioplayers` 的 Windows 后端（Media Foundation）**处理不了含空格的路径**，所以改成完全不落盘；
② 播放失败以前被 `catch` 静默吞掉，现在是 AppLogger + SnackBar，**不许再改回静默**。

## 8. 语音输入的四条路（2026-11-17 摸清，**先不做**）

**背景**：现在「没填转写 Key 就拦下不发」（`4947155`）是按「模型听不见音频」设计的。用户提出：
如果填的是**支持语音输入的模型**（GPT-4o / Qwen-Omni 这类），转写就是多余的中间层。

**2026-11-17 逐条查清的事实**：

| 路 | 可行 | 判定依据 |
| --- | --- | --- |
| ① 模型原生听音频（走 DSH） | ❌ | `dsh-api-remotes` 里 `inputModalities` 只认 `text` / `image`，**没有 `audio`**。已把 `0.2.2-rc.3` 的包下下来搜过 `literal("audio")` —— **仍然没有**。升级 DSH 解决不了 |
| ② DSH 内置 SenseVoice 转写 | ✅ 但只服务浏览器麦克风 | `dsh-experimental-voice-input-bundle` 本地已装（0.2.1 就有），描述是 `Experimental voice input with local SenseVoice`，**0.2.2 描述一字未改** |
| ③ 音频发桥接 → DSH 转写 | ✅ 需要自己接一层 | 桥接/插件要加 `audio` 通道，把音频喂进 `speechToText` 服务 |
| ④ 普通模式直发 `input_audio` | ✅ 但 App 没实现 | `api_service.dart` 的 `multiContent` 只处理 `text` / `image_url`，音频落进 `[文件附件]` 占位；`chat_provider.dart:1806` 在没转写时发的是`「语音消息」`四个字 |

**⚠️ ④ 的前置条件没定**：用户 2026-11-17 说「普通 API 聊天我还再想要不要砍掉」——**如果砍掉普通模式，④ 这条也就不存在了**。所以这件事要等那个决定，别先做。

**要的最终形态**是四层降级（按优先级）：填了 ASR Key → App 转写；没 Key + 模型支持音频 + 普通模式 → 直发 `input_audio`；没 Key + DSH 模式 → 发桥接让 DSH 转写；都不满足 → 拦下提示。

**注意**：`input_audio` 不是所有端点都收（DeepSeek 就不收），发错会 400。所以必须配一个「该模型支持音频输入」的开关，不要做能力探测。

**DSH 升级的独立结论**（跟语音无关，留档）：本地 `0.2.1-rc.2` vs npm `0.2.2-rc.3`，依赖 86→91。新增 `dsh-cua-bundle`（Computer Use Agent）、`dsh-deepseek-chat-import`、`dsh-personalized-recommendations`、`dsh-experimental-liveshare`、`dsh-official-bundles`、`dsh-experimental-forge-bundle`；移除 `dsh-experimental-agent-team-profile`。**没有 changelog，只能从包名推断**，所以无法评估行为变化。**用户 2026-11-17 决定先不升。**

## 9. 中继安全审计 26 条（2026-11-17 用户明确「安全我不懂，你独立做完」）

> **状态：26 条全部处理完毕（2026-11-18 凌晨）** —— 25 条已修并部署，1 条（㉔）核实后不适用。
> 其中两条的 **App 侧改动要重新打包才生效**：③（扫码带身份头）、⑯（改密码 8 位校验）。
> 每条都有实测判据（拦截请求 / 正常路径不误伤），不是"改完就算"。

> 完整清单（病根、行号、修法、危害）在 `记忆/待办/42-安全审计.md` ——**那份是权威，这里只排期**。
> ⚠️ 行号基准 7323 行那版，现在已涨到 7350+，**认函数名不认行号**。
> ⚠️ 报告里另有 **15 项「查过没问题」**（别再重查）和 **7 项「未确认」**（改到相关条目时顺带查）。

### 已完成（2026-11-17）

| # | 漏洞 | 提交 | 状态 |
| :--- | :--- | :--- | :--- |
| ① | `/api/upload-chunk` 路径穿越（可覆盖 `dist/server.cjs`） | `ae4aaa0` | ✅ 已修 + **已实测拦截**（攻击请求返 403）+ 已部署 |
| ② | `rotate-token` 无身份校验 | `ae4aaa0` | ✅ 已加 `verifyUserIdentity` + 已部署 |

### 下一步：先查 7 项「未确认」（**都是本地命令，不改代码**）

这几项决定后面几条是「高危」还是「只是代码异味」，**先查再修，别按报告原判动手**：

| # | 要查什么 | 命令 |
| :--- | :--- | :--- |
| 1 | `.secrets/master.key` 有没有被 git 跟踪过 | `git log --all -- .secrets/master.key` + `git ls-files .secrets` |
| 2 | 生产 `settings.json` 里还有没有账号在用 `kLegacyDefaultAgentToken` | 读生产 settings 搜这个串 |
| 3 | `ttsApiKey` 实际有没有落盘 | 同上 |
| 4 | multer 的 CVE 命中 | `npm audit` |
| 5 | 生产有没有配 `GEMINI_API_KEY` | 看生产 `.env` |
| 6 | 源站安全组是否只放行 Cloudflare | 决定 ⑱ 可利用性（**这条要看你的服务器控制台**） |
| 7 | `resolveOrCreateUserAgentToken` 账号不存在时会不会写 settings | 读代码 |

### 再下一步：按依赖分组

**A. 我能独立改、无前置依赖**（改完一条验一条）

| # | 一句话 | 风险 |
| :--- | :--- | :--- |
| ④ | token 经 `io.emit` 全局广播 → 改 `io.to(user_<owner>)` | **高**（这条不修等于 token 人人可见） |
| ⑧ | 8 个 Agent 事件端点无归属校验 → 统一 `verifyAgentOwnership` | 高 |
| ⑨ | `.bat` 生成接口命令注入 → token 加字符白名单、harnessUrl 走 `safeScriptUrl` | 高 |
| ⑦ | `/api/funasr-ws` 无鉴权 + 无 SSRF 防护 + `rejectUnauthorized:false` | 中 |
| ⑩ | `check-session` 消费早于校验 + catch fail-open 回 token | 中 |
| ⑬ | `pending-decisions.json` 明文落盘 token → 落盘前删/哈希 | 中 |
| ⑭ | 日志打印完整 Agent Token → maskToken | 中 |
| ⑮ | `model-limits` POST 无鉴权 | 中 |
| ⑯ | `change-password` 无限流、新密码只要 6 位（注册要 8 位） | 中 |
| ⑳ | `auth-session` 用 `Math.random()` 生成配对码 → `crypto.randomBytes` | 中 |
| ㉓㉔㉕ | `ttsApiKey` 未清 / 硬编码 token 未排除 / `chat/cancel` 无校验 | 低 |

**B. 要 App 和服务端一起改**（不是单独改服务端就行）

| # | 一件事 | 卡在哪 |
| :--- | :--- | :--- |
| ③ | `auth-confirm` 只查「用户存在」 | **App 扫码时不带 `x-client-session-id`**（`scanner_screen.dart:110`）。先给 App 补 header，服务端才能收紧 —— **反了会把扫码配对打回 403** |

**C. 大改 / 要配套处理**（不能只改一处）

| # | 一件事 | 为什么算大改 |
| :--- | :--- | :--- |
| ⑤ | socket.io 整段无鉴权 | App 已不用它，**最干净是整段删掉**；但 `io.emit` 有 57 处在用，得一起处理 |
| ⑥ | `chat/generate` + `chat/stream` 无鉴权：SSRF + key 外带 | 要复用 ASR 那套 `ssrfViolation`，**并且禁止回退服务端 key** |
| ⑪ | 任意 ≥16 字符 token 可注册假 Agent | 涉及 register/poll/heartbeat/ws 四条路 |
| ⑫ | `bridge-transition` / `cancel` 无身份校验 | 低代价 DoS |
| ⑰ | 注销不删 `device_tokens.json`，旧凭证可复活 | 要同步改注销流程 |
| ⑱ | `listen(0.0.0.0)` + 无条件信任 `cf-connecting-ip` | **改完可能影响隧道**，要先确认源站暴露面 |
| ⑲ | `.gitignore` 没有 `.secrets/` | 先自查历史，再补 ignore |
| ㉑ | multer 已知 DoS CVE | 要 `npm audit` 确认后再决定升不升 |
| ㉒ | `/api/upload` 无鉴权 + 扩展名不限 → 存储型 XSS | 加鉴权 + 扩展名白名单 |

### 动手时的两条铁律（审计报告里写的）

1. **别因为「报告说是高危」就直接改**：①②③④ 是我逐行核实过的，其余是报告原判。**改之前把那条代码重新读一遍**。
2. **改完要走完整链路**：登录 → 收发消息 → 桥接上线 → 发任务。**加守卫把正常请求挡成 403 的事，这个项目历史上发生过**（见 `习惯.md`「改中继之后怎么部署」）。

## 10. 跨账号数据隔离缺失（2026-11-17 用户实测发现）

**用户原话**：「切换账号会加载上一个账号的设置和聊天记录等，没有做的不同账号隔离」

**现象**：在 App 里退出 A 账号、登录 B 账号后，界面会先出现 **A 账号的设置和聊天记录**，
而不是 B 账号自己的（或空白起步）。

**性质**：这是**跨账号数据泄漏**，不是体验问题 —— 两个账号本该互不可见，现在 A 的东西
会出现在 B 的屏幕上。服务器侧一直是按 `userId` 分文件存的（`messages_v2.json` 按 userId
分键、`settings.json` 按 userId 分键），所以**最可能漏在客户端**：退出登录时没把 Hive 里的
`sessions` / `messages` / `settings` 三个 box 清干净，或新账号登录后第一次拉取拿旧的本地缓存当底。

### ✅ 根因已定位（2026-11-18 23:40，三条全部落到代码行）

**1. Hive box 是全局单例，不带账号维度**（真正的根因）

`flutter_app/lib/main.dart` L43-45：
```dart
Hive.openBox('sessions_box'),
Hive.openBox('messages_box'),
Hive.openBox('settings_box'),
```
三处（L56-58 还有一遍预热）都是**固定名字**。所有账号共用这三个 cell ——
A 的数据在 box 里，B 登录后读的还是同一批 box，所以 B 看到的就是 A。

**2. 清空函数写好了但没人调**

`storage_service.dart` L254 `Future<void> clearAllData()` 会清 sessions/messages 两个 box，
但**全项目零调用点**（只有定义）。也就是说"退出时清本地"这一步从来没接上。

**3. `logout()` 完全没碰本地存储**

`settings_provider.dart` L835 `void logout()` 只做三件事：
`logoutServer(...)`（通知服务端）→ `stopSessionWatcher()` → `KeepAliveService.stop()` →
把 `_settings.isLoggedIn = false` 存一下。**Hive 一个字没动。**

**由此解释了 2026-11-18 注销实测里的现象**：用户注销账号 `1261600141` 时，
服务端日志是 `删除: {"users":1,"sessions":1}` —— messages/settings 一行没提，
因为该账号名下**从未产生过任何业务数据**（他在那个账号下看到的全是 `123` 的缓存）。
详见 `docs/数据库迁移-2026-11-18复核.md` 末尾。

### 修法：按 userId 分 box（**不要**用"登录时清空"）

登出时清空会连带清掉**还没同步上云的离线消息**（§上文那条坑），所以走分箱：

```
登录成功 → 用 loginAccount 算出 scope → Hive.openBox('messages_box_$scope')
退出     → 只 close，不 clear（数据留在该账号自己的箱里，下次登录还在）
```

⚠️ **`settings_box` 要拆成两个**：一个是"登录态"（存 `loginAccount`、`clientSessionId`，
登录前就要能读，保持全局），另一个是"账号设置"（按 scope 分箱）。
不拆的话登录前拿不到账号标识、分不了箱。

⚠️ **改动清单**（明天动手时照这个走）：
1. `main.dart`：去掉三个固定 `openBox`，改成登录后按 scope 打开
2. `storage_service.dart`：`_sessionsBox`/`_messagesBox` 改成可重新指向（不是 `final` 单例）
3. `settings_provider.dart`：`logout()` 里 `close` 当前 scope 的 box
4. **老数据迁移**：已有用户的 `messages_box` 等要搬到 `messages_box_<当前登录账号>`，否则升级后一片空白
5. 验证判据用上面那三条（A→B 看不到、B 改设置 A 不受影响、反序再来一遍）

⚠️ **老数据迁移这一步最危险**：搬错了就是"升级后聊天记录全没了"。
建议**先备份 Hive 目录**（桌面 App 在 `Documents`，手机在 App 私有目录），再动。

---

⚠️ ~~还没定位到具体代码~~（已定位，见上），当时列的排查清单保留备查：

| 查哪 | 为什么 |
| --- | --- |
| `settings_provider.logout()` / 退出登录流程 | 退出时是否 `box.clear()`，尤其 `sessions` box |
| `chat_provider.loadSessions()` | 登录切换后是否重新 load，还是沿用内存里的旧列表 |
| `hive_service.dart` 的 box 打开方式 | 按 userId 分 box 还是全局单 box（**全局单 box 就是根因**） |
| 冷启动 vs 热切换 | 杀进程重开是否复现（只有热切换复现 → 问题在内存） |

**验证判据**（三条全过才算修好）：

1. A 登录 → 发 3 条消息 → 退出 → B 登录：**B 看不到那 3 条**；
2. B 改一个设置（如背景色）→ 退出 → A 登录：**A 的设置没被 B 改掉**；
3. 反过来的顺序再来一遍。

⚠️ **别再犯的坑**：修这个时容易顺手"登录时清空本地库" —— 那会连带清掉
**还没同步上云的消息**（离线期间发的）。正确做法是**按 userId 分库/分键**，不是"登录时清空"。

## 11. 数据库迁移第三期 ✅ **全部完成**（2026-11-18）

第一、二、三期全部上线并验证（提交 `499dc2f` / `cbab4c0` / `f57ef24` / `d847047` /
`2f6998f` / `3633f39`）：`settings` / `sessions` / `messages` / `kv` 四张表都在
`messages_data/lxai.db` 里。详细记录见 `docs/数据库迁移-2026-11-18复核.md` §7 / §9 / §10。

### 11.1 图片从设置里拆成静态文件 ✅ 已完成（2026-11-18 23:00）

`customBackground` 416 KB / `userAvatar` 47 KB / `aiAvatar` 25 KB 原本以 base64 存在
`settings.data` 里，占设置体积的 99.6%。现在：

- 落盘 `messages_data/settings_media/<sha256前16位>.<ext>`（内容寻址，同一张图只存一份）
- 设置里存引用 `media:v1:<hash>.<ext>`
- 新增 `GET /api/settings/media/:userId/:fileName`（按 userId 鉴权；内容寻址所以可强缓存一年）
- `settings.data` **489548 → 约 1900 字符**
- App 端配套：`SettingsMediaCache`（App 私有支持目录，**持久化文件、不是可清缓存**）+
  `SyncService.fetchSettingsMedia()` + `SettingsProvider` 的「本地文件优先 → 没有就取 → 存本地」

分两步落地：先只做服务端（`loadSettingsFile` 读时拼回 base64，App 零改动），
再切成「服务端返回引用 + App 按 id 取」。**不兼容旧版 App**（用户明确说只有他一个人在用）。

验收：三张图拼回来与拆之前**逐字符一致**（416431 / 46551 / 24767）；
取图接口三个文件全部 200 + `image/jpeg` + 字节数对得上；不带身份头取图 **403**。

`splashImage` 现已纳入 `MEDIA_FIELDS`，与 `customBackground` / `userAvatar` / `aiAvatar` 一起拆为静态文件；App 启动页改用 `SettingsProvider.splashImageBytes`，不再直接解码 base64。客户端 128 / 640 / 400 KB 的预算常量仍保留，拆图只缩小上传体积，没有改变预算判断。

`settings_media/` 已新增标记清除 `cleanupOrphanSettingsMedia({dryRun})`：扫描 `MEDIA_FIELDS` 中的 `media:v1:` 引用，识别无人引用的文件，并跳过最近新增的文件（24 小时缓冲）。目前仅在启动 60 秒后运行一次 dry-run 并写 `[SettingsMedia]` 日志，尚未执行实际删除；先观察候选清单再决定是否启用删除。

### 11.2 剩余 6 个小文件迁进库 ✅ 已完成（2026-11-18 18:00）

`users` / `active_sessions` / `deletion_signals` / `model_limits` /
`pending-decisions` / `login_attempts` 全部进 `kv` 表，**行为不变**（整份 JSON 存一格）。

验收：kv 表 6 行；5 个文件与 JSON 逐字节一致；`active_sessions` 只有 `lastActive` 变新
（这正是「每 60 秒节流落盘」在 DB 上正常工作的证据）；`check-session` 返回 `{"valid":true}`
证明**请求路径**读得到；重启两次指纹不变。

### 11.3 真实发消息的写入路径 ✅ 已实测通过（2026-11-18 20:04）

用户从电脑端 App 发了一条「测试，此条消息来自电脑端app」，实测结果：

- `messages` 15 → **17**（16 是用户消息、17 是 App 预生成的 assistant 占位）
- **seq 1..17 连续无断档**
- 前 15 条老数据**一条没丢** —— 这条最关键：`saveMessages` 是「DELETE 全部 + 重插」，
  写坏了会丢老消息
- 日志无 `Socket error saving message`、无 `SQLITE_*` 报错

## 12. 中继侧剩下的小尾巴（2026-11-18 20:57）

### 12.0 存储 B 方案：先不动，记下升级时机（用户 2026-11-18 21:13 定）

现在跑的是 **A 方案**：`saveMessages` 是「`DELETE FROM messages` + 整表重插」，
`seq` 仍是「数组下标 + 1」（`i + 1`），没有 `AUTOINCREMENT`。
**每次写消息 = 把整张表删光再全部重插**，代码在 `server.ts` 的 `saveMessages`。

**B 方案 = 真自增 `seq` + 增量写**。用户明确说**现在不动，以后到合适时机再升**。

⚠️ **为什么升 B 风险大**：`seq` 是三个东西的共同基准 ——
**客户端增量拉取的游标**、**删除同步的判断依据**、**App 判「上次之后又多了哪些」的唯一依据**。
改它等于同时动三处，**必须单独一次、单独验，不能跟别的改动混**。

**升级的触发条件**（观察到任一条就该升了）：
- 消息几千条，且**发消息时能感觉到卡**
- 或日志里出现 `SQLITE_BUSY`
- 或单次写消息耗时明显上升（可在 `saveMessages` 前后打点测）

**现状**：17 条消息，DELETE+INSERT 也就几毫秒，**离那个点还很远**。

### 12.1 图片从设置拆成静态文件（用户 21:13 选 **B 真优化**）

数据库迁移收尾后，中继（`server.ts`）这边只剩这几条：

| 项 | 现状 | 要不要处理 |
| :--- | :--- | :--- |
| **图片从设置拆成静态文件**（§11.1） | ✅ 已完成，`settings.data` 从 489548 降到约 1900 字符 | — |
| **`server-run.log` 到 1.5 MB** | 有 5 MB 轮转，还没到 | 不急。⚠️ 大头是 `[Agent Hub]` 把工具调用内容也写进日志（实测翻到过我的命令描述），想降噪可以只记工具名不记参数 |
| **幽灵 `node ... server.cjs` 进程** | 又冒了一个（父是宿主 `node.exe` 而非 `cmd.exe`） | 不监听端口、不写库（杀前杀后指纹一致），无害。判据与排查命令见 `docs/数据库迁移-2026-11-18复核.md` §10 |

**没有别的了。** 中继的存储、鉴权、登录互斥、删除同步、消息收发都在本次迁移里实测过。

## 13. Agent 模式切换模型：剩下的尾巴（2026-12-06）

**已做**（`a2f4008`，**只有 Windows 版装了**：构建 12-06 13:24、安装 13:26，`data/app.so` SHA256 与构建产物一致；手机 APK 仍是 12-05 21:43 的 `ea96f01`，**不含这批**）：
- 桥接 `apply_dsh_session_model` 不再吞掉宿主返回的 HTTP 错误，会把 `error.code: message` 原样带回 App。`model` 为空时直接拒绝（宿主要求必须带 model，否则回 `400 model-required`）。超时从 6 秒改成 3 秒，只有连接失败才去试 3081。日志里会写 `[session/model]`。
- 桥接 `query_dsh_models` 用宿主 `/v1/models` 返回的 `providers` 数组给每个模型补上 `providerName`。
- App：手动选模型后 60 秒内不会被 `_adoptAgentStateFromSession` 用会话里的旧值覆盖（`markAgentModelPicked`）。快捷栏和 `/model` 面板的分组标题优先显示 `providerName`。

**还没解决**：
1. 会话选“自动”（`targetSessionId` 为空）时，App 只提示“下一条消息生效”，**不会发切换请求**。这是 12-06 桥接日志一直没有切换记录的原因。
2. ~~中继切换失败时回 HTTP 502~~ —— **2026-12-06 已改并部署**：`server.ts:7112` 改成 `200 + {success:false,error}`（5xx 会被 Cloudflare 换页）。App 侧本来就先判 `success`，能显示中文原因。生产 `F:\ai\flutter-app` 于 21:16 重启，`dist/server.cjs` 已确认含新分支。
3. 分组“混在一起”**不是代码问题**：`cordis.patch.yml` 的 `llm-pi-ai` 里只配了一个 provider `a`，15 个模型都挂在它下面，显示名也是 `a`。想按多个 API 分组，得在那里给每个 API 单独加 provider。
4. 还没实测：先选一个具体会话，再切到 `claude-opus-5.5`，看 App 的提示和桥接日志里的 `[session/model]`。

**2026-12-06 21:10 又改了三处（未提交、未打包）**：
- `settings_provider.dart` `reasoningEffortsFor`：模型在目录里但没声明档位 → 返回空列表（不再兜底四档）；只有目录没拉到才用四档。
- `chat_input_bar.dart` / `agent_quick_bar.dart`：不支持调档的模型不发 `reasoningEffort`，UI 上档位 chip 变灰「不支持调档」；`/effort` 候选动态生成。
- 另外修了 `test/` 之外的四条定时任务发现（缓存排序 try、扫描计数、空 serverId 守卫、切歌失败清音源、切会话隔离），详见 `记忆/交接.md` 21:10 那节。

## 14. 四条「先记着、等讨论」的方向（用户 2026-12-11 出门前交代）

> 用户原话：「可以考虑重新设计 windows 的 ui，对话好像还不是模组吧，或者说有没有必要做？
> 重绘需要等等讨论一下，聊天预加载部分而不是全加载，以及目前的切会话跳对话，卡顿可能也是这个，
> 可以先记一下这个。」
>
> **都还没讨论定，别照着做。** 尤其第 1 和第 3 条是"要不要做"还没答案的问题。

### 14.1 Windows 端的 UI 要不要重做

**要什么**：不确定 —— 用户在问"有没有必要"。Windows 版现在基本是 Android 界面的放大版。

**为什么提**：双端共用一套布局，在手机上是合适的密度，在 1920 宽的桌面上会显得又空又长。

**现状定位**：没有单独的 Windows 布局，`lib/screens/` 下所有页面双端共用；只有 `windows/` 下的 runner 是桌面专属。

**怎么做 / 注意事项**：
- 先想清楚"重做"是**换视觉**（配色、间距、圆角）还是**换布局**（比如桌面上聊天列表和对话左右分栏）。这两件事工作量差一个量级。
- ⚠️ 别为了桌面改一套、手机又坏掉。要么用断点分叉（`LayoutBuilder` 判宽），要么只动"宽屏才生效"的部分。

### 14.2 对话还没做成模块

**要什么**：用户问「对话好像还不是模组吧，或者说有没有必要做」。

**现状定位**（2026-12-11 查过）：
- `lib/modules/` 下**只有 `module_registry.dart` 一个文件**（4.3 KB）—— 模块化只开了个头。
- 对话实际散在：`providers/chat_provider.dart`、`screens/chat_screen.dart`、`widgets/message_bubble.dart`（73 KB）、`widgets/chat_input_bar.dart`（**99 KB，全仓最大的 widget**）、`widgets/agent_quick_bar.dart`（28 KB）、`widgets/reasoning_view.dart`。
- 对比：音乐已经有自己的一套（`screens/music_screen.dart` + `providers/music_player_provider.dart` + `services/music_*`），边界清楚。

**怎么做 / 注意事项**：
- 先回答「有必要吗」。对话是 App 的主功能，拆模块的收益主要是"改对话不会碰到音乐"——而那件事现在已经靠目录分开了（`screens/` vs `services/music_*`）。
- 真要拆，`chat_input_bar.dart` 99 KB 是第一个该劈的：它现在同时管输入框、附件、语音、快捷栏、命令面板。

### 14.3 `RepaintBoundary` 重绘优化（等讨论）

**要什么**：豆包推送的文章里提到「用 `RepaintBoundary` 减少重绘」。用户说「重绘需要等等讨论一下」。

**为什么先别做**：**没有掉帧的实测数据**。乱加只会增加 widget 层级，看不出收益还可能让布局变复杂。

**怎么做**：
1. 先用 DevTools 的 Performance 页量三个场景：**消息流滚动**、**沉浸页拖动**、**滚动歌词跟唱**。
2. 只有量到明显掉帧（比如 < 50 fps）再动手，并且只给量到问题的那一层加。
3. 常见的高价值位置：消息列表的每一项、滚动歌词的外层、沉浸页的封面。

### 14.4 聊天预加载：应该只加载一部分，不是全部

**要什么**：切进一个会话时，**先只加载最近的一部分**，往下滚再补老的 —— 而不是一次把整段历史全读出来。

**为什么**：用户观察到「切会话跳对话、卡顿」，怀疑是这个引起的。这条**未验证**，但方向合理：
一次性构建几百条消息的 widget，加上每条都要解析 Markdown / 渲染图片，主线程扛不住。

**现状定位**：还没查具体加载路径（`ChatProvider` 里按会话取消息的那一段，2026-12-11 没定位到函数名）。

**怎么做 / 注意事项**：
- 先量：一个会话多少条消息、切一次耗时多久、掉多少帧。**没数字就别改。**
- ⚠️ 「跳对话」和「卡顿」可能是两个问题：前者是**滚动位置没守住**（之前修过一次"切会话不贴底"，见 `1840be9`），后者才是渲染量。**别把它们当成一个 bug 一起修。**
- 分页要和现有的增量同步（`seq` 游标）对齐，别搞出两套"按位置取"和"按 seq 取"的逻辑。

## 16. 音乐存储：现在是「DB 存索引 + 磁盘存本体」，上量前要补四件事（2026-12-14）

**用户 2026-12-14 问**：「音乐存储现在是什么方案，直接存 db 还是数据库存索引？要为以后大数据做打算。
服务器记一下，以后再优化。」—— 本轮**只记录，不动手**。

**现状（实测，不是设计意图）**：

| 东西 | 存在哪 | 现在多大 |
| :--- | :--- | :--- |
| 曲目元数据（id / title / artist / album / size / sha256 / ext / 时长） | SQLite `music_tracks`，一行一首 | 110 行 |
| 歌词 | 同一行的 `lyrics` 列（**文本在库里**） | 108 首 / 约 17.7 万字符 ≈ 0.17 MB |
| 音频本体 | `messages_data/music/<userId>/<uuid>.<ext>`（**不进库**） | 3.49 GB / 110 个文件 |
| 封面 | 同目录 `<uuid>.cover`，首次请求时从音频头抠一次（`cover_state` 记账） | 独立小文件 |
| 歌单 | `music_playlists.data`，**每用户一整份 JSON** | 1 行 / 几 KB |

结论：**不是 BLOB 进库**，方向是对的（DB 只放能查的字段，音频留在文件系统）。

**上量（几千 → 十万级）前该补的四件事，按收益排序**：

1. **列表接口现在是全量返回**（`SELECT ... WHERE user_id = ?` 无分页）。几千首时单次响应会到几 MB，
   手机端解析 + 建 110 个 `_TrackAvatar` 也是负担。要加**游标分页**（按 `created_at`，别用 offset —— 新歌随时插入会漂）。
2. **缺 `(user_id, created_at)` 索引**：现在靠全表扫。几十万行时列表和保留期清理都会变慢。
3. **歌单是一份 JSON 整读整写**（`prunePlaylistData` 也是整串解析再写回）。上千条目时要改成**按歌单一行**，
   否则每次删一首歌都要重写整份（`PUT` 已经有 512 KB 上限，撞上限就是硬失败）。
4. 真到十万级：音频/封面换对象存储，DB 只留元数据 + 路径。**换存储只影响「取文件路径」一处**，
   查询逻辑不用动 —— 这也是现在这套结构最大的好处，别为了「将来可能换」提前把音频塞进库里。

⚠️ 另外两条现状约束（改的时候别踩）：
- `cover_state` 是**双向**语义（`NULL` 没试过 / `ok` 有 / `none` 确认没有）。历史曲目靠 `NULL → hasCover=true`
  让客户端请求一次按需补；**不要把它改成「没有就是 false」**，否则 110 首老歌永远补不上封面。
- 音频文件名是**随机 uuid**，不含用户信息 —— 所以注销账号时不能按文件名删（`messages_media/` 同一条规矩）。

## 17. DSH 指令链路安全加固（2026-12-24 用户提出，待看代码，方案未定）

**用户让记的两点**：

1. **桥接插件会被本地其他端口访问并给 DSH 输入内容。** 插件 `dsh-app-bridge` 在 DSH 本地 web 服务上暴露
   `/v1/agent/prompt`、`/v1/agent/prompt/stream`、`/v1/sessions`、`/v1/agent/approve` 等能驱动/改动 DSH 的接口
   （实际暴露面、来源校验、Cookie/信任栅栏能挡谁，待读代码确认）；桥接脚本也会调这些入口。
   风险是**本机其他端口/进程**能访问这些入口并注入内容或下达指令。
2. **服务器被攻破会给 DSH 输入指令。** 桥接对中继下发的 WS 命令（`run_agent`、`create_session`、改名、归档、
   `dsh_fetch_history` 等）有执行能力；现在靠桥接 Token 配对，中继侧持有/能取得可用凭据
   （`harnessToken` 存在云端设置与中继内存里）。中继一旦失陷，攻击者可冒充手机向桥接下发指令，进而驱动 DSH。

**豆包给的方向（只记录，用户说具体怎么搞待看代码）**：

- 桥接与手机用**私人密钥**配对（例如手机持私钥对指令签名、桥接内置对应公钥验签；配对时交换公钥），
  **服务器不存具体密钥/服务端无法伪造签名**；中继只做转发。落地方式、密钥怎么配对/轮换/多设备、历史指令如何兼容都未定。

**下一步（先只读审计，不要动手改）**：读 `lxai_bridge.py` 的 WS 指令入口与本地 HTTP/回调入口、
`~/.dsh/user-plugins-group/plugins/dsh-app-bridge/lib/index.js` 的 `/v1/*` 路由与鉴权、`server.ts` 的 token 归属与下发路径、
App 端密钥存放/签名能力；核清「哪些入口能被谁访问、哪些命令能被中继伪造」后再出方案给用户拍板。

## 18. 切会话后聊天区空白与新建/切换会话渲染卡顿（2026-12-28，已改，待真机验）

**要什么**：
1. 在普通对话与 DSH 会话间切换后，聊天消息列表必须正常显示，不出现整片空白（只露壁纸）。
2. 点击侧边栏「＋」新建会话以及切换会话时不再明显卡顿。

**为什么**：用户 2026-12-28 实测在普通会话新建并来回切换普通/DSH 会话后，聊天区消息全部空白（强停重开才恢复）；并明确指出点击加号新建会话卡顿和切换会话卡顿也是渲染问题。

**现状定位**（2026-12-28 源码与 V60 真机复现）：
1. **空白问题已复现并定位根因**（`flutter_app/lib/screens/chat_screen.dart:1011–1017`、`1045–1054`）：
   - `ListView.builder` 的 `findChildIndexCallback` 直接返回 `chat.messages.indexWhere((m) => m.id == messageId)`。
   - 当跨会话切换时，旧会话的气泡 `ValueKey(msg.id)` 在新会话 `chat.messages` 里找不到，`indexWhere` 返回 **`-1`**，违反 `SliverMultiBoxAdaptorElement.performRebuild` 找不到时必须返回 **`null`** 的契约；且外层还有 `GlobalKey _lastUserMsgKey` 复用。
   - 真机复现（普通会话「新对话 3:40」切回 DSH 会话）后，logcat 持续输出 `Another exception was thrown: Instance of 'DiagnosticsProperty<void>'`，消息列表渲染中止并显示整片空白，本地 `messages_box` 数据完好。
2. **新建/切换卡顿**：除了消息区，还发现三处主线程重复开销：
   - `ChatScreen.build` 里直接调用 `_buildSessionDrawerList`，每次流式刷新 / 切会话都把全部会话分组排序并 new 出上百个 ListTile（Drawer 关闭时也会执行）；
   - `selectSession` 判空壳时用 `getMessagesForSession(...).isEmpty`，为了判空把整段消息重新 `fromMap` 解析一遍；切到 DSH 会话后 `refreshCurrentDshMirrorHistory` / `_mergeDshHistoryMessages` 还会反复重读同一个会话；
   - `createDshSessionInWorkspace` 要等 `refreshAgentCatalog()` 跑完（含网络往返）才插入并选中新会话。

**已做的改动（2026-12-28，未打包）**：
- `flutter_app/lib/screens/chat_screen.dart`：
  - 空白修法：`findChildIndexCallback` 找不到或不在渲染窗口时返回 `null`；`ListView.builder` 加 `key: ValueKey('chat_messages_<sessionId>')`，切会话不复用旧会话 child（含 `_lastUserMsgKey` 锚点）。
  - QQ 式渲染分页：进入会话只渲染最近 30 条；到顶后继续下拉并松手（桌面端点顶部提示）再加载 30 条，加载后按 `maxScrollExtent` 增量保持阅读位置。`ChatProvider._messages` 仍是完整列表，同步 / 搜索 / 重试等逻辑不受影响。
  - 抽屉内容用 `Builder` 推迟到打开时构建，并改 `ListView.builder` 懒构建。
- `flutter_app/lib/services/storage_service.dart`：`getMessagesForSession` 加 LRU 解析缓存（最多 4 个会话），写入 / 删除同步维护缓存；省掉切会话与同步回调对同一会话的重复解析。
- `flutter_app/lib/providers/chat_provider.dart`：`selectSession` 判空改用 `getMessageCountForSession`（不再解析整段消息）；`createDshSessionInWorkspace` 不等目录刷新，新会话立即插入并选中。
- 回归测试：`flutter test test/storage_message_cache_test.dart` 通过；`flutter analyze` 无新增 error；全量 `flutter test` 仅既有 `widget_layout_ids_test`（音乐小组件 XML）失败，与本次改动无关。

**待真机验**：
1. 普通会话 ↔ DSH 会话来回切换后聊天区不再空白。
2. 点击侧边栏「＋」新建会话、切换会话不再明显卡顿。
3. 长会话只渲染最近一页；到顶后下拉松手（或点击顶部提示）能加载更早一页，且阅读位置不跳。

## 记录格式（沿用即可）

每条至少写清四件事，否则下次还得重新摸一遍代码：

1. **要什么** —— 一句话说清最终效果；
2. **为什么** —— 用户的原话或实际痛点，避免下次凭感觉"优化"掉；
3. **现状定位** —— 文件 + 行号 + 关键函数名（**写行号时注明是哪天的代码**，
   行号会随改动漂移，函数名才是稳的）；
4. **怎么做 / 注意事项** —— 尤其是"别顺手把 X 也改了"这类边界。

## 备注

- 纯 App 端（Dart）的改动：`flutter analyze` 过一遍即可；
  要看到效果**需要重新打 App 包**（Windows / Android），网页端与此无关。
- App 打包流程见根 `README.md` §四；Windows 安装器见独立仓库 `lxai-setup-flutter`。
