package com.lx.app

import android.app.Notification
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.NotificationCompat
import io.flutter.plugin.common.MethodChannel

/**
 * 音乐通知栏的**状态中转站**（纯数据 + 一条通往 Dart 的通道）。
 *
 * 为什么要有它：
 * 音频解码播放仍然在 Dart 侧（`just_audio`），原生这边只负责「通知栏长什么样」和
 * 「按钮按了要告诉谁」。两边的唯一联系就是这个对象 —— Dart 把状态推进来
 * （[applyState]），原生把按钮事件推回去（[sendCommand]）。
 *
 * ⚠️ 不要在这里放播放器逻辑。方案 B（用户 2026-11-29 拍板）就是
 * 「原生只管界面和事件，播放只有一个真相源，在 Dart 的 MusicPlayerProvider 里」。
 * 一旦原生也开始持有播放状态，就会出现「通知栏显示在放、实际没声音」这种双真相。
 *
 * （2026-12-08 补：以上是 engine=dart 时的分工。engine=native 时真相在服务里，
 * 服务经 [pushSnapshot] 把状态推给 Dart，Dart 只读不回写。）
 */
object MusicNotificationBridge {

    private const val TAG = "MusicNotificationBridge"

    /** Dart 侧的方法名（原生 → Dart）。 */
    const val METHOD_COMMAND = "onMusicCommand"

    /**
     * 通知栏按钮回传的命令值。
     *
     * ⚠️ `play` / `pause` 与 `toggle` **刻意分开**：耳机线控的播放暂停键、
     * 通知栏那颗键都是"切换"语义，但系统媒体会话（蓝牙、车机、手表）会明确
     * 发 onPlay / onPause。全用 toggle 的话，蓝牙那边连发两次 play 就会变成
     * "放一下又停"。所以明确的指令走明确的值。
     */
    const val CMD_TOGGLE = "toggle"
    const val CMD_PLAY = "play"
    const val CMD_PAUSE = "pause"
    const val CMD_NEXT = "next"
    const val CMD_PREV = "previous"
    const val CMD_STOP = "stop"
    const val CMD_SEEK = "seek"

    /** 通知栏「词」按钮：切换桌面歌词浮窗（不是让通知栏显示歌词）。 */
    const val CMD_LYRICS = "lyrics"

    /** 桌面小组件的「循环」按钮：在 全部循环 / 单曲循环 / 不循环 之间轮换。 */
    const val CMD_REPEAT = "repeat"

    /** 桌面小组件的「随机」按钮：开关随机播放。 */
    const val CMD_SHUFFLE = "shuffle"

    /** 当前订阅的 MethodChannel。App 重启后会被换成新的实例。 */
    @Volatile
    var channel: MethodChannel? = null

    /** 是否有歌（决定通知要不要显示、以及显示什么）。 */
    @Volatile
    var hasTrack: Boolean = false

    @Volatile
    var title: String = ""

    @Volatile
    var artist: String = ""

    @Volatile
    var isPlaying: Boolean = false

    @Volatile
    var durationMs: Long = 0L

    @Volatile
    var positionMs: Long = 0L

    /**
     * 专辑封面（编码后的图片字节）。空 = 没有封面，通知栏只显示图标。
     *
     * 为什么不在这里解码：`NotificationCompat.Builder.setLargeIcon(Bitmap)`
     * 要的是 Bitmap，解码会占用原生线程；这里只当中转站（见类注释
     * 「纯数据」），解码交给 [MusicPlaybackService] 的绘制时机做。
     *
     * ⚠️ 别把整张原图塞进来 —— 封面只需要缩略图级别，几十 KB 足够。
     * Dart 侧已经把图压到 ≤ 512px 再传（见 music_notification_service.dart）。
     */
    @Volatile
    var artwork: ByteArray? = null

    /**
     * 歌词开关对应的两行文本（当前句 / 下一句）。
     *
     * 用户 2026-11-30 要的「通知栏没有歌词开关按钮」。开着的时候
     * 这两行进通知栏的 `BigTextStyle`（或副标题区），关着就是空串。
     */
    @Volatile
    var lyricLine: String = ""

    @Volatile
    var lyricNext: String = ""

    /** 2026-12-19：原生算出的当前歌词行下标（-1 = 还没到第一句 / 没词），随快照给 Dart。 */
    @Volatile
    var lyricIndex: Int = -1

    /** 桌面歌词当前是否开着 —— 只用来决定「词」按钮画成开还是关。 */
    @Volatile
    var lyricsOn: Boolean = false

    /**
     * 锁屏上的显示级别。
     *
     * 这正是当初选「自己写 MediaSessionCompat」而不是 `audio_service` 的理由：
     * 后者在 `AudioService.java:670` 里把 VISIBILITY_PUBLIC 写死了，App 里改不了；
     * 我们这里一个字段就能切（设置页给了开关）。
     */
    @Volatile
    var lockScreenVisibility: Int = NotificationCompat.VISIBILITY_PUBLIC

    /** 把状态从 Dart 带进来的快照。 */
    fun applyState(
        hasTrack: Boolean,
        title: String,
        artist: String,
        isPlaying: Boolean,
        durationMs: Long,
        positionMs: Long,
        artwork: ByteArray? = null,
        lyricLine: String = "",
        lyricNext: String = "",
        lyricsOn: Boolean = false,
    ) {
        this.hasTrack = hasTrack
        this.title = title
        this.artist = artist
        this.isPlaying = isPlaying
        this.durationMs = durationMs
        this.positionMs = positionMs
        this.artwork = artwork
        this.lyricLine = lyricLine
        this.lyricNext = lyricNext
        this.lyricsOn = lyricsOn
    }

    /// 只更新歌词两行（不动其它状态）。
    ///
    /// 和 [applyState] 分开的原因：`updateState` 在 Dart 侧有指纹判定，
    /// 同一首歌里唱到下一句时 title / isPlaying 都没变，那条路根本不会触发。
    fun applyLyricsOn(on: Boolean) {
        this.lyricsOn = on
    }

    fun applyLyric(line: String, next: String) {
        this.lyricLine = line
        this.lyricNext = next
    }

    /** 读 owner 用的 Context（服务 / 广播 / MainActivity 谁先起谁设）。 */
    @Volatile
    var appContext: Context? = null

    /**
     * 按钮事件的唯一分流点。**只看 owner，不看 isPlaying**：
     * 原生暂停后 isPlaying=false，若据此转给不在的 Dart，就是「再点播放没反应」。
     */
    fun sendCommand(command: String, arg: Any? = null) {
        val ctx = appContext
        if (ctx != null && NativePlaybackStore.owner(ctx) == PlaybackOwner.NATIVE) {
            MusicPlaybackService.nativeCommand(ctx, command, arg)
            return
        }
        val ch = channel
        if (ch == null) {
            Log.w(TAG, "命令 $command 无人接收：MethodChannel 尚未就绪")
            // ⚠️ 常态兜底，不要删（2026-12-08 立，③-B 改写说明）：引擎和 App 都不在时，把命令交给 App。
            // 进入条件是 owner != NATIVE && channel == null —— owner=NATIVE 时上面 nativeCommand 已 return，
            // 所以这里不是给 next/prev 用的临时补丁；覆盖的是「owner 已是 DART/NONE、但 Dart 进程也没了」
            // （刚被杀、owner 还没落盘），此时拉起 App 是对的。原注释「③ 队列搬完后删」已作废。
            // 刻意写成「除 STOP 外一律」，小组件以后加按钮不用回来改这行。
            // 必须 post 到主线程：调用方（MediaSession.Callback / MusicControlReceiver / 媒体键）
            // 不保证在主线程，而 startActivity 需要主线程。
            if (command != CMD_STOP && ctx != null) {
                Handler(Looper.getMainLooper()).post { MusicPlaybackService.launchAppForPlay(ctx) }
            }
            return
        }
        val payload: Any? = if (arg == null) command else mapOf("command" to command, "arg" to arg)
        Handler(Looper.getMainLooper()).post {
            try {
                ch.invokeMethod(METHOD_COMMAND, payload)
            } catch (e: Exception) {
                Log.w(TAG, "回传命令 $command 失败: ${e.localizedMessage}")
            }
        }
    }

    /**
     * 只给 Dart 不走 owner 分流（2026-12-10）：「词」按钮只有 Dart 能画浮窗，owner=NATIVE 时也得交给它。
     * 返回 false = Dart 不在，调用方自己兜底。
     */
    fun sendToDart(command: String): Boolean {
        val ch = channel ?: return false
        Handler(Looper.getMainLooper()).post {
            try {
                ch.invokeMethod(METHOD_COMMAND, command)
            } catch (e: Exception) {
                Log.w(TAG, "回传命令 $command 失败: ${e.localizedMessage}")
            }
        }
        return true
    }

    /** 原生 → Dart 的状态快照方法名（不是 CMD_*，不参与 music_command_test 的交叉核对）。 */
    const val METHOD_SNAPSHOT = "onStateSnapshot"

    /** 原生 → Dart 的播放错误（B 方案纵向切片：云歌换票失败等，必须让界面看得见）。 */
    const val METHOD_ENGINE_ERROR = "onEngineError"

    /**
     * ① 反向通道：服务持有的状态推给 Dart。
     * channel 为空（引擎不在）**静默 return** —— saveTick 每秒调一次，记日志会刷屏；
     * 强停续播靠 SP 落盘，不靠这条。post 到主线程：调用方不保证在主线程。
     */
    fun pushSnapshot(snapshot: Map<String, Any?>) {
        val ch = channel ?: return
        Handler(Looper.getMainLooper()).post {
            try {
                ch.invokeMethod(METHOD_SNAPSHOT, snapshot)
            } catch (e: Exception) {
                Log.w(TAG, "推送状态快照失败: ${e.localizedMessage}")
            }
        }
    }

    /**
     * 原生引擎的明确失败（不是静默丢事件）：Dart 收到就设 _error 并提示。
     *
     * 2026-12-19：带上报错时那一首的 trackId（Dart 的 track.id）。异步换票失败可能晚到，
     * Dart 只在它仍是当前曲目时才显示；空串 = 老格式（Dart 仍按原样显示）。
     */
    fun sendEngineError(message: String, trackId: String = "") {
        val ch = channel ?: return
        val payload = mapOf("message" to message, "trackId" to trackId)
        Handler(Looper.getMainLooper()).post {
            try {
                ch.invokeMethod(METHOD_ENGINE_ERROR, payload)
            } catch (e: Exception) {
                Log.w(TAG, "推送引擎错误失败: ${e.localizedMessage}")
            }
        }
    }

    /** 通知栏还在的话，让它按最新状态重画一次。 */
    fun refreshNotification(context: Context) {
        MusicPlaybackService.refresh(context)
    }

    fun clear() {
        hasTrack = false
        title = ""
        artist = ""
        isPlaying = false
        durationMs = 0L
        positionMs = 0L
        artwork = null
        lyricLine = ""
        lyricNext = ""
        lyricIndex = -1
        lyricsOn = false
    }
}
