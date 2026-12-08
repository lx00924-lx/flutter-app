package com.lx.app

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import java.io.File

/**
 * 谁在出声。分流只看它，**不看 isPlaying**：
 * 原生暂停后 isPlaying=false，若据此把命令转给不在的 Dart，
 * 现象就是「暂停有效、再点播放没反应」。
 */
enum class PlaybackOwner { NONE, DART, NATIVE }

/**
 * 原生侧的持久状态（进程被杀后仍要读得到）。
 *
 * - owner：engine=dart 时 Dart 调进来（isSupported / savePosition / setEngineMode 除外）就设回 DART；
 *   原生接手时设 NATIVE。engine=native 时 Dart 调进来不再交棒（2026-12-08 修正）。
 * - engineMode：用户选的播放引擎（dart | native）。**只由 Dart 经 setEngineMode 写**，原生只读；
 *   放在原生自己的 SP 里，强停后服务也读得到，且不参与云端设置同步（设备本地的应急开关）。
 * - lastPath / lastTitle / lastArtist：Dart 每次 sync 本地曲目时写入。
 *   强停后原生只剩这些，标题必须有，否则通知一片空白；封面不存。
 * - lastPositionMs：原生停下 / 交棒时写，交棒给 Dart 时读。
 *
 * 用 commit() 而非 apply()：交棒与进程被杀可能前后脚，异步写会丢。
 */
object NativePlaybackStore {
    private const val PREFS = "lx_native_playback"
    private const val K_OWNER = "owner"
    private const val K_PATH = "last_path"
    private const val K_TITLE = "last_title"
    private const val K_ARTIST = "last_artist"
    private const val K_POS = "last_position_ms"
    private const val K_ENGINE = "engine_mode"

    const val ENGINE_DART = "dart"
    const val ENGINE_NATIVE = "native"

    /**
     * ⚠️ 默认值暂为 dart：①反向通道、③队列落地前若默认 native，Dart 的 updateState 会被全拒、
     * 服务里又没队列，包一装就坏。**③ 队列落地那一笔改成 native**（与删除第 1 笔临时兜底同一份交付说明）。
     */
    private const val ENGINE_DEFAULT = ENGINE_DART

    /** 只返回 dart / native；读到别的值按默认处理。 */
    fun engineMode(ctx: Context): String =
        when (val v = sp(ctx).getString(K_ENGINE, null)) {
            ENGINE_DART, ENGINE_NATIVE -> v
            else -> ENGINE_DEFAULT
        }

    /** 只由 Dart 调（setEngineMode）。commit() 同步落盘：强停前最后写的值不能丢。 */
    fun setEngineMode(ctx: Context, mode: String) {
        val m = if (mode == ENGINE_NATIVE) ENGINE_NATIVE else ENGINE_DART
        sp(ctx).edit().putString(K_ENGINE, m).commit()
    }

    private fun sp(ctx: Context) =
        ctx.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun owner(ctx: Context): PlaybackOwner =
        runCatching { PlaybackOwner.valueOf(sp(ctx).getString(K_OWNER, null) ?: "NONE") }
            .getOrDefault(PlaybackOwner.NONE)

    fun setOwner(ctx: Context, owner: PlaybackOwner) {
        sp(ctx).edit().putString(K_OWNER, owner.name).commit()
    }

    fun saveTrack(ctx: Context, path: String, title: String, artist: String) {
        sp(ctx).edit()
            .putString(K_PATH, path)
            .putString(K_TITLE, title)
            .putString(K_ARTIST, artist)
            .commit()
    }

    /** [async] = true 走 apply()：每秒一次的定时写用它，不阻塞调用线程。 */
    fun savePosition(ctx: Context, posMs: Long, async: Boolean = false) {
        val e = sp(ctx).edit().putLong(K_POS, posMs.coerceAtLeast(0L))
        if (async) e.apply() else e.commit()
    }

    fun lastPath(ctx: Context): String = sp(ctx).getString(K_PATH, "") ?: ""
    fun lastArtist(ctx: Context): String = sp(ctx).getString(K_ARTIST, "") ?: ""
    fun lastPositionMs(ctx: Context): Long = sp(ctx).getLong(K_POS, 0L)

    /** 标题为空时退回文件名（不含扩展名），再不行才是占位文字。 */
    fun lastTitle(ctx: Context): String {
        val t = sp(ctx).getString(K_TITLE, "") ?: ""
        if (t.isNotBlank()) return t
        val name = File(lastPath(ctx)).nameWithoutExtension
        return name.ifBlank { "LxAI 音乐" }
    }
}

/**
 * ExoPlayer 的薄封装。只在 [MusicPlaybackService] 里创建、在其 onDestroy 里 [release]。
 *
 * ⚠️ 这里不管前台：先 startForeground、再建本对象，这个顺序由服务保证
 * （5 秒内没进前台会被 ForegroundServiceDidNotStartInTimeException 杀进程）。
 *
 * 阶段 1 没有队列：只能放「上一首本地曲目」。next/prev 由调用方兜底进 App。
 */
class LxNativePlayer(
    context: Context,
    private val onStateChanged: () -> Unit,
) {
    companion object {
        private const val TAG = "LxNativePlayer"
        private const val RESUME_REWIND_MS = 1500L
        private const val SAVE_INTERVAL_MS = 1000L
    }

    private val app = context.applicationContext

    // 原生出声时每秒写一次位置：强停不走任何回调，续播只能靠最后一次写入。
    private val handler = Handler(Looper.getMainLooper())
    private val saveTick = object : Runnable {
        override fun run() {
            NativePlaybackStore.savePosition(app, positionMs, async = true)
            handler.postDelayed(this, SAVE_INTERVAL_MS)
        }
    }

    private val player: ExoPlayer = ExoPlayer.Builder(app)
        .setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(C.USAGE_MEDIA)
                .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
                .build(),
            /* handleAudioFocus = */ true
        )
        .setHandleAudioBecomingNoisy(true)
        .build()

    init {
        player.addListener(object : Player.Listener {
            override fun onIsPlayingChanged(isPlaying: Boolean) {
                handler.removeCallbacks(saveTick)
                if (isPlaying) handler.postDelayed(saveTick, SAVE_INTERVAL_MS)
                publish()
            }
            override fun onPlaybackStateChanged(state: Int) {
                if (state == Player.STATE_ENDED) {
                    NativePlaybackStore.savePosition(app, 0L)
                }
                publish()
            }
            override fun onPlayerError(error: PlaybackException) {
                Log.w(TAG, "原生播放出错: ${error.errorCodeName} ${error.message}")
                publish()
            }
        })
    }

    val isPlaying: Boolean get() = player.isPlaying

    val positionMs: Long get() = player.currentPosition.coerceAtLeast(0L)

    /** 返回 false = 没能开始播放（路径空 / 文件不在 / 异常），调用方必须兜底，不许静默。 */
    fun playFile(path: String, startMs: Long): Boolean {
        if (path.isBlank()) {
            Log.w(TAG, "没有可播的本地路径")
            return false
        }
        val file = File(path)
        if (!file.exists()) {
            Log.w(TAG, "文件不存在: $path")
            return false
        }
        return try {
            // 回退 1.5 秒：强停前最后一次写入本来就可能早约 1 秒，往回退一点听起来是"接上了"而不是漏了一句。
            player.setMediaItem(
                MediaItem.fromUri(Uri.fromFile(file)),
                (startMs - RESUME_REWIND_MS).coerceAtLeast(0L),
            )
            player.prepare()
            player.play()
            Log.i(TAG, "原生开始播放: $path @${startMs}ms")
            true
        } catch (e: Exception) {
            Log.w(TAG, "原生播放失败: $e")
            false
        }
    }

    fun play() = player.play()

    fun pause() {
        player.pause()
        NativePlaybackStore.savePosition(app, positionMs)
    }

    fun toggle() = if (player.isPlaying) pause() else play()

    fun seek(ms: Long) {
        player.seekTo(ms.coerceAtLeast(0L))
        publish()
    }

    /** 停声音并把位置写盘（交棒 / × / next-prev 兜底前都走这里）。 */
    fun stop(): Long {
        val pos = positionMs
        NativePlaybackStore.savePosition(app, pos)
        player.stop()
        publish()
        return pos
    }

    fun release() {
        handler.removeCallbacks(saveTick)
        runCatching { player.release() }
    }

    /** 把原生状态写回 bridge 的显示字段，再让服务重画通知 / MediaSession。 */
    private fun publish() {
        MusicNotificationBridge.isPlaying = player.isPlaying
        MusicNotificationBridge.positionMs = positionMs
        val d = player.duration
        MusicNotificationBridge.durationMs = if (d == C.TIME_UNSET) 0L else d
        onStateChanged()
    }
}
