package com.lx.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.graphics.BitmapFactory
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import android.util.Log
import android.view.KeyEvent
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.media.app.NotificationCompat.MediaStyle
import java.util.concurrent.Executors

/**
 * 音乐通知栏 + 锁屏卡片 + 耳机线控 +（引擎不在时的）原生播放。
 *
 * ## 为什么是「自己写 MediaSessionCompat」而不是 audio_service
 * 用户 2026-11-29 拍板走方案 B。理由很具体：`audio_service` 在
 * `AudioService.java:670` 里把 `.setVisibility(VISIBILITY_PUBLIC)` **写死**了，
 * App 里想改「锁屏是否显示歌词/封面」就得 fork 它；而这里只是
 * [MusicNotificationBridge.lockScreenVisibility] 一个字段。
 *
 * ## 前台服务（2026-12-08 起，迁移方案 C1 阶段 1）
 * 以前这里刻意**不是**前台服务（为了 Android 12 上通知能划掉）。
 * 2026-12-02 起通知本来就是 setOngoing、只靠 × 关闭，用户 2026-12-08 确认
 * 改成 mediaPlayback 前台服务可以接受。
 *
 * 两种所有权（见 [PlaybackOwner]）：
 * - DART：Dart 的 just_audio 出声，本服务只画通知、转发按钮（和以前一样）；
 * - NATIVE：Flutter 引擎不在时（强停后点小组件），本服务里的 [LxNativePlayer] 出声。
 *
 * ⚠️ 原生入口必须**先 startForeground、再建 ExoPlayer**，失败路径也一样 ——
 * 5 秒内没进前台会触发 ForegroundServiceDidNotStartInTimeException，进程直接被杀。
 * 暂停时保持前台（否则从后台恢复会撞 Android 12 的后台启动限制）；
 * 只有 × / dismiss / stop 才 stopForeground(REMOVE) + stopSelf。
 */
class MusicPlaybackService : Service() {

    companion object {
        private const val TAG = "MusicPlaybackService"

        /** 与既有两个通知刻意错开：2026 = 更新下载，2027 = 后台常驻。 */
        const val NOTIFICATION_ID = 2028
        const val CHANNEL_ID = "lx_app_music_channel"

        const val ACTION_DISMISS = "com.lx.app.music.DISMISS"
        const val ACTION_CONTROL = "com.lx.app.music.CONTROL"
        const val ACTION_NATIVE_PLAY = "com.lx.app.music.NATIVE_PLAY"
        const val EXTRA_COMMAND = "command"

        /** engineStart 用（2026-12-08）：false = 接手后停在暂停态。缺省 true，小组件路径不受影响。 */
        const val EXTRA_AUTOPLAY = "autoplay"

        /** engineStart 用：Dart 在场主动切引擎。失败时推 NONE 快照给 Dart 回滚，而不是 launchAppForPlay。 */
        const val EXTRA_FROM_DART = "from_dart"

        /** engineStart 用（③-A）：队列 JSON。缺省 = 单曲路径，Dart 未改时就是这条。 */
        const val EXTRA_TRACKS_JSON = "tracks_json"

        /** 强停后播放器不在时按的 next / prev / repeat / shuffle：起来之后补执行（2026-12-10）。 */
        const val EXTRA_PENDING_COMMAND = "pending_command"

        /** 2026-12-18（B 切片）：这次 ACTION_NATIVE_PLAY 是「播一首云歌」（由 Dart 的 engineStartCloud 发起）。 */
        const val EXTRA_CLOUD_START = "cloud_start"

        /** 只改模式、不该顺带出声的命令。 */
        private val MODE_COMMANDS = setOf(
            MusicNotificationBridge.CMD_REPEAT,
            MusicNotificationBridge.CMD_SHUFFLE,
        )

        /** 当前活着的实例（未运行时为 null）。刷新通知走这里。 */
        @Volatile
        private var instance: MusicPlaybackService? = null

        /** Dart 模式：确保服务在跑（不进前台，App 在前台时 startService 是允许的）。 */
        fun ensure(context: Context) {
            if (instance != null) return
            try {
                context.startService(Intent(context, MusicPlaybackService::class.java))
            } catch (e: Exception) {
                Log.w(TAG, "启动音乐服务失败: ${e.localizedMessage}")
            }
        }

        /** 原生模式：引擎不在时由小组件 / 线控拉起，本服务自己出声。 */
        fun startNative(context: Context, pendingCommand: String? = null) {
            val intent = Intent(context, MusicPlaybackService::class.java).apply {
                action = ACTION_NATIVE_PLAY
                if (pendingCommand != null) putExtra(EXTRA_PENDING_COMMAND, pendingCommand)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                // 拉不起前台服务就退回旧路径：进 App 续播，不许静默。
                Log.w(TAG, "启动原生播放失败，退回进 App: $e")
                NativePlaybackStore.setOwner(context, PlaybackOwner.NONE)
                launchAppForPlay(context)
            }
        }

        /** owner == NATIVE 时 bridge 把命令交到这里。 */
        fun nativeCommand(context: Context, cmd: String, arg: Any?) {
            val svc = instance
            if (svc?.player != null) {
                svc.handleNative(cmd, arg)
                return
            }
            // owner 是 NATIVE 但播放器不在（进程被杀过）：不能当作没发生。
            Log.w(TAG, "owner=NATIVE 但原生播放器不在，命令 $cmd 走兜底")
            when (cmd) {
                MusicNotificationBridge.CMD_TOGGLE,
                MusicNotificationBridge.CMD_PLAY -> startNative(context)
                MusicNotificationBridge.CMD_PAUSE,
                MusicNotificationBridge.CMD_STOP ->
                    NativePlaybackStore.setOwner(context, PlaybackOwner.NONE)
                // 2026-12-10：以前这四个也落进 else → 进 App（现象「强停后上下首 / 循环 / 随机进 App」）。
                // 队列已落盘，原生自己起来再执行这条命令即可。
                MusicNotificationBridge.CMD_NEXT,
                MusicNotificationBridge.CMD_PREV,
                MusicNotificationBridge.CMD_REPEAT,
                MusicNotificationBridge.CMD_SHUFFLE -> startNative(context, cmd)
                else -> {
                    NativePlaybackStore.setOwner(context, PlaybackOwner.NONE)
                    launchAppForPlay(context)
                }
            }
        }

        /**
         * 切歌（2026-12-10，队列归原生第一步）：在原生**已持有**的队列里按 trackId 跳过去，不重发队列、不 startForegroundService。
         * 返回 false = 服务 / 播放器不在，或这首不在原生队列里 —— Dart 据此回退 [engineStart] 原路径。
         * ⚠️ 用 trackId 不用下标：Dart 的 _tracks 与原生队列的下标可能因本地文件缺失而不同
         * （2026-12-18 起原生队列也含云端歌）。
         */
        fun skipTo(trackId: String): Boolean {
            val p = instance?.player ?: return false
            return p.skipToId(trackId)
        }

        /**
         * 切引擎 dart → native（② UI，2026-12-08）：先把曲目 / 位置写进 SP，再走 ACTION_NATIVE_PLAY。
         *
         * ⚠️ 失败不 launchAppForPlay：App 就在前台，`?play=1` 会触发 resumeForWidget → 又转发 play
         * → 又起原生，可能来回打转。改为推一帧 owner=NONE，Dart 据此立刻回滚。
         */
    fun engineStart(
            context: Context,
            trackId: String,
            path: String,
            title: String,
            artist: String,
            positionMs: Long,
            autoplay: Boolean,
            // ③-A：可选队列。默认 null 是为了兼容 —— MainActivity / Dart 这一笔都不改，仍走单曲。
            tracksJson: String? = null,
    ) {
        NativePlaybackStore.saveTrack(context, path, title, artist, trackId)
        // 2026-12-18：切到本地曲目就把「当前是云歌」的标记清掉（否则强停后会被误当成云歌去换票）。
        NativePlaybackStore.clearCloud(context)
        NativePlaybackStore.savePosition(context, positionMs)
            val intent = Intent(context, MusicPlaybackService::class.java).apply {
                action = ACTION_NATIVE_PLAY
                putExtra(EXTRA_AUTOPLAY, autoplay)
                putExtra(EXTRA_FROM_DART, true)
                if (!tracksJson.isNullOrBlank()) putExtra(EXTRA_TRACKS_JSON, tracksJson)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                Log.w(TAG, "engineStart 拉不起前台服务: $e")
                NativePlaybackStore.setOwner(context, PlaybackOwner.NONE)
                pushNoneSnapshot(context)
            }
        }

        /** 告诉 Dart「原生没接上」。字段与 LxNativePlayer.pushSnapshot 一致，否则 Dart tryParse 会丢包。 */
        private fun pushNoneSnapshot(context: Context) {
            MusicNotificationBridge.pushSnapshot(
                mapOf(
                    "owner" to PlaybackOwner.NONE.name,
                    "index" to -1,
                    "isPlaying" to false,
                    "positionMs" to NativePlaybackStore.lastPositionMs(context),
                    "durationMs" to 0L,
                    "trackKey" to NativePlaybackStore.lastTrackId(context),
                    "shuffle" to false,
                    "repeatMode" to "off",
                    "queueVersion" to 0,
                )
            )
        }

        /**
         * 交棒给 Dart：owner 是 NATIVE 时停掉原生、位置写盘、owner 设 DART。
         * 返回原生停下的位置；原生本来就没在放则返回 null（owner 照样设 DART）。
         */
        fun handoffToDart(context: Context): Long? {
            val wasNative = NativePlaybackStore.owner(context) == PlaybackOwner.NATIVE
            NativePlaybackStore.setOwner(context, PlaybackOwner.DART)
            if (!wasNative) return null
            val svc = instance
            val pos = svc?.releaseNative() ?: NativePlaybackStore.lastPositionMs(context)
            NativePlaybackStore.savePosition(context, pos)
            Log.i(TAG, "交棒给 Dart @${pos}ms")
            return pos
        }

        /** 让通知按 [MusicNotificationBridge] 里的最新状态重画一次。 */
        fun refresh(context: Context) {
            instance?.refreshNotification()
                ?: Log.d(TAG, "音乐服务未运行，忽略刷新")
        }

        /** 2026-12-19：Dart 把歌词设置镜像过来后，让当前浮窗 / 小组件立刻按新设置重画。 */
        fun lyricsSettingsChanged() {
            instance?.nativeLyrics?.refreshNow()
        }

        /** 2026-12-19：手动选本地歌词 / 删除 / 新导入后，让原生重读当前曲目的歌词文件。 */
        fun lyricsFilesChanged() {
            instance?.nativeLyrics?.reloadNow()
        }

        /** 用户划掉通知 / 停止播放时调用：撤通知并结束服务。 */
        fun dismiss(context: Context) {
            instance?.releaseNative()
            try {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.cancel(NOTIFICATION_ID)
            } catch (e: Exception) {
                Log.w(TAG, "撤销音乐通知失败: ${e.localizedMessage}")
            }
            try {
                context.stopService(Intent(context, MusicPlaybackService::class.java))
            } catch (e: Exception) {
                Log.w(TAG, "停止音乐服务失败: ${e.localizedMessage}")
            }
        }

        /**
         * 拉起 App 并请求续播（`?play=1` → `MusicPlayerProvider.resumeForWidget`）。
         *
         * 原生做不了的事（阶段 1 没有队列：next/prev、循环、随机、歌词）都兜底到这里，
         * 绝不做空操作。依赖 `SYSTEM_ALERT_WINDOW` 的后台启动豁免；没授权时
         * 是「点了没反应」但不会崩，日志里有 MusicControl 一行。
         */
        fun launchAppForPlay(context: Context) {
            try {
                val intent = Intent(context, MainActivity::class.java).apply {
                    // 和 `HomeWidgetLaunchIntent` 用的是同一个 Uri。
                    data = Uri.parse("lxai://music?play=1")
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                }
                context.startActivity(intent)
            } catch (e: Exception) {
                Log.w("MusicControl", "拉起 App 失败（可能缺 SYSTEM_ALERT_WINDOW）：$e")
            }
        }

        /**
         * 2026-12-18（B 方案纵向切片）：让原生从 [positionMs] 起播一首**云端**曲目。
         *
         * 与 [engineStart] 的区别：这里没有本地 path；服务拿到之后自己向 `/api/music/list`
         * 换一张新票，再交给 [LxNativePlayer.playCloud]（Media3 SimpleCache 缓存）。
         * 返回 true 只代表已发出，成败由快照（owner=NATIVE）或 onEngineError 告诉 Dart。
         */
        fun engineStartCloud(
            context: Context,
            trackId: String,
            serverId: String,
            sha256: String,
            title: String,
            artist: String,
            positionMs: Long,
            autoplay: Boolean,
        ) {
            NativePlaybackStore.saveCloudTrack(context, trackId, serverId, sha256, title, artist)
            NativePlaybackStore.savePosition(context, positionMs)
            val intent = Intent(context, MusicPlaybackService::class.java).apply {
                action = ACTION_NATIVE_PLAY
                putExtra(EXTRA_AUTOPLAY, autoplay)
                putExtra(EXTRA_FROM_DART, true)
                putExtra(EXTRA_CLOUD_START, true)
            }
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                Log.w(TAG, "engineStartCloud 拉不起前台服务: $e")
                NativePlaybackStore.setOwner(context, PlaybackOwner.NONE)
                MusicNotificationBridge.sendEngineError("拉不起原生播放服务：${e.localizedMessage}", trackId)
                pushNoneSnapshot(context)
            }
        }
    }

    private var session: MediaSessionCompat? = null

    /** 只在 owner == NATIVE 时非空。 */
    private var player: LxNativePlayer? = null

    /** 2026-12-19：native 模式下的歌词显示控制器（只在 startNativePlayback 里创建）。 */
    private var nativeLyrics: NativeLyricsController? = null

    // 2026-12-18（B 方案纵向切片）：云歌换票在后台线程做，结果回主线程处理。
    private val mainHandler = Handler(Looper.getMainLooper())
    private val cloudExecutor = Executors.newSingleThreadExecutor()
    /**
     * 异步换票 / 报错回调的代次（2026-12-19）。只在主线程读写：发起换票时 ++ 并捕获当时的值，
     * 回调回到主线程先比对；任何切歌（onTrackChanged）、新一轮播放、停止 / 释放也 ++ 让它作废。
     * 防的是：旧歌的换票结果晚到，把票套到新歌上，或者调用失败收尾把刚起播的本地歌停掉。
     */
    private var cloudRequestSeq = 0
    private var cloudRetryCount = 0
    private var cloudFromDart = false
    /** 2026-12-18（B 队列）：每首云歌各有一次重试机会，换了曲目就归零（同一首重试过一次就停）。 */
    private var cloudRetryTrackId = ""

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        MusicNotificationBridge.appContext = applicationContext
        createChannel()
        createSession()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_NATIVE_PLAY) {
            val pending = intent.getStringExtra(EXTRA_PENDING_COMMAND)
            startNativePlayback(
                // 按「循环 / 随机」拉起来的：停在暂停态，只改模式不出声。
                autoplay = intent.getBooleanExtra(EXTRA_AUTOPLAY, pending == null || pending !in MODE_COMMANDS),
                fromDart = intent.getBooleanExtra(EXTRA_FROM_DART, false),
                tracksJson = intent.getStringExtra(EXTRA_TRACKS_JSON),
                pendingCommand = pending,
                cloudStart = intent.getBooleanExtra(EXTRA_CLOUD_START, false),
            )
            return START_NOT_STICKY
        }
        // Dart 模式：通知是否显示由 bridge 里的 hasTrack 决定；没歌就什么都不画。
        if (MusicNotificationBridge.hasTrack) {
            postNotification()
        }
        // 不用 START_STICKY：被杀掉后不该自己诈尸，下一次播放会重新拉起来。
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        releaseNative()
        runCatching { cloudExecutor.shutdownNow() }
        instance = null
        try {
            session?.isActive = false
            session?.release()
        } catch (e: Exception) {
            Log.w(TAG, "释放 MediaSession 失败: ${e.localizedMessage}")
        }
        session = null
        super.onDestroy()
    }

    // ==================== 原生播放 ====================

    /** ⚠️ 顺序不能动：先填标题 → startForeground → 再建 ExoPlayer。 */
    private fun startNativePlayback(
        autoplay: Boolean = true,
        fromDart: Boolean = false,
        tracksJson: String? = null,
        pendingCommand: String? = null,
        cloudStart: Boolean = false,
    ) {
        val ctx = applicationContext
        // 2026-12-19：新一轮播放开始，上一轮还没回来的换票 / 报错回调一律作废。
        cloudRequestSeq++
        if (nativeLyrics == null) {
            nativeLyrics = NativeLyricsController(this) {
                player?.positionMs ?: NativePlaybackStore.lastPositionMs(applicationContext)
            }
        }
        // 2026-12-19：fromDart 也要覆盖队列播放路径（过去只有 !cloudStart 分支才写），
        // 否则 App 内切歌失败会拿到旧的 false，错误走「拉起 App」而不是推给界面。
        cloudFromDart = fromDart
        MusicNotificationBridge.applyState(
            hasTrack = true,
            title = NativePlaybackStore.lastTitle(ctx),
            artist = NativePlaybackStore.lastArtist(ctx),
            isPlaying = false,
            durationMs = 0L,
            positionMs = NativePlaybackStore.lastPositionMs(ctx),
            lyricsOn = NativeLyricsSettings.desktopLyricsEnabled(ctx),
        )
        startForegroundCompat()

        if (player == null) {
            player = try {
                LxNativePlayer(
                    this,
                    onStateChanged = { refreshNotification() },
                    onTicketExpired = { trackId -> onCloudTicketExpired(trackId) },
                    onPlaybackError = { message, trackId -> onNativePlaybackError(message, trackId) },
                    onTrackChanged = { cloudRequestSeq++ },
                    onSnapshot = { pos -> nativeLyrics?.onPositionChanged(pos) },
                )
            } catch (e: Exception) {
                Log.w(TAG, "创建原生播放器失败: $e")
                null
            }
            // 2026-12-10：新建的 ExoPlayer 是默认模式，而 setQueue 里的 saveQueue 会拿它覆盖 SP ——
            // 先把上次存的循环 / 随机装回去，强停后模式才不丢。
            player?.setShuffle(NativePlaybackStore.queueShuffle(ctx))
            player?.setRepeatMode(NativePlaybackStore.queueRepeat(ctx))
        }

        // 2026-12-18（B 队列）：云歌已进同一个原生队列；这里只剩老的 engineStartCloud 单曲入口
        // （Dart 不再调它）以及「落盘队列也解析不出、但 lastServerId 还在」时的单曲云歌兜底。
        cloudRetryCount = 0
        cloudRetryTrackId = NativePlaybackStore.lastTrackId(ctx)
        if (cloudStart) {
            // 正在放本地歌时切云歌：先把旧音源停掉。stop() 会把旧歌的位置写盘，
            // 所以要在它之后把 Dart 刚发来的云歌位置写回去（否则续播位置变成旧歌的）。
            val cloudPos = NativePlaybackStore.lastPositionMs(ctx)
            player?.stop()
            NativePlaybackStore.savePosition(ctx, cloudPos)
        }

        // ③-A：有队列走 setQueue；解析失败 / 全部文件不在则退回单曲，不因队列坏掉整个切换失败。
        // 2026-12-10：Dart 没带队列（小组件 / 线控冷启动）时用落盘的整份队列，不再直接退回单曲。
        val json = tracksJson ?: NativePlaybackStore.queueJson(ctx).takeIf { it.isNotBlank() }
        val parsed = json?.let {
            LxNativePlayer.parseQueue(it, NativePlaybackStore.lastTrackId(ctx))
        }
        // 2026-12-18（B 队列）：有解析得出的队列就优先用它（队列里含云歌条目）；
        // 只有连队列都解析不出时，才走老的「单曲云歌」换票兜底。
        if (cloudStart || (parsed == null && NativePlaybackStore.lastServerId(ctx).isNotBlank())) {
            cloudFromDart = fromDart
            startCloudPlayback(autoplay, fromDart, pendingCommand)
            return
        }
        val ok = if (parsed != null) {
            player?.setQueue(
                parsed.items,
                parsed.startIndex,
                NativePlaybackStore.lastPositionMs(ctx),
            ) ?: false
        } else {
            player?.playFile(
                NativePlaybackStore.lastPath(ctx),
                NativePlaybackStore.lastPositionMs(ctx),
            ) ?: false
        }

        if (ok) {
            // engineStart 且切之前是暂停：接手后停在暂停态（必须在设 owner 之前，后续 READY 帧才是 NATIVE + 暂停）。
            if (!autoplay) player?.pause()
            NativePlaybackStore.setOwner(ctx, PlaybackOwner.NATIVE)
            Log.i(TAG, "owner=NATIVE")
            player?.announceOwnerNow()
            // 强停后按的那颗键（next / prev / repeat / shuffle）在播放器就绪后补执行。
            pendingCommand?.let { handleNative(it, null) }
        } else {
            Log.w(TAG, "原生无法播放，收起前台并退回进 App")
            NativePlaybackStore.setOwner(ctx, PlaybackOwner.NONE)
            stopNativeService()
            // Dart 主动切引擎（App 在前台）：推 NONE 让 Dart 回滚，不再拉 App（见 engineStart 注释）。
            if (fromDart) pushNoneSnapshot(ctx) else launchAppForPlay(ctx)
        }
    }

    // ==================== 云歌：原生取票（B 方案纵向切片，2026-12-18） ====================

    /**
     * 原生向中继重新换票（后台线程），拿到 URL 后交给 [LxNativePlayer.playCloud]。
     *
     * 2026-12-18 B 队列后 Dart 改走 engineStart 的整份队列；这里只剩「没有可解析队列」时的单曲兜底
     * （playCloud 现在走 setQueue，只含这一首；next/prev 由队列自己决定）。
     * 失败必须走 [failNativePlayback]（onEngineError → Dart 弹错；App 不在就退回拉起 App）。
     */
    private fun startCloudPlayback(autoplay: Boolean, fromDart: Boolean, pendingCommand: String?) {
        val ctx = applicationContext
        val trackId = NativePlaybackStore.lastTrackId(ctx)
        val serverId = NativePlaybackStore.lastServerId(ctx)
        if (serverId.isBlank()) {
            failNativePlayback("没有云端曲目信息", trackId, fromDart)
            return
        }
        val seq = ++cloudRequestSeq
        cloudExecutor.execute {
            try {
                val ticket = NativeCloudTicket.fetch(ctx, serverId)
                mainHandler.post {
                    if (seq != cloudRequestSeq) return@post
                    // 2026-12-19：除了代次，再核对落盘的当前曲目仍是发起时那一首（防漏掉的切歌路径）。
                    if (NativePlaybackStore.lastTrackId(ctx) != trackId ||
                        NativePlaybackStore.lastServerId(ctx) != serverId
                    ) {
                        Log.i(TAG, "云歌换票结果已过期（当前曲目已变），丢弃：$trackId/$serverId")
                        return@post
                    }
                    val p = player
                    if (p == null) {
                        failNativePlayback("原生播放器不在", trackId, fromDart)
                        return@post
                    }
                    val ok = p.playCloud(
                        serverId = serverId,
                        sha256 = ticket.sha256,
                        url = ticket.url,
                        title = NativePlaybackStore.lastTitle(ctx),
                        artist = NativePlaybackStore.lastArtist(ctx),
                        startMs = NativePlaybackStore.lastPositionMs(ctx),
                        autoplay = autoplay,
                    )
                    if (!ok) {
                        failNativePlayback("原生云歌音源建立失败", trackId, fromDart)
                        return@post
                    }
                    cloudRetryCount = 0
                    if (!autoplay) p.pause()
                    NativePlaybackStore.setOwner(ctx, PlaybackOwner.NATIVE)
                    Log.i(TAG, "owner=NATIVE (cloud)")
                    p.announceOwnerNow()
                    pendingCommand?.let { handleNative(it, null) }
                }
            } catch (e: Exception) {
                mainHandler.post {
                    if (seq == cloudRequestSeq) {
                        failNativePlayback(e.message ?: "换票失败", trackId, fromDart)
                    }
                }
            }
        }
    }

    /** 播放器报 HTTP 401/403 时：重新换一次票，从当前位置重试一次（不无限重试）。 */
    private fun onCloudTicketExpired(errorTrackId: String) {
        val ctx = applicationContext
        val p = player ?: return
        // 2026-12-19：只处理报错这一刻仍是当前项的那一首；晚到的旧错误直接丢弃。
        val trackId = p.currentTrackId()
        if (errorTrackId.isNotBlank() && trackId != errorTrackId) {
            Log.i(TAG, "忽略过期曲目的票据失效：$errorTrackId（当前 $trackId）")
            return
        }
        val serverId = p.currentCloudServerId()
        if (serverId.isBlank()) {
            Log.i(TAG, "当前曲目不是云歌，忽略票据失效回调：$trackId")
            return
        }
        if (trackId != cloudRetryTrackId) {
            cloudRetryTrackId = trackId
            cloudRetryCount = 0
        }
        if (cloudRetryCount >= 1) {
            failNativePlayback("播放地址已过期，重新换票后仍失败", trackId, cloudFromDart)
            return
        }
        cloudRetryCount += 1
        val seq = ++cloudRequestSeq
        val pos = p.positionMs
        Log.i(TAG, "云歌票据失效，重新换票重试 @${pos}ms")
        cloudExecutor.execute {
            try {
                val ticket = NativeCloudTicket.fetch(ctx, serverId)
                mainHandler.post {
                    if (seq != cloudRequestSeq) return@post
                    // 2026-12-19：换票期间用户可能已经切歌 / 停止 —— 回来先核对还是不是那一首。
                    val cur = player
                    if (cur == null || cur.currentTrackId() != trackId ||
                        cur.currentCloudServerId() != serverId
                    ) {
                        Log.i(TAG, "换票结果已过期（当前曲目已变），丢弃：期望 $trackId/$serverId")
                        return@post
                    }
                    // 2026-12-18（B 队列）：只换当前这一条的 URL，不能 playCloud（会把整个队列压成一首）。
                    val ok = cur.retryCurrentCloudTicket(ticket.url, ticket.sha256, trackId, serverId)
                    if (!ok) failNativePlayback("重新换票后仍无法播放", trackId, cloudFromDart)
                }
            } catch (e: Exception) {
                mainHandler.post {
                    if (seq != cloudRequestSeq) return@post
                    // 失败同样只在仍属这一首时上报：用户已切歌 / 停止就不再动新会话。
                    val cur = player
                    if (cur == null || cur.currentTrackId() != trackId) {
                        Log.i(TAG, "过期换票失败已忽略：$trackId")
                        return@post
                    }
                    failNativePlayback(e.message ?: "重新换票失败", trackId, cloudFromDart)
                }
            }
        }
    }

    /**
     * 原生播放失败（云歌换票 / 本地文件 / 断网 / 解码失败等）的统一收尾。
     *
     * ⚠️ 2026-12-19：以前叫 failCloudPlayback，但本地文件出错也走这里 —— 行为本身对
     * （统一 sendEngineError / owner=NONE / 按来源推快照或拉起 App），只是名字和日志误导。
     * trackId = 这次失败所属的曲目；只有它仍是当前曲目才真的收尾 —— 晚到的异步失败
     * 不能把用户刚切过去的新歌停掉。fromDart = 这次播放是 App 在前台发起的。
     */
    private fun failNativePlayback(message: String, trackId: String, fromDart: Boolean) {
        val cur = NativePlaybackStore.lastTrackId(applicationContext)
        if (trackId.isNotBlank() && cur.isNotBlank() && cur != trackId) {
            Log.i(TAG, "忽略过期曲目的原生播放失败：$trackId（当前 $cur）$message")
            return
        }
        Log.w(TAG, "原生播放失败：$message")
        MusicNotificationBridge.sendEngineError(message, trackId)
        NativePlaybackStore.setOwner(applicationContext, PlaybackOwner.NONE)
        stopNativeService()
        if (fromDart) pushNoneSnapshot(applicationContext) else launchAppForPlay(applicationContext)
    }

    /** 播放器报了非 401/403 的错（断网 / 坏文件等）：明确报给 Dart，不自动恢复、不静默跳过。 */
    private fun onNativePlaybackError(message: String, trackId: String) {
        failNativePlayback(message, trackId, cloudFromDart)
    }

    private fun handleNative(cmd: String, arg: Any?) {
        val p = player ?: return
        when (cmd) {
            MusicNotificationBridge.CMD_TOGGLE -> p.toggle()
            MusicNotificationBridge.CMD_PLAY -> p.play()
            MusicNotificationBridge.CMD_PAUSE -> p.pause()
            MusicNotificationBridge.CMD_SEEK -> (arg as? Number)?.let { p.seek(it.toLong()) }
            MusicNotificationBridge.CMD_STOP -> {
                // 先 stop()（经 publish 推出 owner=NATIVE + isPlaying=false 的最后一帧），再交出所有权（2026-12-08）。
                // pushSnapshot 是 post 到主线程的，入队顺序 = 调用顺序，这一帧先到，Dart 能抄到「已停」；
                // 之后 stopNativeService → releaseNative 只做 release + 退前台，不再 stop / 不再推帧（2026-12-08）。
                p.stop()
                NativePlaybackStore.setOwner(applicationContext, PlaybackOwner.NONE)
                stopNativeService()
            }
            // ③-A：服务持有队列，next / prev 真切歌；到队尾只记日志不停播（见 LxNativePlayer.next）。
            MusicNotificationBridge.CMD_NEXT -> p.next()
            MusicNotificationBridge.CMD_PREV -> p.previous()
            // 2026-12-10：以前这两个落进下面的 else → 停服务进 App。带参数（App 内）按参数设；
            // 不带（小组件 / 通知栏）原生自己轮换，快照把结果带回 Dart。
            MusicNotificationBridge.CMD_REPEAT ->
                p.setRepeatMode((arg as? String) ?: p.nextRepeatName())
            MusicNotificationBridge.CMD_SHUFFLE ->
                p.setShuffle((arg as? Boolean) ?: !p.shuffleOn)
            // 「词」只有 Dart 能画浮窗：App 在就交给它，音乐不停；不在才落到下面进 App。
            MusicNotificationBridge.CMD_LYRICS ->
                if (!MusicNotificationBridge.sendToDart(cmd)) {
                    launchAppForPlay(applicationContext)
                }
            else -> {
                // 兜底：真正没被上面接走的未知命令，停下原生并进 App。
                // （历史：这段原本写「next / previous / lyrics / repeat / shuffle 原生没有队列，进 App」，
                //   ③-A 接走了 next / previous，2026-12-10 又接走了 repeat / shuffle 与 lyrics ——
                //   现在这里只剩未知命令，别再往里挂新命令的说明。）
                Log.i(TAG, "原生不支持 $cmd，停下并进 App")
                NativePlaybackStore.setOwner(applicationContext, PlaybackOwner.NONE)
                stopNativeService()
                launchAppForPlay(applicationContext)
            }
        }
    }

    /**
     * 释放播放器、退出前台。返回释放前的位置（没有播放器为 null）。
     *
     * ⚠️ 不许再调 p.stop()（2026-12-08）：调用方已经 stop 并存过位置，此时 currentPosition 已归零，
     * 再 stop 会把 SP 里的正确位置覆盖成 0。只在仍在播放时补存一次（onDestroy 被系统回收、没人先 stop 的情况）。
     */
    private fun releaseNative(): Long? {
        // 2026-12-19：释放 = 这一轮会话结束，还没回来的换票 / 报错回调一律作废（stop / 交棒 / dismiss 都走这里）。
        cloudRequestSeq++
        // 2026-12-19：原生歌词控制器跟播放器同生共死；浮窗由它收，别留到 Dart 交棒之后。
        nativeLyrics?.release()
        nativeLyrics = null
        val p = player ?: return null
        val pos = p.positionMs
        if (p.isPlaying) NativePlaybackStore.savePosition(applicationContext, pos)
        p.release()
        player = null
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        return pos
    }

    private fun stopNativeService() {
        releaseNative()
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.cancel(NOTIFICATION_ID)
        MusicNotificationBridge.isPlaying = false
        stopSelf()
    }

    private fun startForegroundCompat() {
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
        } else 0
        try {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, buildNotification(), type)
        } catch (e: Exception) {
            Log.w(TAG, "startForeground 失败: $e")
        }
    }

    // ==================== MediaSession ====================

    /**
     * 建立会话。这一个会话同时支撑四个界面：
     * 通知栏卡片、锁屏卡片、音量键浮层的"正在播放"、蓝牙耳机线控。
     */
    private fun createSession() {
        if (session != null) return
        val s = MediaSessionCompat(this, "LxAI.Music")
        s.setFlags(
            // ⚠️ 不要再另外注册一个收 ACTION_MEDIA_BUTTON 的广播 —— 那正是
            // 「按一下跳两首」的来源：系统既派发给会话、又派发给广播。
            MediaSessionCompat.FLAG_HANDLES_MEDIA_BUTTONS or
                MediaSessionCompat.FLAG_HANDLES_TRANSPORT_CONTROLS
        )
        s.setCallback(object : MediaSessionCompat.Callback() {
            override fun onPlay() = command(MusicNotificationBridge.CMD_PLAY)
            override fun onPause() = command(MusicNotificationBridge.CMD_PAUSE)
            override fun onSkipToNext() = command(MusicNotificationBridge.CMD_NEXT)
            override fun onSkipToPrevious() = command(MusicNotificationBridge.CMD_PREV)
            override fun onStop() = command(MusicNotificationBridge.CMD_STOP)
            override fun onSeekTo(pos: Long) =
                MusicNotificationBridge.sendCommand(MusicNotificationBridge.CMD_SEEK, pos)
        })
        s.setSessionActivity(openAppIntent())
        s.isActive = true
        session = s
        pushState()
    }

    private fun command(cmd: String) {
        // bridge 按 owner 分流：NATIVE 回到本服务，否则转给 Dart。
        MusicNotificationBridge.sendCommand(cmd)
    }

    /** 把当前曲目与播放进度推进会话（锁屏、蓝牙、系统浮层都读这一份）。 */
    private fun pushState() {
        val s = session ?: return
        val playing = MusicNotificationBridge.isPlaying
        val position = MusicNotificationBridge.positionMs
        val duration = MusicNotificationBridge.durationMs

        val builder = PlaybackStateCompat.Builder().setActions(
            PlaybackStateCompat.ACTION_PLAY or
                PlaybackStateCompat.ACTION_PAUSE or
                PlaybackStateCompat.ACTION_PLAY_PAUSE or
                PlaybackStateCompat.ACTION_SKIP_TO_NEXT or
                PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS or
                PlaybackStateCompat.ACTION_SEEK_TO or
                PlaybackStateCompat.ACTION_STOP
        )
        builder.setState(
            if (playing) PlaybackStateCompat.STATE_PLAYING else PlaybackStateCompat.STATE_PAUSED,
            position,
            // 给系统一个播放速率，它就能自己把进度条往前推 —— 我们不必每秒回传一次。
            if (playing) 1.0f else 0.0f
        )
        s.setPlaybackState(builder.build())

        val meta = MediaMetadataCompat.Builder()
            .putString(MediaMetadataCompat.METADATA_KEY_TITLE, MusicNotificationBridge.title)
            .putString(MediaMetadataCompat.METADATA_KEY_ARTIST, MusicNotificationBridge.artist)
            .putLong(MediaMetadataCompat.METADATA_KEY_DURATION, duration)
        s.setMetadata(meta.build())
    }

    // ==================== 通知 ====================

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "音乐播放",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "显示当前播放的歌曲与播放控制"
            setShowBadge(false)
            enableVibration(false)
            setSound(null, null)
        }
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.createNotificationChannel(channel)
    }

    /** 按钮用广播而不是直接调方法：这样 App 被划掉、进程还在时按钮依然有效。 */
    private fun controlIntent(cmd: String): PendingIntent {
        val intent = Intent(this, MusicControlReceiver::class.java).apply {
            action = ACTION_CONTROL
            putExtra(EXTRA_COMMAND, cmd)
        }
        return PendingIntent.getBroadcast(
            this,
            cmd.hashCode(),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun openAppIntent(): PendingIntent {
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        return PendingIntent.getActivity(
            this,
            0,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun dismissIntent(): PendingIntent {
        val intent = Intent(this, MusicControlReceiver::class.java).apply {
            action = ACTION_DISMISS
        }
        return PendingIntent.getBroadcast(
            this,
            1,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun refreshNotification() {
        // 2026-12-18（B 队列）：换到另一首云歌 / 本地歌时，重试计数按「每首一次」重新给。
        val currentTrackId = NativePlaybackStore.lastTrackId(applicationContext)
        if (currentTrackId != cloudRetryTrackId) {
            cloudRetryTrackId = currentTrackId
            cloudRetryCount = 0
        }
        pushState()
        if (MusicNotificationBridge.hasTrack) {
            postNotification()
        } else {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.cancel(NOTIFICATION_ID)
        }
    }

    private fun postNotification() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(NOTIFICATION_ID, buildNotification())
    }

    private fun buildNotification(): Notification {
        val playing = MusicNotificationBridge.isPlaying
        val title = MusicNotificationBridge.title.ifEmpty { "未知曲目" }
        val artist = MusicNotificationBridge.artist
        val lyricsOn = MusicNotificationBridge.lyricsOn

        // ⚠️ 通知栏**不显示歌词**（用户 2026-11-30：「通知栏不显示歌词，太挤了」）。
        // artist 常为空串（本地导入只取了 title），空正文会让人以为通知坏了，所以兜底。
        val contentText = if (artist.isNotBlank()) {
            artist
        } else {
            if (playing) "正在播放" else "已暂停"
        }

        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_music)
            .setContentTitle(title)
            .setContentText(contentText)
            .setContentIntent(openAppIntent())
            .setDeleteIntent(dismissIntent())
            .setCategory(NotificationCompat.CATEGORY_TRANSPORT)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            // 2026-12-02：划不掉，× 是唯一的清除入口（和 LG 自带播放器一样）。
            .setOngoing(true)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setVisibility(MusicNotificationBridge.lockScreenVisibility)

        // 专辑封面。解码失败就跳过 —— 一张坏图不该让整条通知不显示。
        val art = MusicNotificationBridge.artwork
        if (art != null && art.isNotEmpty()) {
            try {
                val bmp = BitmapFactory.decodeByteArray(art, 0, art.size)
                if (bmp != null) builder.setLargeIcon(bmp)
            } catch (e: Exception) {
                Log.w(TAG, "封面解码失败: ${e.localizedMessage}")
            }
        }

        builder.addAction(
            R.drawable.ic_music_prev,
            "上一首",
            controlIntent(MusicNotificationBridge.CMD_PREV)
        )
        builder.addAction(
            if (playing) R.drawable.ic_music_pause else R.drawable.ic_music_play,
            if (playing) "暂停" else "播放",
            controlIntent(if (playing) MusicNotificationBridge.CMD_PAUSE else MusicNotificationBridge.CMD_PLAY)
        )
        builder.addAction(
            R.drawable.ic_music_next,
            "下一首",
            controlIntent(MusicNotificationBridge.CMD_NEXT)
        )
        // 「词」：开关**桌面歌词浮窗**（不是让通知栏显示歌词）。
        builder.addAction(
            if (lyricsOn) R.drawable.ic_music_lyrics_on else R.drawable.ic_music_lyrics_off,
            "词",
            controlIntent(MusicNotificationBridge.CMD_LYRICS)
        )
        // 「×」：走 CMD_STOP，和划掉（setDeleteIntent）同一条路。只在展开态出现。
        builder.addAction(
            R.drawable.ic_music_close,
            "关闭",
            controlIntent(MusicNotificationBridge.CMD_STOP)
        )

        if (MusicNotificationBridge.durationMs > 0) {
            builder.setProgress(
                MusicNotificationBridge.durationMs.toInt(),
                MusicNotificationBridge.positionMs.toInt().coerceIn(
                    0,
                    MusicNotificationBridge.durationMs.toInt()
                ),
                false
            )
        }

        // 只挂 MediaStyle；收起态只放前 3 颗（compact view 最多 3 个）。
        val style = MediaStyle()
            .setMediaSession(session?.sessionToken)
            .setShowActionsInCompactView(0, 1, 2)
        builder.setStyle(style)
        return builder.build()
    }
}

/**
 * 通知按钮 / 小组件 / 划掉通知 的统一入口。
 *
 * 命令一律交给 [MusicNotificationBridge.sendCommand]，由它按 owner 分流。
 * 唯一的例外：owner 不是 NATIVE、引擎又不在时的 toggle —— 那时没人能接，
 * 由这里拉起原生播放（失败再退回进 App）。
 */
class MusicControlReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (MusicNotificationBridge.appContext == null) {
            MusicNotificationBridge.appContext = context.applicationContext
        }
        when (intent.action) {
            MusicPlaybackService.ACTION_CONTROL -> {
                val cmd = intent.getStringExtra(MusicPlaybackService.EXTRA_COMMAND) ?: return
                val owner = NativePlaybackStore.owner(context)
                if (owner != PlaybackOwner.NATIVE &&
                    cmd == MusicNotificationBridge.CMD_TOGGLE &&
                    MusicNotificationBridge.channel == null
                ) {
                    // 引擎不在：原生直接出声，界面不跳（2026-12-08 起取代 launchAppForPlay）。
                    MusicPlaybackService.startNative(context)
                } else {
                    MusicNotificationBridge.sendCommand(cmd)
                }
            }
            MusicPlaybackService.ACTION_DISMISS -> {
                // 划掉通知 = 结束这次播放：通知没了还留着声音，用户就找不到入口关它了。
                MusicNotificationBridge.sendCommand(MusicNotificationBridge.CMD_STOP)
                MusicPlaybackService.dismiss(context)
            }
            Intent.ACTION_MEDIA_BUTTON -> {
                // ⚠️ 正常走不到：Manifest 没声明 ACTION_MEDIA_BUTTON（媒体键由 MediaSession 收）。
                @Suppress("DEPRECATION")
                val event: KeyEvent? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT, KeyEvent::class.java)
                } else {
                    intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT)
                }
                if (event == null) return
                // ⚠️ 只处理按下：拒绝按下+抬起各触发一次（"按一下跳两首"）。
                if (event.action != KeyEvent.ACTION_DOWN) return
                val cmd = when (event.keyCode) {
                    KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
                    KeyEvent.KEYCODE_HEADSETHOOK -> MusicNotificationBridge.CMD_TOGGLE
                    KeyEvent.KEYCODE_MEDIA_PLAY -> MusicNotificationBridge.CMD_PLAY
                    KeyEvent.KEYCODE_MEDIA_PAUSE -> MusicNotificationBridge.CMD_PAUSE
                    KeyEvent.KEYCODE_MEDIA_NEXT -> MusicNotificationBridge.CMD_NEXT
                    KeyEvent.KEYCODE_MEDIA_PREVIOUS -> MusicNotificationBridge.CMD_PREV
                    KeyEvent.KEYCODE_MEDIA_STOP -> MusicNotificationBridge.CMD_STOP
                    else -> null
                } ?: return
                MusicNotificationBridge.sendCommand(cmd)
            }
        }
    }
}
