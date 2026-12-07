package com.lx.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.graphics.BitmapFactory
import android.os.Build
import android.os.IBinder
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import android.util.Log
import android.view.KeyEvent
import androidx.core.app.NotificationCompat
import androidx.media.app.NotificationCompat.MediaStyle

/**
 * 音乐通知栏 + 锁屏卡片 + 耳机线控。
 *
 * ## 为什么是「自己写 MediaSessionCompat」而不是 audio_service
 * 用户 2026-11-29 拍板走方案 B。理由很具体：`audio_service` 在
 * `AudioService.java:670` 里把 `.setVisibility(VISIBILITY_PUBLIC)` **写死**了，
 * App 里想改「锁屏是否显示歌词/封面」就得 fork 它；而这里只是
 * [MusicNotificationBridge.lockScreenVisibility] 一个字段。
 * 另外 Windows 端它根本不支持，而桌面歌词 / 桌面小组件都要共享同一套控制层。
 *
 * ## 为什么这个服务**不是**前台服务（很重要，别"顺手改好"）
 * 用户要求：后台保活那个通知划不掉，**音乐这个要能划掉**（原话：
 * 「我滑动通知才会消除音乐通知」）。
 * 但 Android 13 以前的系统**不允许用户滑动前台服务通知** —— 一旦这里调
 * `startForeground()`，这个通知就再也划不掉了，用户的要求直接失效
 * （他的机器是 LG V60 / Android 12）。
 * 所以这里只是一个普通已启动服务：只负责"通知长什么样"和"按钮按了告诉谁"。
 * 进程存活由 App 既有的常驻服务 [LxForegroundService] 负责 —— 音频解码在 Dart 侧
 * （just_audio），本来就不依赖本服务活着；本服务被系统回收时，通知和音频都照旧。
 *
 * ⚠️ 如果以后出现"切后台几分钟音乐断"的反馈：那是进程被回收，不是通知的问题。
 * 修法是启动媒体前台服务，代价就是 Android 12 上这个通知再也划不掉 —— 要改先跟用户确认。
 */
class MusicPlaybackService : Service() {

    companion object {
        private const val TAG = "MusicPlaybackService"

        /** 与既有两个通知刻意错开：2026 = 更新下载，2027 = 后台常驻。 */
        const val NOTIFICATION_ID = 2028
        const val CHANNEL_ID = "lx_app_music_channel"

        const val ACTION_DISMISS = "com.lx.app.music.DISMISS"
        const val ACTION_CONTROL = "com.lx.app.music.CONTROL"
        const val EXTRA_COMMAND = "command"

        /** 当前活着的实例（未运行时为 null）。刷新通知走这里。 */
        @Volatile
        private var instance: MusicPlaybackService? = null

        /** 确保服务在跑；已经在跑就什么都不做（不重复 startService）。 */
        fun ensure(context: Context) {
            if (instance != null) return
            try {
                context.startService(Intent(context, MusicPlaybackService::class.java))
            } catch (e: Exception) {
                Log.w(TAG, "启动音乐服务失败: ${e.localizedMessage}")
            }
        }

        /** 让通知按 [MusicNotificationBridge] 里的最新状态重画一次。 */
        fun refresh(context: Context) {
            instance?.refreshNotification()
                ?: Log.d(TAG, "音乐服务未运行，忽略刷新")
        }

        /** 用户划掉通知 / 停止播放时调用：撤通知并结束服务。 */
        fun dismiss(context: Context) {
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
    }

    private var session: MediaSessionCompat? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        createChannel()
        createSession()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // 通知是否显示由 bridge 里的 hasTrack 决定；没歌就什么都不画。
        if (MusicNotificationBridge.hasTrack) {
            postNotification()
        }
        // 不用 START_STICKY：这是纯界面组件，被杀掉后不该自己诈尸，
        // 下一次播放会重新 ensure() 拉起来。
        return START_NOT_STICKY
    }

    override fun onDestroy() {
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

    // ==================== MediaSession ====================

    /**
     * 建立会话。这一个会话同时支撑四个界面（用户要的"一处注册、到处可控"）：
     * 通知栏卡片、锁屏卡片、音量键浮层的"正在播放"、蓝牙耳机线控。
     */
    private fun createSession() {
        if (session != null) return
        val s = MediaSessionCompat(this, "LxAI.Music")
        s.setFlags(
            // 两个 flag 都要：
            // - HANDLES_MEDIA_BUTTONS：硬件媒体键 / 蓝牙耳机 / 车机按键由系统直接
            //   派发到这个会话（API 21+ 的规范路径）。
            // - HANDLES_TRANSPORT_CONTROLS：通知栏与锁屏上的播放控制走同一个回调。
            //
            // ⚠️ 不要再另外注册一个收 ACTION_MEDIA_BUTTON 的广播 —— 那正是
            // 「按一下跳两首」的来源：系统既派发给会话、又派发给广播。
            // 下面 MusicControlReceiver 只接通知按钮和划掉事件，不碰媒体键。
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
            // 通知栏里不要那行"XX 正在后台运行"似的提示
            setShowBadge(false)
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

    /** 用户划掉通知 → 只是把这次播放收起来（不改变"暂停不消失"这条）。 */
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
        pushState()
        if (MusicNotificationBridge.hasTrack) {
            postNotification()
        } else {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.cancel(NOTIFICATION_ID)
        }
    }

    private fun postNotification() {
        val playing = MusicNotificationBridge.isPlaying
        val title = MusicNotificationBridge.title.ifEmpty { "未知曲目" }
        val artist = MusicNotificationBridge.artist
        val lyricsOn = MusicNotificationBridge.lyricsOn

        // ⚠️ 通知栏**不显示歌词** —— 用户 2026-11-30 21:05 明确说的：
        // 「不是通知栏歌词，是桌面歌词，通知栏不显示歌词，太挤了」。
        // 所以正文只显示歌手，歌词归桌面浮窗，由下面那颗「词」按钮控制。
        //
        // 兜底不能少：`artist` 常常是空串 —— 本地导入的歌只从文件名取了 title，
        // 没填 artist（`music_library_service.dart` 的 `_titleFromPath`）。
        // 2026-11-30 真机 dumpsys 实测 `android.text` 就是空字符串，
        // 通知栏标题下面一片空白。空正文比显示"未知歌手"更糟，用户会以为通知坏了。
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
            // ⚠️ 2026-12-02 改：true = 左右划不掉，和后台运行那条通知一样。
            //
            // 用户的原话：「添加 x 就是为了音乐通知和后台运行通知一样不可滑动清除后
            // 还有其他清除按钮」。也就是说 **× 是唯一的清除入口**，划动必须失效。
            // LG 自带音乐播放器就是这个行为。
            //
            // 清除通道仍有三条，不会把自己锁死：
            //   1. 展开态最后一颗「×」→ CMD_STOP（上一条提交加的）；
            //   2. `setDeleteIntent`（某些 ROM 的「清除全部」仍可能触发它）；
            //   3. `stopPlayback()` 里主动 dismiss。
            // 三者都走同一个 stopPlayback：停声音、收通知、保留曲目和进度。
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
        // 第四颗：「词」—— 开关**桌面歌词浮窗**（不是让通知栏显示歌词）。
        // 用户 2026-11-30：「通知栏加显示歌词按钮，单一个『词』字就可以」。
        // 开着时给个高亮图标，关着时用暗的那个。
        builder.addAction(
            if (lyricsOn) R.drawable.ic_music_lyrics_on else R.drawable.ic_music_lyrics_off,
            "词",
            controlIntent(MusicNotificationBridge.CMD_LYRICS)
        )
        // 第五颗：「×」—— 清除这条通知。
        //
        // 用户 2026-12-02：「展开状态加一个 x 号，点击后清除通知，和 lg 一样」。
        // LG 的自带播放器也是这么做的：通知划不动，但展开后给一个 × 让人手动点掉。
        //
        // ⚠️ 它走的是 **CMD_STOP**（= Dart 那边的 stopPlayback），和 `setDeleteIntent`
        // （用户上滑划掉）走的是同一条路：停声音、收通知、**保留**曲目和进度，
        // 回到 App 还能接着放。两条入口给同一个结果，不会让人疑惑
        // 「点 × 和划掉为什么不一样」。
        //
        // ⚠️ 只有展开态有它 —— compact view 最多 3 颗，塞进去会挤成小点。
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

        // 只挂 MediaStyle。
        //
        // 原来这里有个 `if (lyric.isNotEmpty()) BigTextStyle else MediaStyle` ——
        // 已删除，因为通知栏不再显示歌词（用户 2026-11-30：「通知栏不显示歌词，
        // 太挤了」）。而且那个分支还有个隐患：BigTextStyle 会**盖掉** MediaStyle，
        // 一盖就丢了 MediaSession 的收起态按钮排布。
        //
        // 收起态只放前 3 颗（上一首 / 播放 / 下一首）——「词」留到展开态。
        // MediaStyle 的 compact view 最多 3 个，塞 4 个会挤成一排小点。
        val style = MediaStyle()
            .setMediaSession(session?.sessionToken)
            .setShowActionsInCompactView(0, 1, 2)
        builder.setStyle(style)

        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(NOTIFICATION_ID, builder.build())
    }
}

/**
 * 通知按钮 / 耳机线控 / 划掉通知 的统一入口。
 *
 * 全部只做一件事：把命令转给 [MusicNotificationBridge]，由 Dart 侧唯一的播放器
 * （`MusicPlayerProvider`）执行。**这里不碰播放状态**，避免出现双真相。
 */
class MusicControlReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        // ⚠️ 阶段 0 探针日志，验证完删除。
        Log.i(
            "LxProbe",
            "RECV action=${intent.action} cmd=${intent.getStringExtra(MusicPlaybackService.EXTRA_COMMAND)} " +
                "channel=${MusicNotificationBridge.channel != null} pid=${android.os.Process.myPid()}"
        )
        when (intent.action) {
            MusicPlaybackService.ACTION_CONTROL -> {
                val cmd = intent.getStringExtra(MusicPlaybackService.EXTRA_COMMAND) ?: return
                // 「播放/暂停」是唯一可能来自**桌面小组件**的命令，而那时
                // App 可能根本没在跑（广播只能送到活着的进程 —— 发了就是石沉大海，
                // 用户看到的是"点了没反应"且日志里一条错都没有）。
                //
                // 所以这里分两种情况（2026-12-01 用户反馈后改）：
                //
                //   ① App 在跑（MethodChannel 已就绪）→ **只控制播放，不跳转**。
                //      用户原话：「小组件点击播放暂停会进 app」—— 上一版无条件
                //      拉起 App，App 在跑时也把他切走了。
                //   ② App 没跑 → 拉起 App 并带 `?play=1`，由 Dart 侧续播
                //      （`MusicPlayerProvider.resumeForWidget`）。
                //
                // ⚠️ ② 依赖 `SYSTEM_ALERT_WINDOW`：Android 10 起禁止后台启动
                // Activity，但持有这个特殊权限的应用是例外之一。manifest 里已声明，
                // 而且桌面歌词功能本来就要用它，所以正常情况下用户已授权。
                // 万一没授权，`startActivity` 会被拦 —— 那时是"点了没反应"，
                // 不会崩，也不会误跳。
                if (cmd == MusicNotificationBridge.CMD_TOGGLE &&
                    MusicNotificationBridge.channel == null
                ) {
                    // ⚠️ 阶段 0 探针：先试原生前台服务出声，失败再回退拉起 App。验证完恢复原样。
                    try {
                        androidx.core.content.ContextCompat.startForegroundService(
                            context,
                            Intent(context, ProbePlaybackService::class.java)
                        )
                        Log.i("LxProbe", "FGS_REQUESTED")
                    } catch (e: Exception) {
                        Log.e("LxProbe", "FGS_REQUEST_FAILED class=${e.javaClass.name} msg=${e.message}")
                        launchAppForPlay(context)
                    }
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
                // ⚠️ 正常情况下走不到这里：Manifest 里这个 receiver **没有**声明
                // ACTION_MEDIA_BUTTON（媒体键由上面的 MediaSession 直接收）。
                // 保留分支只是为了让"哪天有人把 filter 加回去"时行为可预期，
                // 而不是静默变成双击。
                @Suppress("DEPRECATION")
                val event: KeyEvent? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT, KeyEvent::class.java)
                } else {
                    intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT)
                }
                if (event == null) return
                if (event.action != KeyEvent.ACTION_DOWN) return
                // ⚠️ 只处理按下：拒绝按下+抬起各触发一次（那是"按一下跳两首"的来源）。
                when (event.keyCode) {
                    KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
                    KeyEvent.KEYCODE_HEADSETHOOK -> MusicNotificationBridge.sendCommand(
                        MusicNotificationBridge.CMD_TOGGLE
                    )
                    KeyEvent.KEYCODE_MEDIA_PLAY -> MusicNotificationBridge.sendCommand(
                        MusicNotificationBridge.CMD_PLAY
                    )
                    KeyEvent.KEYCODE_MEDIA_PAUSE -> MusicNotificationBridge.sendCommand(
                        MusicNotificationBridge.CMD_PAUSE
                    )
                    KeyEvent.KEYCODE_MEDIA_NEXT -> MusicNotificationBridge.sendCommand(
                        MusicNotificationBridge.CMD_NEXT
                    )
                    KeyEvent.KEYCODE_MEDIA_PREVIOUS -> MusicNotificationBridge.sendCommand(
                        MusicNotificationBridge.CMD_PREV
                    )
                    KeyEvent.KEYCODE_MEDIA_STOP -> MusicNotificationBridge.sendCommand(
                        MusicNotificationBridge.CMD_STOP
                    )
                    else -> Unit
                }
            }
        }
    }

    /**
     * App 没在跑时，从小组件的播放键把 App 拉起来并请求续播。
     *
     * 为什么不能只发广播：广播**只能送到活着的进程**。App 没起时那颗键发出去
     * 就是石沉大海 —— 用户看到"点了没反应"，日志里连一条错都没有
     * （用户 2026-12-01 00:24 的原话：「因为放音乐需要 app 运行，
     * 没运行点小组件播放没反应，所以才需要点击播放能唤醒 app」）。
     *
     * ⚠️ Android 10 起默认禁止后台启动 Activity，而 BroadcastReceiver
     * 这时就在后台。例外之一是应用持有 `SYSTEM_ALERT_WINDOW` ——
     * manifest 里已声明，且桌面歌词本来就要用它，所以正常情况下已有授权。
     * 没授权的话这里会抛（或被系统静默拦下），表现为"点了没反应"，
     * **不会崩、也不会误跳到别的页面**。
     */
    private fun launchAppForPlay(context: Context) {
        try {
            val intent = Intent(context, MainActivity::class.java).apply {
                // 和 `HomeWidgetLaunchIntent` 用的是同一个 Uri，
                // 这样 `WidgetDeepLinkService` 无论从哪条路进来都认得出。
                data = Uri.parse("lxai://music?play=1")
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP
                )
            }
            context.startActivity(intent)
        } catch (e: Exception) {
            Log.w("MusicControl", "从小组件拉起 App 失败（可能缺 SYSTEM_ALERT_WINDOW）：$e")
        }
    }
}