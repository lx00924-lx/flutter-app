# LxAI 语音唤醒与 DSH 连续语音架构

> 状态：设计稿，尚未进入实现阶段
>
> 日期：2026-11-28
>
> 范围：手机端常驻语音唤醒、当前可交付的降级链路，以及以后升级到连续音频和模型自主插话的接口边界。
>
> 本文只记录已经核对过的事实和可执行的设计。Flutter 代码、依赖、Android 配置和桥接协议在设计获批前不改。

## 1. 结论

目标形态是：麦克风持续提供音频，低功耗音频层负责分段或筛选，DSH 保持长期会话，模型自己判断要不要回应；需要说话时走流式 TTS，用户随时可以打断。这要求 DSH 同时具备持续音频输入、流式识别或音频模型输入、模型自主创建下一轮、输出流式播放和原子化打断。当前核对的 DSH 接口没有形成这条链路。

当前能落地的形态是降级版：手机本地常驻一个低功耗 sentinel，只有识别到唤醒词才开始收完整句子；句子结束后做一次批量 ASR，把文字通过桥接的 `followup` 发给 DSH，再把 DSH 的文字结果交给手机 TTS。没有唤醒词的环境声音不上传，也不唤醒 DSH。

这两个形态之间用统一的事件接口连接：

```text
AudioSource
  -> LocalGate (VAD / KWS / ring buffer)
  -> Utterance
  -> SpeechRecognizer
  -> DshTurnSink
  -> SpeechOutput
```

以后替换其中一层时，手机端上层仍然只处理 `WakeEvent`、`Utterance`、`Transcript`、`AgentTurn` 和 `AudioOutput`，不用把音乐、MediaSession、悬浮窗、Home Assistant 或手环设备绑进语音实现。Home Assistant 命令应注册到独立的命令模块，语音只是其中一种输入设备。

## 2. 已核对的 DSH 边界

### Agent 可以被程序唤醒，但不是连续监听模型

当前 AgentLoop 的公开方法是 `followup`、`steer`、`inject`、`cancel` 和 `whenIdle`，见 `{DSH}/node_modules/@deepseek-ai/dsh-agent-loop/lib/types/agent.d.ts:40-55`。

实现中的语义是：

- `followup()` 把消息放进 `next-turn` 队列并唤醒 driver（`lib/index.js:806-808`）。
- `steer()` 把消息放进 `next-step` 队列并唤醒 driver（`lib/index.js:809-811`）。
- `inject()` 只把消息放进 `next-step`，不唤醒 idle Agent（`lib/index.js:812-814`）。
- Agent 进入 idle 后仍然是同一个对象，但 `status === idle` 只说明当前没有活动 turn；没有证据表明模型权重仍驻留在内存或显存中。
- driver 每次被唤醒后运行离散 turn/step，模型请求通过 `llm.stream(request)` 执行，完成后回到 idle（`lib/index.js:854-900`、`1068-1091`）。

因此，当前可用的桥接动作是“收到一段已经完成的文字后唤醒下一轮”，不是“把音频持续喂给已经一直运行的模型”。`inject()` 也不能拿来实现主动插话，因为它不会唤醒 idle Agent。

DSH 的程序化入口、已有的 `/v1/agent/prompt[/stream]` 和桥接边界另有记录，见 [`docs/research/dsh-programmatic-access.md`](research/dsh-programmatic-access.md:38)。

### DSH 当前语音服务是完整录音转写

语音服务的输入是完整的 `Uint8Array` WAV 和语言字段，输出是最终文本和耗时信息，见 `{DSH}/node_modules/@deepseek-ai/dsh-experimental-speech-to-text/lib/types/types.d.ts:96-117`。

官方中文说明明确写着“仅支持完整录音转写”，没有流式识别或语音合成方法，见同包 `README.zh.md:66-70`。语音输入 Bundle 的浏览器流程也是点击麦克风、录音、点击停止、插入转写文字；录音不进入 AgentLoop，见 `dsh-experimental-voice-input-bundle/README.zh.md:12-28,54-65`。它不会给手机提供一个持续占用麦克风的后台会话，也不会修改 AgentLoop。

### 当前 App 也是批量录音链路

现有 App 的 `AudioRecorderService` 在 [`flutter_app/lib/services/audio_recorder_service.dart`](../flutter_app/lib/services/audio_recorder_service.dart:50) 中把录音写成临时 `.m4a` 文件，停止后读成 base64 并删除临时文件（:60-67、:106-146）。它没有音频流、PCM tap 或持续幅度流。现有聊天入口在 [`flutter_app/lib/providers/chat_provider.dart`](../flutter_app/lib/providers/chat_provider.dart:1843) 调用批量转写，并在 :1850 附近拦截空结果。

现有 [`flutter_app/lib/services/asr_service.dart`](../flutter_app/lib/services/asr_service.dart:12) 将完整 base64 解码后作为 multipart 文件发送到 HTTP 转写端点（:23-60），不是 WebSocket 流式 ASR。语音因此仍然是“录完 → 上传 → 等最终文字 → 发消息”。

### 当前 Android 常驻服务还不是麦克风服务

现有 Manifest 只声明了通用前台服务、data sync 和 special use 权限（[`flutter_app/android/app/src/main/AndroidManifest.xml`](../flutter_app/android/app/src/main/AndroidManifest.xml:12-18)），服务声明也只有 `android:foregroundServiceType="specialUse"`（:74-83）。

现有 [`LxForegroundService.kt`](../flutter_app/android/app/src/main/kotlin/com/lx/app/LxForegroundService.kt:19) 的职责是保住 FlutterEngine、中继轮询和 WebSocket，并取得 CPU/Wi-Fi 锁（:80-126）；没有创建或管理麦克风采集。

要让 Android 在 App 不在前台时持续使用麦克风，第一阶段必须补齐 Android 版本对应的麦克风前台服务权限和 `microphone` 服务类型，并把服务声明、运行时启动时机、通知和用户可关闭状态一起核对。这个阶段只解决“系统允许采集并且用户知道正在采集”，不宣称已经有唤醒能力。

## 3. 三个延迟层级

这里的“层级”指从声音发生到 LxAI 做出动作的路径。每层都明确省略什么，方便以后替换，而不是把降级实现伪装成目标形态。

### Tier 1：本地唤醒判断，约几十到几百毫秒

路径：

```text
持续音频 -> 本地 VAD/KWS -> WakeEvent
```

此层只回答“要不要进入下一步”，不回答用户说了什么。没有唤醒词时，sentinel 只保留极短的本地 ring buffer，随后丢弃；不上传、不访问 DSH、不调用 ASR、不播放声音。

这一层明确跳过：

- DSH 模型请求；
- 完整句子 ASR；
- 服务器和桥接网络往返；
- 模型决定是否回应；
- TTS。

它是低功耗常驻层，必须能够单独运行。即使 DSH、网络或中继都关闭，唤醒判断也不应把 CPU 持续打满。

### Tier 2：当前可交付的语音命令，至少包含一次句尾等待和批量识别

路径：

```text
本地唤醒 -> 录完整句子 -> 批量 ASR -> bridge followup -> DSH 回答 -> 手机 TTS
```

用户说出唤醒词后，sentinel 切换到命令录音；用 VAD 判断句尾，或由用户用短按/超时结束录音。完整音频交给一个批量 ASR，得到文字后通过桥接发给 DSH。DSH 返回正文后，手机 TTS 播放。

这一层明确跳过：

- 持续音频进入 DSH；
- 流式 ASR 的中间结果；
- 模型在没有用户命令时自主发起 turn；
- 流式 TTS 和真正的全双工 barge-in。

这就是当前硬件和 DSH 能支持的主降级方案。它的延迟主要由“等句尾、批量识别、网络往返、模型生成”叠加，不应把它宣传成全双工。

本层可以先复用现有文本桥接接口：App 只需要把最终 transcript 当作普通用户消息交给 DSH；桥接侧仍然使用现有 `followup` 语义。以后把 `SpeechRecognizer` 换成流式实现时，上层不必改成直接操纵 AgentLoop。

### Tier 3：连续音频与模型自主插话，目标形态

路径：

```text
连续音频 -> 流式 VAD/分段 -> 流式 ASR 或音频模型输入
          -> 长生命周期 DSH/model session
          -> 模型决定保持安静、回答或主动插话
          -> 流式 TTS -> 可被新音频原子打断
```

这一层明确跳过：

- “必须等完整录音结束”这一批处理边界；
- “先在 App 得到最终文字、再调用 followup”这一中间跳转；
- 固定唤醒词作为唯一入口；模型可以结合持续上下文决定是否回应；
- 先生成完整文本再一次性播放的输出方式。

Tier 3 需要新增或改造 DSH 能力，至少包括：

1. 可取消的持续音频输入帧接口；
2. 流式 ASR，或能够接收音频帧的模型适配器；
3. 明确的长会话 keep-warm 策略，不能把 idle 等同于模型驻留；
4. 模型自主创建下一轮的调度入口；
5. 文本/音频输出与 barge-in 的原子状态机；
6. 上下文和工具结果的持续裁剪策略，避免长时间运行的 Agent 无限增长。

当前 DSH 考古没有找到上述完整接口，所以 Tier 3 是升级目标，不是当前实现承诺。

## 4. sentinel 的三种决定

sentinel 不负责回答问题，只做状态转换。它的判断规则如下：

| 状态 | 触发条件 | 动作 | 对 DSH 的影响 |
| :--- | :--- | :--- | :--- |
| 保持安静 | 没有人声，或只有环境噪声 | 继续低功耗监听，丢弃过期 ring buffer | 不唤醒、不上传 |
| 本地静默记录 | 检测到人声，但没有完整唤醒词 | 临时保留当前短句用于本地判断；超时、静音或容量到达后丢弃 | 不唤醒、不上传、不进入记忆 |
| 唤醒 DSH | 唤醒词通过 KWS，或未来模型判断该段音频需要回应 | 进入命令录音，句尾后交给 ASR；得到 transcript 后调用 bridge `followup` | 只在完整命令形成后唤醒一轮 |

“本地静默记录”不是把环境录音永久保存，也不是偷偷把未唤醒内容送给模型。它只为 KWS/VAD 的短时判定提供缓冲；默认不写持久文件、不进消息、不进记忆库。若用户以后明确打开“环境上下文”功能，仍应单独设计授权、保留期限和存储位置，不能借用语音唤醒的默认权限。

在 Tier 2，唤醒词通过后要立刻给用户一个本地反馈（短提示音、振动或屏幕状态），让用户知道后面的句子会被收音。没有收到唤醒事件就不能启动 DSH 录音和网络请求。

## 5. 唤醒词决定

工程默认词暂定为 **“LxAI”**，配置层保存的是可替换的 `wakePhrase`，不把它写死在 KWS 引擎或 Home Assistant 命令里。

选择产品名作为默认值有两个原因：它不依赖用户尚未最终确定的角色称呼，也能让以后换成手环、蓝牙音箱或其他麦克风设备时保持同一个入口。实现时必须做一次真实中文口音和环境噪声测试；如果“LxAI”的读法在目标 KWS 引擎上误报或漏报，优先在配置层换成一个专用、低碰撞的短语，不能为了保留名字而接受高误唤醒率。

在工程词最终通过测试前，不把“小咪”或其他日常称呼当默认唤醒词。小咪是用户的猫名；把个人或宠物称呼当默认词前，必须先做真实环境的误唤醒测试。这是工程上的冲突控制，不改变猫的名字。

## 6. 许可和分发边界

代码/引擎许可与模型权重许可分开记录。不能因为一个 Node 包是 MIT 或 Apache-2.0，就把它携带的 ONNX 权重也标成同一个许可证。

| 组件 | 类型 | 当前证据 | 分发结论 |
| :--- | :--- | :--- | :--- |
| DSH speech-to-text API | DSH 代码/接口 | 本地语音包归档标为 MIT；已核对的本地归档版本是 0.2.0-rc.2，不是目标记录中的 0.2.1-rc.2 | 目标版本必须重新核对包内许可证后才能写入发布清单 |
| `sherpa-onnx-node` / Windows runtime | 推理引擎代码和原生包 | 本地归档为 1.13.8，Apache-2.0；上游 sherpa-onnx 也是 Apache-2.0 | 可作为 Apache-2.0 第三方组件分发，但要随包保留声明和许可证 |
| SenseVoice 原始官方权重 | 模型权重 | FunASR Model Open Source License v1.1 要求来源/作者署名并保留模型名称；维护者公开答复把原始官方权重解释为可商用但带署名要求 | 需保留来源、作者和模型名；不能把权重改标为 Apache-2.0 |
| 固定 SenseVoice INT8/FP32 ONNX、`tokens.txt` | 转换/发布后的模型文件 | DSH 的 `runtime/assets.json` 固定了 revision、大小、SHA-256 和下载地址；对应模型仓库的许可证只有指向 FunASR 的短文本，未提供这组转换文件的完整固定许可链 | **商业再分发未确认**。在确认前列为不可直接随 LxAI 发布的候选资源 |
| 固定 `silero_vad.onnx` | 模型权重 | Silero 上游项目声明 MIT，但 DSH 清单指向的 Hugging Face 镜像没有模型卡，精确文件没有随包提供许可副本 | **精确文件许可未确认**。不能只凭上游项目许可证完成商业分发判断 |
| 未来 KWS 引擎和权重 | 代码/模型 | 尚未选型，也未完成许可证和权重来源核对 | 在选型和许可审查前不加入依赖、不打进 App |

当前本机核查还发现：DSH 本地包和模型缓存没有找到 SenseVoice、FunASR、Silero 或 sherpa 的完整专门许可副本；仓库的 `NOTICE` 与 [`flutter_app/assets/legal/NOTICE.txt`](../flutter_app/assets/legal/NOTICE.txt) 也没有这些条目。以后若选择随 App 分发模型，必须同时补齐第三方声明、许可证副本、固定文件哈希和来源 revision，并把引擎与权重分别列出。

## 7. 哪些可以交付，哪些必须替换，哪些未知

### 可以先交付的部分

- 当前 App 的“按住/点击录完整语音、批量 ASR、把文字发给 DSH”链路；其现状和限制见 [`flutter_app/lib/services/audio_recorder_service.dart`](../flutter_app/lib/services/audio_recorder_service.dart:50) 与 [`flutter_app/lib/services/asr_service.dart`](../flutter_app/lib/services/asr_service.dart:12)。
- 桥接把最终文字交给 DSH 的 `followup` 路径；这与当前 AgentLoop 的公开语义一致。
- 手机上的系统 TTS 作为 Tier 2 的输出端。TTS 不由 DSH 语音包提供，不能把 DSH 的“无语音合成方法”误认为手机没有 TTS 能力。
- 本地 VAD/KWS、录音、ASR、桥接、TTS 之间的接口和状态机设计；这些接口先不绑定具体新包。

### 为常驻麦克风必须替换或新增的部分

- Android Manifest 的麦克风前台服务权限与 `microphone` 类型声明；当前只有 `specialUse`，不能直接宣称支持后台麦克风。
- 前台服务的麦克风生命周期、通知文案、用户开关、启动/停止错误提示和 Android 版本限制。
- `AudioRecorderService` 的文件录音实现：常驻监听需要音频流或 PCM tap，不能每次创建一个 `.m4a` 再等停止。
- 批量 ASR 入口的抽象：当前 HTTP multipart 只适合 Tier 2，要能替换成设备本地或流式实现。
- 语音状态机：必须支持“监听、已唤醒、录命令、识别、发送、播放、被打断、失败回收”，不能把常驻监听塞进现有的一次录音按钮状态。

### 仍未知或必须实测的部分

- 选定 KWS 引擎的 Android 端耗电、误唤醒率、漏唤醒率、中文口音表现和许可证。
- “LxAI”默认读法在真实环境中的可识别性；需要安静、风扇、音乐、户外和多人说话几组测试。
- Android 11/12 以及不同 ROM 对麦克风前台服务、开机启动、电池优化和划掉任务后的实际行为。
- SenseVoice 固定 ONNX 转换文件和 Silero 镜像权重能否作为商业软件随包再分发。
- DSH 未来的流式音频输入、音频模型适配、模型 keep-warm、主动 turn 和 barge-in 接口。
- 云端/本地 TTS 的延迟、播放期间继续监听的回声消除，以及用户说话时停止播放的边界。
- 手机把音频通过手环或蓝牙音箱采集/播放时，蓝牙 profile、路由切换和延迟。

## 8. 分阶段实施计划

### 阶段 0：设计和许可冻结

完成本文评审；确定 KWS 候选、模型权重来源、默认唤醒词测试方案和第三方声明清单。没有通过许可核对的引擎或权重不进 `pubspec.yaml`，也不进 APK。

### 阶段 1：先修麦克风前台服务基础

只改 Android 麦克风前台服务所需的权限、服务类型和生命周期，暂不接 DSH、KWS 或 Home Assistant。验证点：

1. 用户明确授予麦克风权限后，服务能在前台启动；
2. App 进入后台后服务仍按系统规则运行；
3. 通知明确显示正在使用麦克风，并能停止；
4. 权限拒绝、后台启动受限、服务启动失败都有可见错误；
5. 不影响现有中继常驻服务和普通录音按钮。

这是实现的第一步，因为没有合法、可见、可停止的麦克风服务，后面的常驻监听都只是桌面测试。

### 阶段 2：本地 sentinel，不接模型

先实现 `AudioSource -> VAD/KWS -> WakeEvent`，用本地日志、振动或提示音验证功耗和误触发。此阶段不上传音频、不调用 DSH，也不引入未审查的 KWS 权重。

如果只用 VAD 做原型，能证明“有人说话时检测到声音”，不能证明“识别到了唤醒词”；两者的验收必须分开。

### 阶段 3：唤醒后完整录音和批量 ASR

接入句尾检测和一次完整录音，先使用已批准的 ASR 路径。保留现有批量 HTTP ASR 作为 Tier 2 适配器；若要用 DSH SenseVoice，必须先解决固定 ONNX 和 Silero 权重的许可证确认。

阶段 3 可以先用本地日志或调试提示确认录音和识别结果，但这还不是完整的语音唤醒闭环。**最早能够在手机上听到“唤醒词 → 说命令 → DSH 回答”的阶段是阶段 4；阶段 3 只能证明录音和识别结果。**

### 阶段 4：接入桥接、DSH 和手机 TTS

把 `Transcript` 作为普通文字 turn 发给桥接，桥接调用 DSH `followup`，拿到最终正文后交给手机系统 TTS。先不做全双工，先把一轮完整闭环跑通。

这是最早能在手机上听到“唤醒词 → 说命令 → DSH 回答”的可验收版本。验收至少做两次重复测试，并分别覆盖：无唤醒词不发请求、唤醒后空句被拦下、DSH 离线有提示、TTS 播放可停止。

### 阶段 5：体验和可靠性

补齐音频回声、播放时监听策略、用户打断、网络重试、DSH busy、进程被系统回收、低电量和蓝牙路由变化。所有失败都必须落到明确状态，不能出现“没有声音但显示成功”。

这一阶段仍然是 Tier 2，不应把增加重试或降低等待时间称成流式全双工。

### 阶段 6：为 Tier 3 扩展 DSH

在 DSH 侧定义真正的 `AudioFrame`/stream session 接口：音频帧可取消、识别中间结果可选、模型能在持续会话中产生主动 turn，输出端能接受 barge-in。再把手机的 `SpeechRecognizer`、`DshTurnSink` 和 `SpeechOutput` 逐层替换为流式实现。

升级顺序应保持可回退：先让新流式通道和现有 Tier 2 并存，用同一个上层事件接口切换；确认模型、网络和硬件都能承受后，才把持续流作为默认路径。

## 9. 验收判据和升级接口

每一阶段都要能回答“哪一步没有发生”：

- 没有唤醒词：没有 ASR 请求、没有桥接请求、没有 DSH 新 turn；
- 有唤醒词但没有有效语音：本地结束并提示，不发送空 prompt；
- ASR 失败：停在识别失败状态，不能伪造一条用户消息；
- DSH 不在线：明确提示 DSH/桥接不可用，保留本地失败原因；
- TTS 失败：文字回答仍可见，同时显示或记录播报失败；
- 用户播放中说话：Tier 2 先按明确规则停止或忽略，Tier 3 才允许模型参与判断；
- 任何未唤醒的环境声音：不进消息、不进记忆、不上传。

推荐保持下面的稳定接口形状：

```text
abstract class LocalGate {
  Stream<WakeEvent> get wakeEvents;
}

abstract class SpeechRecognizer {
  Future<Transcript> recognize(Utterance utterance);
}

abstract class DshTurnSink {
  Future<AgentTurn> submit(Transcript transcript);
}

abstract class SpeechOutput {
  Future<void> speak(AgentTurn turn);
  Future<void> stop();
}
```

Tier 2 的实现可以是“本地 KWS + 文件录音 + HTTP ASR + `followup` + 手机 TTS”；Tier 3 可以替换为“流式音频 + 流式识别/音频模型 + 长会话 DSH + 流式 TTS”。上层不依赖具体 KWS、SenseVoice、Home Assistant 或某个蓝牙设备。

## 10. 当前明确不做的事

- 不把现有 DSH `idle` 当成模型一直驻留；
- 不把 `inject()` 当成主动唤醒接口；
- 不把浏览器语音 Bundle 当成手机后台麦克风方案；
- 不在许可未确认前把 SenseVoice 转换权重或 Silero 镜像权重打进 LxAI；
- 不在本设计批准前修改 Flutter 代码、依赖、Manifest 或前台服务；
- 不把一次录音转写链路包装成全双工语音；
- 不把语音唤醒实现和音乐播放、MediaSession、悬浮窗歌词、定位、Home Assistant 命令耦合。
