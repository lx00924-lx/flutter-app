package com.lx.app

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.HttpDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.audio.AudioRendererEventListener
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.MediaCodecAudioRenderer
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.MediaSource
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors

/**
 * 「播放中自己停」的修法（2026-12-11，现象 A）。
 *
 * 日志 `InsufficientCapacityException: Buffer too small (36163 < 37251)`：
 * FlacExtractor 把 STREAMINFO 里声明的 maxFrameSize 当成 Format.maxInputSize，
 * MediaCodecAudioRenderer 按它向 MediaCodec 申请**固定大小**的输入 buffer（MediaCodec 的 buffer 不能替换，
 * 所以 createReplacementByteBuffer 直接抛）。有的编码器写的 maxFrameSize 比真实最大帧小，
 * 播到那一帧就整个播放器 ERROR_CODE_FAILED_RUNTIME_CHECK 停下。根子在文件头，Media3 照单全收。
 *
 * 这里只对 audio/flac 把申请量放大到 max(声明值×2, 256KB)：
 * - 不换 libflac 扩展：要引新依赖，项目规定 Gradle 依赖不随便动；
 * - 不改 extractor：maxInputSize 是 FlacExtractor 内部写死的，没有开关；
 * - 不做「出错后重试」：重试同一帧还是同样不够，只会循环报错。
 * ⚠️ 其它格式原样走 super，不改行为。
 */
@androidx.annotation.OptIn(UnstableApi::class)
private class LxRenderersFactory(context: Context) : DefaultRenderersFactory(context) {
    override fun buildAudioRenderers(
        context: Context,
        extensionRendererMode: Int,
        mediaCodecSelector: MediaCodecSelector,
        enableDecoderFallback: Boolean,
        audioSink: AudioSink,
        eventHandler: Handler,
        eventListener: AudioRendererEventListener,
        out: ArrayList<Renderer>,
    ) {
        super.buildAudioRenderers(
            context, extensionRendererMode, mediaCodecSelector, enableDecoderFallback,
            audioSink, eventHandler, eventListener, out,
        )
        // 只替换默认那一个 MediaCodecAudioRenderer，参数与 super 的构造一致（同一个 audioSink）。
        val i = out.indexOfFirst { it is MediaCodecAudioRenderer }
        if (i >= 0) {
            out[i] = FlacSafeAudioRenderer(
                context, mediaCodecSelector, enableDecoderFallback, eventHandler, eventListener, audioSink,
            )
        }
    }
}

@androidx.annotation.OptIn(UnstableApi::class)
private class FlacSafeAudioRenderer(
    context: Context,
    mediaCodecSelector: MediaCodecSelector,
    enableDecoderFallback: Boolean,
    eventHandler: Handler,
    eventListener: AudioRendererEventListener,
    audioSink: AudioSink,
) : MediaCodecAudioRenderer(
    context, mediaCodecSelector, enableDecoderFallback, eventHandler, eventListener, audioSink,
) {
    override fun getCodecMaxInputSize(
        codecInfo: MediaCodecInfo,
        format: Format,
        streamFormats: Array<Format>,
    ): Int {
        val base = super.getCodecMaxInputSize(codecInfo, format, streamFormats)
        if (format.sampleMimeType != MimeTypes.AUDIO_FLAC) return base
        return maxOf(base * 2, FLAC_MIN_INPUT_SIZE)
    }

    companion object {
        /** 常见 16/24bit 立体声 FLAC 的真实最大帧远小于它；×codec 输入 buffer 数（通常 4~16）也只是几 MB。 */
        const val FLAC_MIN_INPUT_SIZE = 256 * 1024
    }
}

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
 * - lastTrackId（2026-12-08 补）：Dart 的 track.id，与 path 同时写入；快照的 trackKey 取它，
 *   path 只留给 Uri.fromFile 与 lastPath，不当身份用。
 *   强停后原生只剩这些，标题必须有，否则通知一片空白；封面不存。
 * - lastPositionMs：原生停下 / 交棒时写，交棒给 Dart 时读。
 * - queue_*（③-A，2026-12-08）：服务持有的队列。只存 track id + 下标 + 随机/循环 + 版本号；
 *   路径不存（队列本体只活在 ExoPlayer 里，进程被杀后只能退回 lastPath 单曲，见 ③-A 待办）。
 *   （2026-12-10 修正：上一句已不成立。queue_json 另存整份 [{id,path,title,artist}]，
 *   冷启动按它重建队列 —— 否则强停后队列长度恒为 1，next / prev 被静默忽略。）
 *   （2026-12-18 B 队列：云端条目另带 serverId/sha256/url；本地条目仍只有 path。）
 *   queue_version 每次 [saveQueue] 自增，Dart 拿它判断「队列换过了，要重拉」，不能靠比较 ids。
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
    private const val K_TRACK_ID = "last_track_id"
    private const val K_Q_IDS = "queue_track_ids"
    private const val K_Q_INDEX = "queue_index"
    private const val K_Q_SHUFFLE = "queue_shuffle"
    private const val K_Q_REPEAT = "queue_repeat"
    private const val K_Q_VERSION = "queue_version"
    private const val K_Q_JSON = "queue_json"
    private const val K_SERVER_ID = "last_server_id"
    private const val K_SHA = "last_sha256"
    private const val K_AUTH_USER = "auth_user_id"
    private const val K_AUTH_SID = "auth_session_id"
    private const val K_AUTH_BASE = "auth_base_url"
    private const val K_AUTH_DEVICE = "auth_device_type"
    private const val K_AUTH_CACHE_CAP = "auth_cache_cap_mb"

    const val ENGINE_DART = "dart"
    const val ENGINE_NATIVE = "native"

    /**
     * 2026-12-19 用户拍板：默认改用原生播放引擎；Dart 回退先保留，以后要不要删再提醒他。
     *
     * 只影响「从没写过 engine_mode」的安装；用户亲手切过 Dart 的，K_ENGINE 仍是 dart，
     * 不强行改回。Dart 回退与旧 `music_cache` 都没有删。
     *
     * 为什么保留 Dart 回退（2026-12-19 22:55 用户确认继续保留）：Android 上 just_audio 底层
     * 同样是 ExoPlayer，所以它不是第二个解码引擎，而是**应急逃生舱 / 对照实现** ——
     * 某些 ROM 限制原生前台服务、MediaSession 或音频焦点出问题时，仍可手动切回 Dart 在 App 内播。
     * 别把它当死代码删；以后要删时先提醒用户，而且只删 Android 的旧播放路径（Windows 仍靠 Dart just_audio）。
     */
    private const val ENGINE_DEFAULT = ENGINE_NATIVE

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

    fun saveTrack(ctx: Context, path: String, title: String, artist: String, trackId: String = "") {
        sp(ctx).edit()
            .putString(K_PATH, path)
            .putString(K_TRACK_ID, trackId)
            .putString(K_TITLE, title)
            .putString(K_ARTIST, artist)
            .commit()
    }

    /** [async] = true 走 apply()：每秒一次的定时写用它，不阻塞调用线程。 */
    fun savePosition(ctx: Context, posMs: Long, async: Boolean = false) {
        val e = sp(ctx).edit().putLong(K_POS, posMs.coerceAtLeast(0L))
        if (async) e.apply() else e.commit()
    }

    /** 队列整体换了才调：version +1。只换下标 / 模式走 [saveQueueIndex] / [saveQueueModes]，不自增。 */
    fun saveQueue(ctx: Context, ids: List<String>, index: Int, shuffle: Boolean, repeat: String) {
        val s = sp(ctx)
        s.edit()
            .putString(K_Q_IDS, JSONArray(ids).toString())
            .putInt(K_Q_INDEX, index)
            .putBoolean(K_Q_SHUFFLE, shuffle)
            .putString(K_Q_REPEAT, repeat)
            .putInt(K_Q_VERSION, s.getInt(K_Q_VERSION, 0) + 1)
            .commit()
    }

    /** 整份队列（格式同 [LxNativePlayer.parseQueue] 的 tracksJson），强停后重建用（2026-12-10）。 */
    fun saveQueueJson(ctx: Context, json: String) {
        sp(ctx).edit().putString(K_Q_JSON, json).commit()
    }

    fun queueJson(ctx: Context): String = sp(ctx).getString(K_Q_JSON, "") ?: ""

    fun saveQueueIndex(ctx: Context, index: Int) {
        sp(ctx).edit().putInt(K_Q_INDEX, index).commit()
    }

    fun saveQueueModes(ctx: Context, shuffle: Boolean, repeat: String) {
        sp(ctx).edit().putBoolean(K_Q_SHUFFLE, shuffle).putString(K_Q_REPEAT, repeat).commit()
    }

    fun queueTrackIds(ctx: Context): List<String> = runCatching {
        val a = JSONArray(sp(ctx).getString(K_Q_IDS, "[]") ?: "[]")
        List(a.length()) { a.optString(it) }
    }.getOrDefault(emptyList())

    /** 队列为空时 -1（与 ③ 之前的占位语义一致，Dart 不用改判断）。 */
    fun queueIndex(ctx: Context): Int =
        if (queueTrackIds(ctx).isEmpty()) -1 else sp(ctx).getInt(K_Q_INDEX, -1)

    fun queueShuffle(ctx: Context): Boolean = sp(ctx).getBoolean(K_Q_SHUFFLE, false)
    fun queueRepeat(ctx: Context): String = sp(ctx).getString(K_Q_REPEAT, "off") ?: "off"
    fun queueVersion(ctx: Context): Int = sp(ctx).getInt(K_Q_VERSION, 0)

    fun lastPath(ctx: Context): String = sp(ctx).getString(K_PATH, "") ?: ""
    fun lastTrackId(ctx: Context): String = sp(ctx).getString(K_TRACK_ID, "") ?: ""
    fun lastArtist(ctx: Context): String = sp(ctx).getString(K_ARTIST, "") ?: ""
    fun lastPositionMs(ctx: Context): Long = sp(ctx).getLong(K_POS, 0L)

    /**
     * 云端曲目（B 方案纵向切片，2026-12-18）。
     *
     * 和本地曲目分开存：`lastPath` 对云端恒为空串；`last_server_id` 非空就代表
     * 「当前这一首是云歌」，强停后服务据此走原生自己换票的路。
     * `last_sha256` 只用于缓存键（换票 URL 会变，不能拿 URL 当 key）。
     */
    fun saveCloudTrack(
        ctx: Context,
        trackId: String,
        serverId: String,
        sha256: String,
        title: String,
        artist: String,
    ) {
        sp(ctx).edit()
            .putString(K_SERVER_ID, serverId)
            .putString(K_SHA, sha256)
            .putString(K_TRACK_ID, trackId)
            .putString(K_TITLE, title)
            .putString(K_ARTIST, artist)
            .putString(K_PATH, "")
            .commit()
    }

    fun lastServerId(ctx: Context): String = sp(ctx).getString(K_SERVER_ID, "") ?: ""
    fun lastSha256(ctx: Context): String = sp(ctx).getString(K_SHA, "") ?: ""

    /**
     * 2026-12-18（B 队列）：原生队列切到某首云歌时，只更新「当前云歌是谁」这两项。
     * 标题 / 路径由 onMediaItemTransition 里的 saveTrack 负责，不在这里重复写。
     */
    fun saveCloudMeta(ctx: Context, serverId: String, sha256: String) {
        sp(ctx).edit().putString(K_SERVER_ID, serverId).putString(K_SHA, sha256).commit()
    }

    /** 切回本地曲目时清掉「这是云歌」的标记（否则强停后会被误当成云歌去换票）。 */
    fun clearCloud(ctx: Context) {
        sp(ctx).edit().putString(K_SERVER_ID, "").putString(K_SHA, "").commit()
    }

    /** Dart 登录态 → 原生（只存 clientSessionId / 用户名，不存密码）。 */
    fun setNativeAuth(
        ctx: Context,
        userId: String,
        sessionId: String,
        baseUrl: String,
        deviceType: String,
        cacheCapMb: Int,
    ) {
        sp(ctx).edit()
            .putString(K_AUTH_USER, userId)
            .putString(K_AUTH_SID, sessionId)
            .putString(K_AUTH_BASE, baseUrl)
            .putString(K_AUTH_DEVICE, deviceType)
            .putInt(K_AUTH_CACHE_CAP, cacheCapMb)
            .commit()
        // 2026-12-18（B 缓存合并）：上限改了也让写入端的淘汰器换阈值（不用重启进程）。
        NativeMusicCache.onCapChanged(cacheCapMb)
    }

    fun authUserId(ctx: Context): String = sp(ctx).getString(K_AUTH_USER, "") ?: ""
    fun authSessionId(ctx: Context): String = sp(ctx).getString(K_AUTH_SID, "") ?: ""
    fun authBaseUrl(ctx: Context): String = sp(ctx).getString(K_AUTH_BASE, "") ?: ""
    fun authDeviceType(ctx: Context): String = sp(ctx).getString(K_AUTH_DEVICE, "") ?: ""
    fun authCacheCapMb(ctx: Context): Int = sp(ctx).getInt(K_AUTH_CACHE_CAP, 512)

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
 * （③-A 起改写：服务持有队列，[setQueue] / [next] / [previous] 真切歌；当时只有本地文件。
 *   2026-12-18 B 队列：云歌（serverId/sha256/url）也进同一个队列；本地条目仍然只认 path。
 *   Dart 仍传单曲时队列长度为 1。）
 */
@androidx.annotation.OptIn(UnstableApi::class)
class LxNativePlayer(
    context: Context,
    private val onStateChanged: () -> Unit,
    /** 401/403 票据失效。参数 = 报错时那一首的 trackId（2026-12-19：异步换票回来要核对是否还是它）。 */
    private val onTicketExpired: (String) -> Unit = {},
    /** 非票据错误（断网 / 坏文件等）。参数 = 可读原因 + 报错时那一首的 trackId（同上）。 */
    private val onPlaybackError: (String, String) -> Unit = { _, _ -> },
    /** 当前曲目换了（切歌 / 自动续播 / 换票重建队列都会走）。2026-12-19：服务据此作废在途的换票回调。 */
    private val onTrackChanged: () -> Unit = {},
    /** 每次状态 / 每秒位置快照都先回调（2026-12-19：原生歌词按位置算当前句）。 */
    private val onSnapshot: (Long) -> Unit = {},
) {
    /** [parseQueue] 的结果：items 与 ids 一一对应，startIndex 已按过滤后的下标算好。 */
    class ParsedQueue(val items: List<MediaItem>, val startIndex: Int)

    companion object {
        private const val TAG = "LxNativePlayer"
        private const val RESUME_REWIND_MS = 1500L
        private const val SAVE_INTERVAL_MS = 1000L

        /** 云歌队列条目的 MediaMetadata.extras 键（queueToJson / 换票都靠它）。 */
        private const val EXTRA_SERVER_ID = "serverId"
        private const val EXTRA_SHA256 = "sha256"

        /** 原生读封面的最长边上限（2026-12-11），与 Dart 侧 ArtworkReader.maxSide 一致：Binder 约 1MB 上限。 */
        private const val ART_MAX_SIDE = 512

        /**
         * tracksJson = `[{"id","path","title","artist"}, ...]`（本地）
         * `[{"id","path","serverId","sha256","title","artist"}, ...]`（已下载的云端：本地读盘但保留云端身份）
         * 或 `[{"id","serverId","sha256","url","title","artist"}, ...]`（未下载的云端流）。
         * 本地文件不存在的条目直接丢掉：ExoPlayer 碰到坏条目会报错停播，不如开头就剔除；
         * 云歌没有 path，只要 serverId/url 在就留下（票过期靠 onTicketExpired 重换）。
         * 所以 startIndex 必须按过滤**后**的列表找 currentId，不能用 Dart 传来的原下标。
         * 解析失败 / 过滤后为空返回 null，调用方退回单曲路径。
         */
        fun parseQueue(tracksJson: String, currentId: String): ParsedQueue? = try {
            val arr = JSONArray(tracksJson)
            val items = ArrayList<MediaItem>()
            var start = 0
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val id = o.optString("id")
                val serverId = o.optString("serverId")
                val path = o.optString("path")
                val item = when {
                    serverId.isNotBlank() && path.isNotBlank() && File(path).exists() ->
                        buildLocalCloudItem(
                            id, path, serverId, o.optString("sha256"),
                            o.optString("title"), o.optString("artist"),
                        )
                    serverId.isNotBlank() -> {
                        val url = o.optString("url")
                        if (url.isBlank()) continue
                        buildCloudItem(
                            id, serverId, o.optString("sha256"), url,
                            o.optString("title"), o.optString("artist"),
                        )
                    }
                    else -> {
                        if (path.isBlank() || !File(path).exists()) continue
                        buildItem(id, path, o.optString("title"), o.optString("artist"))
                    }
                }
                if (id == currentId) start = items.size
                items.add(item)
            }
            if (items.isEmpty()) null else ParsedQueue(items, start)
        } catch (e: Exception) {
            Log.w(TAG, "tracksJson 解析失败: $e")
            null
        }

        /** mediaId = Dart 的 track.id：换歌时靠它写回 lastTrackId（快照 trackKey 的来源）。 */
        fun buildItem(id: String, path: String, title: String, artist: String): MediaItem =
            MediaItem.Builder()
                .setMediaId(id)
                .setUri(Uri.fromFile(File(path)))
                .setMediaMetadata(
                    MediaMetadata.Builder().setTitle(title).setArtist(artist).build()
                )
                .build()

        /** 已下载的云端曲目：本地文件直读，但保留 serverId/sha256 供云端歌词 / 封面使用。 */
        fun buildLocalCloudItem(
            id: String,
            path: String,
            serverId: String,
            sha256: String,
            title: String,
            artist: String,
        ): MediaItem = MediaItem.Builder()
            .setMediaId(id)
            .setUri(Uri.fromFile(File(path)))
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(title)
                    .setArtist(artist)
                    .setExtras(Bundle().apply {
                        putString(EXTRA_SERVER_ID, serverId)
                        putString(EXTRA_SHA256, sha256)
                    })
                    .build()
            )
            .build()

        /** 云端队列条目：uri 是带票的 streamUrl；serverId/sha256 塞进 metadata.extras，供换票与重建队列读回。 */
        fun buildCloudItem(
            id: String,
            serverId: String,
            sha256: String,
            url: String,
            title: String,
            artist: String,
        ): MediaItem = MediaItem.Builder()
            .setMediaId(id)
            .setUri(url)
            .setCustomCacheKey(NativeMusicCache.keyFor(serverId, sha256))
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(title)
                    .setArtist(artist)
                    .setExtras(Bundle().apply {
                        putString(EXTRA_SERVER_ID, serverId)
                        putString(EXTRA_SHA256, sha256)
                    })
                    .build()
            )
            .build()
    }

    private val app = context.applicationContext

    /**
     * 正在建立音源（setQueue → prepare 之间）。
     *
     * 这段时间 ExoPlayer 处于 STATE_IDLE，[displayPlaying] 会判成「没在播」；
     * 而我们已经把 playWhenReady 设成 true，界面就会出现「开始播放后按钮闪一下暂停」。
     * 起始窗口内按「用户意图」算在播，等真的进 READY / BUFFERING 或出错再落回真实状态。
     */
    private var startingPlayback = false

    // 原生出声时每秒写一次位置：强停不走任何回调，续播只能靠最后一次写入。
    private val handler = Handler(Looper.getMainLooper())
    private val saveTick = object : Runnable {
        override fun run() {
            NativePlaybackStore.savePosition(app, positionMs, async = true)
            // ① 反向通道：位置按 1 秒节流顺带推给 Dart。只推快照、不走 publish() —— 否则每秒重画一次通知。
            pushSnapshot()
            handler.postDelayed(this, SAVE_INTERVAL_MS)
        }
    }

    // 2026-12-11：带自定义 RenderersFactory，FLAC 输入 buffer 放大（见 LxRenderersFactory 注释）。
    private val player: ExoPlayer = ExoPlayer.Builder(app, LxRenderersFactory(app))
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
                // 一旦离开 IDLE（BUFFERING / READY / ENDED）或出错，就按真实状态走，不再用「起播意图」顶着。
                if (state != Player.STATE_IDLE) startingPlayback = false
                if (state == Player.STATE_ENDED) {
                    NativePlaybackStore.savePosition(app, 0L)
                }
                publish()
            }
            // ① 反向通道（2026-12-08）：换歌 / 随机 / 循环变化都立即推（换歌本来也该重画通知）。
            override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                // ③-A：换歌先把「当前曲目」写回 SP，再推快照 —— trackKey / index 读的是 SP，
                // 顺序反了 Dart 会收到「新位置 + 旧曲目」的一帧。强停后续播也靠这里写的 lastPath。
                if (mediaItem != null) {
                    // 2026-12-19：曲目一换，上一首还在途的换票 / 报错回调就作废（先递增代次再写 SP）。
                    onTrackChanged()
                    val md = mediaItem.mediaMetadata
                    // 2026-12-11（小组件闪一下）：必须在 saveTrack 之前读旧 trackId —— 写完就分不出是不是同一首了。
                    // 强停后点小组件续播走 playFile，mediaId 就是 lastTrackId，这里为 true。
                    val sameTrack = mediaItem.mediaId.isNotEmpty() &&
                        mediaItem.mediaId == NativePlaybackStore.lastTrackId(app)
                    // 2026-12-18（B 切片）：云歌的 uri 是 http(s) 的 streamUrl，
                    // 不能把它的 path 当成磁盘路径写进 lastPath（否则强停后 playFile 会去开
                    // /api/music/stream/... 这个「文件」）。
                    val mediaUri = mediaItem.localConfiguration?.uri
                    val isRemote = mediaUri != null &&
                        (mediaUri.scheme == "http" || mediaUri.scheme == "https")
                    // 2026-12-18（B 队列）：云歌进同一个原生队列后，当前这首是不是云歌要在每次换歌时更新；
                    // 否则换到本地歌后 lastServerId 还是上一首云歌，401/403 重试会拿错 serverId 去换票。
                    // 已下载的云歌虽是本地 file URI，也带 serverId：歌词仍要能走云端取词。
                    val cloudServerId = md.extras?.getString(EXTRA_SERVER_ID) ?: ""
                    if (cloudServerId.isNotBlank()) {
                        NativePlaybackStore.saveCloudMeta(app, cloudServerId, md.extras?.getString(EXTRA_SHA256) ?: "")
                    } else {
                        NativePlaybackStore.clearCloud(app)
                    }
                    NativePlaybackStore.saveTrack(
                        app,
                        if (isRemote) "" else (mediaUri?.path ?: NativePlaybackStore.lastPath(app)),
                        md.title?.toString() ?: "",
                        md.artist?.toString() ?: "",
                        mediaItem.mediaId,
                    )
                    NativePlaybackStore.saveQueueIndex(app, player.currentMediaItemIndex)
                    // 2026-12-10：通知栏 / 锁屏的歌名歌手读 bridge 字段，原先只有 applyState（Dart 调 / 服务启动那一次）会写，
                    // 原生切歌后一直显示旧歌。这里就地写新歌；封面先清空（总比挂着上一首的图强），
                    // 再由 loadArtwork 在后台读文件内嵌图补上（2026-12-11 修正：原句「封面原生侧拿不到字节」不成立，
                    // MediaMetadataRetriever.getEmbeddedPicture 能读 FLAC PICTURE / ID3 APIC / MP4 covr）。
                    MusicNotificationBridge.hasTrack = true
                    MusicNotificationBridge.title = md.title?.toString() ?: ""
                    MusicNotificationBridge.artist = md.artist?.toString() ?: ""
                    MusicNotificationBridge.artwork = null
                    // 小组件读的是 home_widget 的 SP，原生引擎下 Dart 不写它，这里同步补写并重画。
                    // 定义在基类 MusicWidgetProviderBase 的 companion 里，Kotlin 不能经子类名访问。
                    // 2026-12-11（闪一下）：同曲续播保留小组件现有封面、当场重画一次；换歌则清封面但先不重画，
                    // 等 loadArtwork 读完（含读不到）由 pushArtFromNative 一次画好「曲目 + 封面」，不出无封面的中间帧。
                    // 没有本地路径就不会去读封面，只能当场重画，否则新曲目一直画不出来。
                    // 云歌（http）没有本地文件可抠封面：artPath 置 null，走服务端封面（NativeCloudCover）。
                    val artPath = if (isRemote) null else mediaUri?.path
                    MusicWidgetProviderBase.pushTrackFromNative(
                        app,
                        MusicNotificationBridge.title,
                        MusicNotificationBridge.artist,
                        // ⚠️ 云歌的 sameTrack 会因 saveCloudTrack 先写了 lastTrackId 而为 true ——
                        // 不能把上一首的封面留下来；remote 一律清封面（2026-12-18）。
                        keepArt = sameTrack && !isRemote,
                        redraw = sameTrack || artPath == null,
                    )
                    artPath?.let { loadArtwork(it, mediaItem.mediaId) }
                    // 2026-12-18（B 云歌封面）：远端条目读服务器封面（与 Dart 共用 music_covers 缓存）。
                    if (isRemote && cloudServerId.isNotBlank()) {
                        loadCloudArtwork(cloudServerId, mediaItem.mediaId)
                    }
                }
                publish()
            }
            override fun onShuffleModeEnabledChanged(shuffleModeEnabled: Boolean) {
                NativePlaybackStore.saveQueueModes(app, shuffleModeEnabled, repeatName())
                publish()
            }
            override fun onRepeatModeChanged(repeatMode: Int) {
                NativePlaybackStore.saveQueueModes(app, player.shuffleModeEnabled, repeatName())
                publish()
            }
            override fun onPlayerError(error: PlaybackException) {
                startingPlayback = false
                Log.w(TAG, "原生播放出错: ${error.errorCodeName} ${error.message}")
                publish()
                // 2026-12-18（B 切片）：票过期 / 被拒时，原生去重新换票再试一次。
                // 只有 HTTP 401/403 才算「票的问题」；其它错不重试（用户定过：不要自动恢复/跳过）。
                // 2026-12-19：非票据错误（如断网 ConnectException）也必须让界面看见，
                // 否则只 publish 一个暂停态，App/用户只看到「点了没反应」。
                // 2026-12-19：回调带上报错这一刻的 trackId，服务 / Dart 据此核对是否仍是当前曲目。
                val errorTrackId = currentTrackId()
                if (isTicketHttpError(error)) onTicketExpired(errorTrackId)
                else onPlaybackError(playbackErrorMessage(error), errorTrackId)
            }
        })
    }

    /** 非 401/403 的播放错误：不自动恢复 / 跳过，只把能看懂的原因交给服务去报错。 */
    private fun playbackErrorMessage(error: PlaybackException): String =
        when (error.errorCodeName) {
            "ERROR_CODE_IO_NETWORK_CONNECTION_FAILED",
            "ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT" -> "网络连接失败，请检查网络后重试"
            "ERROR_CODE_IO_BAD_HTTP_STATUS" -> "服务器返回错误，请稍后重试"
            "ERROR_CODE_TIMEOUT" -> "加载超时，请检查网络后重试"
            "ERROR_CODE_IO_UNSPECIFIED" -> "读取音频失败，请检查文件或网络"
            "ERROR_CODE_IO_FILE_NOT_FOUND" -> "文件不存在或已被删除"
            "ERROR_CODE_IO_NO_PERMISSION" -> "没有读取该文件的权限"
            "ERROR_CODE_IO_CLEARTEXT_NOT_PERMITTED" -> "系统不允许不加密的播放地址"
            "ERROR_CODE_PARSING_CONTAINER_MALFORMED",
            "ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED",
            "ERROR_CODE_PARSING_MANIFEST_MALFORMED",
            "ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED" -> "音频格式不支持或文件已损坏"
            "ERROR_CODE_DECODER_INIT_FAILED",
            "ERROR_CODE_DECODER_QUERY_FAILED",
            "ERROR_CODE_DECODING_FAILED",
            "ERROR_CODE_DECODING_FORMAT_EXCEEDS_CAPABILITIES",
            "ERROR_CODE_DECODING_FORMAT_UNSUPPORTED" -> "音频解码失败（格式不支持或文件损坏）"
            "ERROR_CODE_AUDIO_TRACK_INIT_FAILED",
            "ERROR_CODE_AUDIO_TRACK_WRITE_FAILED" -> "音频输出初始化失败"
            else -> "原生播放失败：${error.errorCodeName}"
        }

    /** 沿 cause 链找 HttpDataSource 的 401/403。ExoPlayer 把它包在 PlaybackException 里。 */
    private fun isTicketHttpError(error: PlaybackException): Boolean {
        var c: Throwable? = error.cause
        while (c != null) {
            if (c is HttpDataSource.InvalidResponseCodeException) {
                return c.responseCode == 401 || c.responseCode == 403
            }
            c = c.cause
        }
        return false
    }

    val isPlaying: Boolean get() = player.isPlaying

    /**
     * 给界面 / 通知 / 快照用的「是否在播」（2026-12-10）。
     *
     * player.isPlaying 在 STATE_BUFFERING 时为 false。seek 落到未缓冲区时会经过一小段 BUFFERING，
     * 若照它显示，播放键会闪一下暂停 —— 落在已缓冲区则不经过 BUFFERING，所以现象是偶发的。
     * 这里按用户意图判定：playWhenReady 且处于 READY / BUFFERING 就算在播。
     * ⚠️ 只用于显示；saveTick 的启停仍跟 onIsPlayingChanged（真出声才每秒写盘）。
     */
    private fun displayPlaying(): Boolean =
        player.playWhenReady &&
            (player.playbackState == Player.STATE_READY ||
                player.playbackState == Player.STATE_BUFFERING ||
                (startingPlayback && player.playbackState == Player.STATE_IDLE))

    val positionMs: Long get() = player.currentPosition.coerceAtLeast(0L)

    /** 当前 MediaItem 的 trackId（= Dart 的 track.id）；没有项时退回 SP 里的 lastTrackId。 */
    fun currentTrackId(): String =
        player.currentMediaItem?.mediaId?.takeIf { it.isNotBlank() }
            ?: NativePlaybackStore.lastTrackId(app)

    /** 当前 MediaItem 若是云歌返回它的 serverId；本地曲目 / 没有项返回空串。 */
    fun currentCloudServerId(): String =
        player.currentMediaItem?.mediaMetadata?.extras?.getString(EXTRA_SERVER_ID) ?: ""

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
        // ③-A：单曲 = 长度 1 的队列，现有调用点（小组件 / 线控拉起）不变。
        // 标题 / 歌手从 SP 取回塞进 metadata：否则 onMediaItemTransition 会用空标题覆盖 lastTitle。
        val item = buildItem(
            NativePlaybackStore.lastTrackId(app),
            file.path,
            NativePlaybackStore.lastTitle(app),
            NativePlaybackStore.lastArtist(app),
        )
        // 回退 1.5 秒：强停前最后一次写入本来就可能早约 1 秒，往回退一点听起来是"接上了"而不是漏了一句。
        val ok = setQueue(listOf(item), 0, (startMs - RESUME_REWIND_MS).coerceAtLeast(0L))
        if (ok) Log.i(TAG, "原生开始播放: $path @${startMs}ms")
        return ok
    }

    /**
     * 播放一首**云端**曲目（B 方案纵向切片，2026-12-18；B 队列起云歌也走同一个 setQueue）。
     *
     * 云歌的 MediaItem 带 serverId/sha256/url：队列只含它一首时也会覆盖 queue_json（见 setQueue）。
     * 缓存走 Media3 的 SimpleCache + CacheDataSource；key 用 `music:<sha|serverId>`，
     * 不能拿带票据的 URL 当 key（每次换票 URL 都变）。
     *
     * 返回 false = 建立音源失败；调用方必须兜底报错，不许静默。
     */
    fun playCloud(
        serverId: String,
        sha256: String,
        url: String,
        title: String,
        artist: String,
        startMs: Long,
        autoplay: Boolean,
    ): Boolean {
        if (url.isBlank()) {
            Log.w(TAG, "云歌没有可播地址")
            return false
        }
        return try {
            val key = NativeMusicCache.keyFor(serverId, sha256)
            val item = buildCloudItem(NativePlaybackStore.lastTrackId(app), serverId, sha256, url, title, artist)
            val ok = setQueue(listOf(item), 0, startMs, autoplay)
            if (!ok) return false
            Log.i(TAG, "原生云歌: serverId=$serverId @${startMs}ms cacheKey=$key cached=${NativeMusicCache.cachedBytes(app, key)}B")
            true
        } catch (e: Exception) {
            Log.w(TAG, "原生云歌播放失败: $e")
            false
        }
    }

    /** 云端条目用 CacheDataSource（SimpleCache）；本地条目仍走 ExoPlayer 默认的本地 MediaSource。 */
    private fun cacheDataSourceFactory(): CacheDataSource.Factory =
        CacheDataSource.Factory()
            .setCache(NativeMusicCache.cache(app))
            .setUpstreamDataSourceFactory(
                DefaultHttpDataSource.Factory().setAllowCrossProtocolRedirects(true)
            )
            .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)

    private fun mediaSourceFor(item: MediaItem): MediaSource {
        val uri = item.localConfiguration?.uri
        val isRemote = uri != null && (uri.scheme == "http" || uri.scheme == "https")
        return if (isRemote) {
            DefaultMediaSourceFactory(cacheDataSourceFactory()).createMediaSource(item)
        } else {
            DefaultMediaSourceFactory(app).createMediaSource(item)
        }
    }

    /**
     * 换整个队列。返回 false = 空队列 / 异常，调用方必须兜底（同 [playFile]）。
     * ⚠️ 不在这里做 1.5 秒回退：从 Dart 切过来时位置是实时的，回退会听到重复一句；回退只属于强停续播（playFile）。
     */
    fun setQueue(
        items: List<MediaItem>,
        startIndex: Int,
        startPositionMs: Long,
        autoplay: Boolean = true,
    ): Boolean {
        if (items.isEmpty()) {
            Log.w(TAG, "空队列，不播")
            return false
        }
        val idx = startIndex.coerceIn(0, items.size - 1)
        return try {
            // 先落盘再 setMediaItems：后者会同步触发 onMediaItemTransition → pushSnapshot，
            // 那一帧就该带上新的 queueVersion。
            NativePlaybackStore.saveQueue(
                app, items.map { it.mediaId }, idx, player.shuffleModeEnabled, repeatName(),
            )
            // 2026-12-10：单曲（playFile 兜底）不覆盖已存的整份队列，否则一次兜底就把队列永久缩成 1 首。
            // 2026-12-18 B 队列：只有一首云歌时也要存（它没有 lastPath 可兜底）；本地单曲仍不覆盖。
            val hasCloud = items.any { !it.mediaMetadata.extras?.getString(EXTRA_SERVER_ID).isNullOrBlank() }
            if (items.size > 1 || hasCloud) NativePlaybackStore.saveQueueJson(app, queueToJson(items))
            // 2026-12-11（第 8 条，闪一下三角）：playWhenReady 必须在 setMediaItems 之前设。
            // setMediaItems/prepare 会同步触发 BUFFERING 帧 → publish()，那一刻若 playWhenReady 还是 false，
            // displayPlaying() 就按「没在播」写一帧 music_is_playing=false，小组件会「竖线→三角→竖线」闪一下。
            startingPlayback = autoplay
            player.playWhenReady = autoplay
            // 2026-12-18 B 队列：混排本地/云歌，必须逐个建 MediaSource（云歌走 CacheDataSource）。
            val sources = items.map { mediaSourceFor(it) }
            player.setMediaSources(sources, idx, startPositionMs.coerceAtLeast(0L))
            player.prepare()
            if (autoplay) player.play()
            Log.i(TAG, "原生队列 ${items.size} 首，从第 $idx 首 @${startPositionMs}ms")
            true
        } catch (e: Exception) {
            Log.w(TAG, "原生播放失败: $e")
            false
        }
    }

    /**
     * 2026-12-18（B 队列）：当前云歌的票过期（401/403）后，拿新 URL 只替换当前这一条，队列其余项和下标不动。
     * 不能调用 playCloud —— 那会把整个队列压成一首。
     */
    fun retryCurrentCloudTicket(
        url: String,
        sha256: String,
        expectedTrackId: String = "",
        expectedServerId: String = "",
    ): Boolean {
        val idx = player.currentMediaItemIndex
        if (idx < 0 || idx >= player.mediaItemCount) return false
        val old = player.getMediaItemAt(idx)
        val serverId = old.mediaMetadata.extras?.getString(EXTRA_SERVER_ID) ?: ""
        if (serverId.isBlank() || url.isBlank()) return false
        // 2026-12-19：只给「当初报错的那一首」换票。异步换票回来时当前项可能已经变了
        // （用户切到本地歌 / 下一首），对不上直接返回 false —— 调用方按过期丢弃，不报错也不停播。
        if (expectedTrackId.isNotBlank() && old.mediaId != expectedTrackId) return false
        if (expectedServerId.isNotBlank() && serverId != expectedServerId) return false
        val fresh = buildCloudItem(
            old.mediaId, serverId, sha256, url,
            old.mediaMetadata.title?.toString() ?: "",
            old.mediaMetadata.artist?.toString() ?: "",
        )
        val items = ArrayList<MediaItem>(player.mediaItemCount)
        for (j in 0 until player.mediaItemCount) items.add(if (j == idx) fresh else player.getMediaItemAt(j))
        val pos = positionMs
        // 2026-12-19：按原意图继续 —— 暂停态（prepare / seek 时撞上 401/403）换票回来不该自己出声。
        val autoplay = player.playWhenReady
        val ok = setQueue(items, idx, pos, autoplay = autoplay)
        if (ok) Log.i(TAG, "云歌换票后继续: serverId=$serverId @${pos}ms autoplay=$autoplay")
        return ok
    }

    /**
     * ⚠️ 到队尾（repeat=OFF）时**不停播、不跳队首**，只记一行：
     * 用户按「下一首」听到戛然而止比悄悄回到第一首更难解释；最终语义下一笔再定。
     */
    fun next() {
        if (player.hasNextMediaItem()) player.seekToNextMediaItem()
        else Log.i(TAG, "已是队尾（repeat=off），next 忽略")
    }

    /** 同 [next]：队首不绕回。 */
    fun previous() {
        if (player.hasPreviousMediaItem()) player.seekToPreviousMediaItem()
        else Log.i(TAG, "已是队首，previous 忽略")
    }

    /**
     * 在已持有的队列里按 mediaId（= Dart 的 track.id）跳到这首、从 0 秒起播（2026-12-10，队列归原生第一步）。
     * ⚠️ 按 id 找不按下标：Dart 的 _tracks 与这里队列的下标可能因本地文件缺失而不同
     * （2026-12-18 起队列也含云端歌）。
     * 返回 false = 不在队列里，调用方回退整份重发（engineStart）。
     * 换歌后的 SP 写回 / 快照仍由 onMediaItemTransition 负责，这里不重复写。
     */
    fun skipToId(id: String): Boolean {
        if (id.isBlank()) return false
        for (i in 0 until player.mediaItemCount) {
            if (player.getMediaItemAt(i).mediaId == id) {
                player.seekTo(i, 0L)
                player.play()
                Log.i(TAG, "队内切歌 -> 第 $i 首 id=$id")
                return true
            }
        }
        Log.i(TAG, "id=$id 不在原生队列里，交回调用方回退")
        return false
    }

    /** 值与 Dart 的 MusicRepeatMode.name 一致；未知值按 off。 */
    fun setRepeatMode(mode: String) {
        player.repeatMode = when (mode) {
            "one" -> Player.REPEAT_MODE_ONE
            "all" -> Player.REPEAT_MODE_ALL
            else -> Player.REPEAT_MODE_OFF
        }
    }

    /**
     * ⚠️ 洗牌顺序不持久化（决定接受）：重启后 ExoPlayer 重新洗牌，只保证「随机开着」，不保证同一顺序。
     */
    fun setShuffle(on: Boolean) {
        player.shuffleModeEnabled = on
    }

    private fun queueToJson(items: List<MediaItem>): String {
        val arr = JSONArray()
        for (it in items) {
            val uri = it.localConfiguration?.uri ?: continue
            val extras = it.mediaMetadata.extras
            val serverId = extras?.getString(EXTRA_SERVER_ID) ?: ""
            val o = JSONObject()
                .put("id", it.mediaId)
                .put("title", it.mediaMetadata.title?.toString() ?: "")
                .put("artist", it.mediaMetadata.artist?.toString() ?: "")
            if (serverId.isNotBlank()) {
                // 2026-12-18（B 队列）：云歌条目没有 path，存 serverId/sha256/url 供强停重建与换票。
                o.put("serverId", serverId)
                    .put("sha256", extras?.getString(EXTRA_SHA256) ?: "")
                if (uri.scheme == "http" || uri.scheme == "https") {
                    o.put("url", uri.toString())
                } else {
                    // 已下载的云歌：file URI，存本地 path，重启后继续直读本地文件。
                    o.put("path", uri.path ?: "")
                }
            } else {
                val path = uri.path ?: continue
                o.put("path", path)
            }
            arr.put(o)
        }
        return arr.toString()
    }

    val shuffleOn: Boolean get() = player.shuffleModeEnabled

    /** 小组件 / 通知栏的「循环」不带参数：all → one → off → all，与 Dart cycleRepeatMode 同序。 */
    fun nextRepeatName(): String = when (repeatName()) {
        "all" -> "one"
        "one" -> "off"
        else -> "all"
    }

    private fun repeatName(): String = when (player.repeatMode) {
        Player.REPEAT_MODE_ONE -> "one"
        Player.REPEAT_MODE_ALL -> "all"
        else -> "off"
    }

    fun play() = player.play()

    fun pause() {
        startingPlayback = false
        player.pause()
        NativePlaybackStore.savePosition(app, positionMs)
    }

    /**
     * 播完（STATE_ENDED）后再按：先回到 0 再放，与 Dart 侧 togglePlayPause 语义一致（2026-12-08）。
     * ⚠️ repeatMode 为 ONE / ALL 时 ExoPlayer 根本不会进 STATE_ENDED，
     * 所以 seekTo(0) 只发生在「当前队列播完且不循环」这一种情况，不是每次都从头。
     */
    fun toggle() {
        when {
            player.isPlaying -> pause()
            player.playbackState == Player.STATE_ENDED -> {
                player.seekTo(0L)
                play()
            }
            else -> play()
        }
    }

    fun seek(ms: Long) {
        player.seekTo(ms.coerceAtLeast(0L))
        publish()
    }

    /** 停声音并把位置写盘（交棒 / × / next-prev 兜底前都走这里）。 */
    fun stop(): Long {
        startingPlayback = false
        val pos = positionMs
        NativePlaybackStore.savePosition(app, pos)
        player.stop()
        // ⚠️ 必须传进来时的 pos：ExoPlayer stop() 后 currentPosition 归零，读 getter 会推出 positionMs=0。
        publish(pos)
        return pos
    }

    fun release() {
        released = true
        artExecutor.shutdownNow()
        handler.removeCallbacks(saveTick)
        runCatching { player.release() }
    }

    // ---------- 封面（2026-12-11，现象 C） ----------
    // 原生引擎下 Dart 的 updateState 被 MainActivity 拒收，通知 / 小组件的封面只能原生自己读。
    // 单线程后台读：读文件 + 解码不能占主线程；回主线程前核对「还是不是这首」，防止慢图盖到下一首上。
    @Volatile
    private var released = false
    private val artExecutor = Executors.newSingleThreadExecutor()

    private fun loadArtwork(path: String, mediaId: String) {
        if (released) return
        try {
            artExecutor.execute {
                val bytes = readEmbeddedArt(path)
                handler.post {
                    if (released) return@post
                    if (player.currentMediaItem?.mediaId != mediaId) return@post
                    MusicNotificationBridge.artwork = bytes
                    MusicWidgetProviderBase.pushArtFromNative(app, bytes)
                    onStateChanged()
                }
            }
        } catch (e: Exception) {
            // release 后 executor 已关，execute 会抛 RejectedExecution —— 没封面不是错误。
            Log.d(TAG, "封面读取未排队: $e")
        }
    }

    /**
     * 2026-12-18（B 云歌封面）：通知栏 / 小组件的云歌封面。
     * 走 NativeCloudCover（共享 Dart 的 music_covers 落盘 + 服务端按需抠图）；
     * 回来后核对 mediaId，慢图不能盖到下一首上。
     */
    private fun loadCloudArtwork(serverId: String, mediaId: String) {
        if (released) return
        try {
            artExecutor.execute {
                val bytes = NativeCloudCover.load(app, serverId)
                if (bytes == null) return@execute
                handler.post {
                    if (released) return@post
                    if (player.currentMediaItem?.mediaId != mediaId) return@post
                    MusicNotificationBridge.artwork = bytes
                    MusicWidgetProviderBase.pushArtFromNative(app, bytes)
                    onStateChanged()
                }
            }
        } catch (e: Exception) {
            Log.d(TAG, "云歌封面加载未排队: $e")
        }
    }

    /**
     * 读内嵌封面并压到 ≤512px 的 JPEG。没有 / 失败返回 null（不抛）。
     * ⚠️ 必须压：小组件 RemoteViews 走 Binder（约 1MB 上限），与 Dart 侧 ArtworkReader.scaleToPng 同一约束。
     * 用 JPEG 不用 PNG：照片类封面 PNG 体积大好几倍，Base64 后进 SP 更容易超；解码端 BitmapFactory 两种都认。
     */
    private fun readEmbeddedArt(path: String): ByteArray? {
        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(path)
            val raw = r.embeddedPicture ?: return null
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(raw, 0, raw.size, bounds)
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
            var sample = 1
            while (maxOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= ART_MAX_SIDE) sample *= 2
            val opts = BitmapFactory.Options().apply { inSampleSize = sample }
            var bmp = BitmapFactory.decodeByteArray(raw, 0, raw.size, opts) ?: return null
            val side = maxOf(bmp.width, bmp.height)
            if (side > ART_MAX_SIDE) {
                val scale = ART_MAX_SIDE.toFloat() / side
                val scaled = Bitmap.createScaledBitmap(
                    bmp,
                    (bmp.width * scale).toInt().coerceAtLeast(1),
                    (bmp.height * scale).toInt().coerceAtLeast(1),
                    true,
                )
                if (scaled !== bmp) bmp.recycle()
                bmp = scaled
            }
            val out = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.JPEG, 90, out)
            bmp.recycle()
            return out.toByteArray()
        } catch (e: Exception) {
            Log.d(TAG, "读封面失败 $path: $e")
            return null
        } finally {
            runCatching { r.release() }
        }
    }

    /** 把原生状态写回 bridge 的显示字段，再让服务重画通知 / MediaSession。 */
    private fun publish(pos: Long = positionMs) {
        // 2026-12-10：显示用 displayPlaying()，不用 player.isPlaying —— seek 期间 BUFFERING 会让后者短暂为 false，
        // 沉浸页播放键「闪一下暂停」（声音不停）。见 displayPlaying() 注释。
        MusicNotificationBridge.isPlaying = displayPlaying()
        MusicNotificationBridge.positionMs = pos
        val d = player.duration
        MusicNotificationBridge.durationMs = if (d == C.TIME_UNSET) 0L else d
        // 2026-12-11（现象 B）：小组件的播放态 / 循环 / 随机原先只有 Dart 写；原生引擎下（尤其 App 不在时）没人写，
        // 图标停在旧值。这里由原生写，内部按 SP 现值判重，没变不重画。
        MusicWidgetProviderBase.pushPlayStateFromNative(
            app, displayPlaying(), player.shuffleModeEnabled, repeatName(),
        )
        onStateChanged()
        pushSnapshot(pos)
    }

    /**
     * setOwner(NATIVE) 之后立刻补推一帧快照。
     *
     * 2026-12-18 真机（Dart → 原生，云歌）：setQueue 的首次快照发出时 owner 还是 DART，
     * 之后才 setOwner(NATIVE)；云歌缓冲可能超过 Dart 的 3 秒等待，等不到下一帧就回滚。
     * 所以这里不能指望后续播放器事件及时到。
     */
    fun announceOwnerNow() {
        pushSnapshot(positionMs)
    }

    /**
     * ① 反向通道：把服务持有的状态推给 Dart（引擎不在时 bridge 内部静默跳过）。
     *
     * ⚠️ index = -1、queueVersion = 0 是占位：③ 队列落地前服务里没有队列，**不是无效包**。
     *   （③-A 起改为 SP 真值：index 取 queueIndex，队列为空时仍是 -1；queueVersion 取 queueVersion。）
     * ⚠️ stop() 会经 publish() 推出最后一帧 owner=NATIVE + isPlaying=false（交棒前那一帧），
     * Dart 侧不许抄它，否则会打乱 Dart 自己的播放状态 —— 由 ② UI 那一笔按引擎模式挡掉。
     */
    private fun pushSnapshot(pos: Long = positionMs) {
        // 先让歌词控制器按本次位置算行；它写回的 bridge.lyricLine / lyricNext 要进同一帧。
        onSnapshot(pos)
        val d = player.duration
        MusicNotificationBridge.pushSnapshot(
            mapOf(
                "owner" to NativePlaybackStore.owner(app).name,
                "index" to NativePlaybackStore.queueIndex(app),
                // 2026-12-10：同 publish()，缓冲中按「仍在播」报，避免 seek 时 Dart 抄到一帧假暂停。
                "isPlaying" to displayPlaying(),
                "positionMs" to pos,
                "durationMs" to (if (d == C.TIME_UNSET) 0L else d),
                "trackKey" to NativePlaybackStore.lastTrackId(app),
                "shuffle" to player.shuffleModeEnabled,
                // 名字与 Dart 的 enum MusicRepeatMode { all, one, off } 的 .name 一致。
                "repeatMode" to when (player.repeatMode) {
                    Player.REPEAT_MODE_ONE -> "one"
                    Player.REPEAT_MODE_ALL -> "all"
                    else -> "off"
                },
                "queueVersion" to NativePlaybackStore.queueVersion(app),
                // 2026-12-19：原生算出的当前句 / 下一句，给 Dart 状态与回归核对用。
                "lyricLine" to MusicNotificationBridge.lyricLine,
                "lyricNext" to MusicNotificationBridge.lyricNext,
                "lyricIndex" to MusicNotificationBridge.lyricIndex,
            )
        )
    }
}
