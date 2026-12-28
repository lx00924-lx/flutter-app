package com.lx.app

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer
import java.nio.charset.Charset
import java.nio.charset.CodingErrorAction

class MainActivity: FlutterActivity() {
    private val CHANNEL = "com.lx.app/app_launcher"
    private val MUSIC_CHANNEL = "com.lx.app/music_notification"
    private val LYRICS_CHANNEL = "com.lx.app/desktop_lyrics"
    private val NOTIFICATION_CHANNEL_ID = "lx_app_update_channel"
    private val NOTIFICATION_ID = 2026
    private val NOTIFICATION_PERMISSION_REQUEST_CODE = 1002
    private val STORAGE_PERMISSION_REQUEST_CODE = 1003

    /**
     * 提供【缓存复用的】FlutterEngine：
     * - 引擎存放在 FlutterEngineCache 中，跨 Activity 生命周期存活；
     * - 配合 shouldDestroyEngineWithHost() = false，划掉任务栏销毁 Activity 后
     *   Dart isolate 不会被销毁，SyncService 的中继轮询与 WebSocket 得以继续运行；
     * - Activity 重建（如从后台回来）时直接复用同一个引擎，状态不丢、也不会重复初始化。
     */
    override fun provideFlutterEngine(context: android.content.Context): FlutterEngine {
        FlutterEngineCache.getInstance().get(LxEngine.MAIN_ENGINE_ID)?.let { return it }
        val engine = FlutterEngine(context)
        engine.dartExecutor.executeDartEntrypoint(
            io.flutter.embedding.engine.dart.DartExecutor.DartEntrypoint.createDefault()
        )
        setupMethodChannel(engine)
        setupMusicChannel(engine)
        setupLyricsChannel(engine)
        FlutterEngineCache.getInstance().put(LxEngine.MAIN_ENGINE_ID, engine)
        return engine
    }

    /** 宿主销毁时不销毁引擎，交由常驻前台服务维持。 */
    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        setupMethodChannel(flutterEngine)
        setupMusicChannel(flutterEngine)
        setupLyricsChannel(flutterEngine)
    }

    /**
     * 音乐通知栏的双向通道。
     *
     * 两边各管一半，谁都不要越界：
     * - Dart → 原生：`updateState`（换歌/暂停/进度）、`dismiss`、`setLockScreenVisible`；
     * - 原生 → Dart：`onMusicCommand`（通知栏按钮、锁屏、蓝牙耳机线控）。
     *
     * 状态本身**只存在 Dart 侧**（`MusicPlayerProvider`）。原生不存一份播放状态，
     * 只存"要画成什么样"的显示快照 —— 否则会出现「通知栏显示在放、其实没声音」。
     * （2026-12-08 补：以上是 engine=dart 时的分工；engine=native 时真相在服务里，
     * Dart 的 updateState / savePosition 一律不写显示字段、不写位置。）
     */
    private fun setupMusicChannel(flutterEngine: FlutterEngine) {
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MUSIC_CHANNEL)
        // 交给中转站：服务与广播都只认它，不直接碰这个 channel 实例
        // （App 重启后引擎换了，channel 也跟着换，中转站里的引用要同步更新）。
        MusicNotificationBridge.channel = channel
        MusicNotificationBridge.appContext = applicationContext

        channel.setMethodCallHandler { call, result ->
            // 交棒（2026-12-08，C1 阶段 1）：engine=dart 时，Dart 调进来就意味着 Dart 活着并接管，
            // owner 一律设回 DART；原先是 NATIVE 就先停原生、位置写盘，再往下走。
            // （2026-12-08 修正：原先是「任何一次调进来都交棒」。engine=native 时 Dart 仍活着、仍会 sync，
            // 无条件交棒会让每次 sync 把 owner 抢回 DART 并停掉原生 —— 引擎开关等于每次被重置。）
            // ⚠️ 必须在写 bridge 显示字段之前做 —— 否则冷启动时 Dart 的第一次 sync
            // 会和还在出声的原生抢着改通知。判据只看 owner，不看 isPlaying。
            // savePosition 也不交棒：它只是 Dart 定时报位置，不能因此停掉正在出声的原生。
            // setEngineMode 也不交棒：切引擎的交接顺序由 Dart 侧控制。
            // engineStart 同理（2026-12-08）：它就是「让原生接手」，交棒会把刚起来的原生立刻停掉。
            val engineNative =
                NativePlaybackStore.engineMode(this) == NativePlaybackStore.ENGINE_NATIVE
            val handoffPos: Long? =
                if (engineNative ||
                    call.method == "isSupported" ||
                    call.method == "savePosition" ||
                    call.method == "setEngineMode" ||
                    call.method == "getEngineMode" ||
                    call.method == "engineCommand" ||
                    call.method == "engineStart" ||
                    // engineSkipTo（2026-12-10）同理：原生队列内切歌，交棒会把正在放的原生停掉。
                    call.method == "engineSkipTo" ||
                    // 2026-12-18（B 切片）：云歌起点 + 登录态同步，都不是「Dart 来接管播放」。
                    call.method == "engineStartCloud" ||
                    call.method == "setNativeAuth" ||
                    // 2026-12-18（B 缓存合并）：读快照 / 清缓存 / 压上限也都不是「Dart 来接管播放」。
                    call.method == "getNativeMusicCacheSnapshot" ||
                    call.method == "clearNativeMusicCache" ||
                    call.method == "enforceNativeMusicCacheCap") null
                else MusicPlaybackService.handoffToDart(this)
            when (call.method) {
                "isSupported" -> result.success(true)
                "updateState" -> {
                    if (engineNative) {
                        // engine=native：显示字段归服务，Dart 不许写（不 saveTrack / savePosition /
                        // applyState / ensure / refresh / dismiss）。返回 true 而不是 Map：
                        // Dart 收到 Map 会走「交棒返回值不完整」WARN，每次 sync 刷一条假警报。
                        android.util.Log.w("MusicChannel", "拒绝 Dart 写显示字段（engine=native）")
                        result.success(true)
                        return@setMethodCallHandler
                    }
                    val hasTrack = call.argument<Boolean>("hasTrack") ?: false
                    // 只有 Android 本地曲目会带 path（真实磁盘路径）；云端 / 回环地址一律不传。
                    // 连同标题一起存：强停后原生只剩这些，通知不能一片空白。
                    val path = call.argument<String>("path") ?: ""
                    if (hasTrack && path.isNotBlank()) {
                        NativePlaybackStore.saveTrack(
                            this,
                            path,
                            call.argument<String>("title") ?: "",
                            call.argument<String>("artist") ?: "",
                            // 快照 trackKey 用 track.id，不用 path（2026-12-08）。
                            trackId = call.argument<String>("trackId") ?: "",
                        )
                        // 交棒那一轮不写：Dart 冷启动第一次报的位置通常是 0，会盖掉原生刚存的位置。
                        if (handoffPos == null) {
                            NativePlaybackStore.savePosition(
                                this,
                                (call.argument<Number>("positionMs") ?: 0).toLong(),
                            )
                        }
                    }
                    MusicNotificationBridge.applyState(
                        hasTrack = hasTrack,
                        title = call.argument<String>("title") ?: "",
                        artist = call.argument<String>("artist") ?: "",
                        isPlaying = call.argument<Boolean>("isPlaying") ?: false,
                        durationMs = (call.argument<Number>("durationMs") ?: 0).toLong(),
                        positionMs = (call.argument<Number>("positionMs") ?: 0).toLong(),
                        // 封面以 ByteArray 过通道（Dart 那边传 Uint8List）。
                        // 解析失败/没传都当"没有封面"，不影响通知本身。
                        artwork = call.argument<ByteArray>("artwork"),
                    )
                    if (hasTrack) {
                        // 先 ensure（服务没跑就拉起来），再刷新。顺序不能反：
                        // 服务不在时 refresh 是空操作，通知就永远不会出现。
                        MusicPlaybackService.ensure(this)
                        MusicPlaybackService.refresh(this)
                    } else {
                        MusicPlaybackService.dismiss(this)
                    }
                    // 交棒时把原生停下的位置回给 Dart，由它从同一秒接着放。
                    result.success(
                        // handoffPath：让 Dart 按路径认出原生放的是哪一首，不靠「正常情况下 lastId 对得上」。
                        if (handoffPos != null) mapOf(
                            "handoffPositionMs" to handoffPos,
                            "handoffPath" to NativePlaybackStore.lastPath(this),
                        ) else true
                    )
                }
                "savePosition" -> {
                    if (engineNative) {
                        // false = engine=native 时刻意不写盘（位置以原生真实位置为准，
                        // 不许被 Dart 自己算的位置覆盖），**不是写失败**。
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    // Dart 播放时每秒报一次。只写存储、不碰 bridge、不刷新通知（否则通知会闪）。
                    // 强停不走任何回调，续播只能靠这里最后一次写入的值。
                    NativePlaybackStore.savePosition(
                        this,
                        (call.argument<Number>("positionMs") ?: 0).toLong(),
                        async = true,
                    )
                    result.success(true)
                }
                "setLyricsOn" -> {
                    // 「词」按钮的开/关状态。只影响那颗按钮的图标，不影响正文。
                    MusicNotificationBridge.applyLyricsOn(
                        on = call.argument<Boolean>("on") ?: false,
                    )
                    MusicPlaybackService.refresh(this)
                    result.success(true)
                }
                "dismiss" -> {
                    MusicNotificationBridge.clear()
                    MusicPlaybackService.dismiss(this)
                    result.success(true)
                }
                "setLockScreenVisible" -> {
                    val visible = call.argument<Boolean>("visible") ?: true
                    // 锁屏可见性只有两档够用：PUBLIC 显示歌名，SECRET 只显示"正在播放"。
                    // 不提供 PRIVATE（那在锁屏上仍然显示歌名，语义反而更绕）。
                    MusicNotificationBridge.lockScreenVisibility =
                        if (visible) NotificationCompat.VISIBILITY_PUBLIC
                        else NotificationCompat.VISIBILITY_SECRET
                    MusicPlaybackService.refresh(this)
                    result.success(true)
                }
                "getEngineMode" -> {
                    // Dart 启动时读一次进内存缓存；真相仍在原生 SP。
                    result.success(NativePlaybackStore.engineMode(this))
                }
                "engineCommand" -> {
                    // engine=native 时 App 界面按钮的遥控转发（2026-12-08）。命令值沿用 CMD_*，不另起一套。
                    val cmd = call.argument<String>("command") ?: ""
                    if (cmd.isBlank()) {
                        result.success(false)
                    } else {
                        MusicPlaybackService.nativeCommand(this, cmd, call.argument<Any>("arg"))
                        result.success(true)
                    }
                }
                "engineStart" -> {
                    // 切引擎 dart → native（② UI，2026-12-08）：6 个参数分开传，不走 engineCommand 的 Any 参数塞 Map。
                    // 返回 true 只代表「已发出」；成败由快照 owner=NATIVE / NONE 告诉 Dart。
                    val path = call.argument<String>("path") ?: ""
                    val tracksJson = call.argument<String>("tracksJson")
                    // 2026-12-18 真机（B 队列）：云歌字段在 tracksJson 里（url/serverId/sha256），
                    // path 本来就为空。之前一刀切按 path 判空，Dart 点云歌永远被这里回 false，
                    // 界面显示「原生播放引擎没有响应」。有队列就放行，由服务按队列解析云歌。
                    if (path.isBlank() && tracksJson.isNullOrBlank()) {
                        result.success(false)
                    } else {
                        MusicPlaybackService.engineStart(
                            this,
                            trackId = call.argument<String>("trackId") ?: "",
                            path = path,
                            title = call.argument<String>("title") ?: "",
                            artist = call.argument<String>("artist") ?: "",
                            positionMs = (call.argument<Number>("positionMs") ?: 0).toLong(),
                            autoplay = call.argument<Boolean>("autoplay") ?: true,
                            // ③-B：队列 JSON，缺省 null = 单曲路径（服务内 parseQueue 失败也退回单曲）。
                            tracksJson = tracksJson,
                        )
                        result.success(true)
                    }
                }
                "engineSkipTo" -> {
                    // 队列归原生第一步（2026-12-10）：只传 trackId，在原生已持有的队列里切。
                    // false = 播放器不在 / 不在队列里，Dart 回退 engineStart 重发整份队列。
                    val id = call.argument<String>("trackId") ?: ""
                    result.success(id.isNotBlank() && MusicPlaybackService.skipTo(id))
                }
                "engineStartCloud" -> {
                    // 2026-12-18（B 切片）：native 引擎下播一首云端曲目（原生自己换票 + SimpleCache）。
                    // 返回 true 只代表「已发出」，成败看快照 owner=NATIVE 或 onEngineError。
                    val serverId = call.argument<String>("serverId") ?: ""
                    val trackId = call.argument<String>("trackId") ?: ""
                    if (serverId.isBlank() || trackId.isBlank()) {
                        result.success(false)
                    } else {
                        MusicPlaybackService.engineStartCloud(
                            this,
                            trackId = trackId,
                            serverId = serverId,
                            sha256 = call.argument<String>("sha256") ?: "",
                            title = call.argument<String>("title") ?: "",
                            artist = call.argument<String>("artist") ?: "",
                            positionMs = (call.argument<Number>("positionMs") ?: 0).toLong(),
                            autoplay = call.argument<Boolean>("autoplay") ?: true,
                        )
                        result.success(true)
                    }
                }
                "setNativeAuth" -> {
                    // 2026-12-18：Dart 把登录态（用户名 + clientSessionId）同步给原生，供云歌换票用。
                    // 只存这两样 + baseUrl/deviceType；绝不存密码。
                    NativePlaybackStore.setNativeAuth(
                        this,
                        userId = call.argument<String>("userId") ?: "",
                        sessionId = call.argument<String>("clientSessionId") ?: "",
                        baseUrl = call.argument<String>("baseUrl") ?: "",
                        deviceType = call.argument<String>("deviceType") ?: "mobile",
                        cacheCapMb = (call.argument<Number>("cacheCapMb") ?: 512).toInt(),
                    )
                    result.success(true)
                }
                "getNativeMusicCacheSnapshot" -> {
                    // 2026-12-18（B 缓存合并）：key（带 music: 前缀）→ 已缓存字节数。
                    result.success(NativeMusicCache.snapshot(this))
                }
                "clearNativeMusicCache" -> {
                    // 保留正在播放那首：Dart 传它的完整 cache key。
                    result.success(
                        NativeMusicCache.clearAll(this, call.argument<String>("keepKey"))
                    )
                }
                "enforceNativeMusicCacheCap" -> {
                    val capMb = (call.argument<Number>("capMb") ?: 0).toInt()
                    val capBytes = if (capMb <= 0) 0L else capMb.toLong() * 1024L * 1024L
                    result.success(
                        NativeMusicCache.enforceCap(
                            this, capBytes, call.argument<String>("keepKey")
                        )
                    )
                }
                "setEngineMode" -> {
                    // 用户意图的唯一来源是 Dart；原生只读（见 NativePlaybackStore.engineMode）。
                    NativePlaybackStore.setEngineMode(
                        this,
                        call.argument<String>("mode") ?: NativePlaybackStore.ENGINE_DART,
                    )
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * 桌面歌词浮窗的通道。
     *
     * Dart → 原生：`isSupported`（有没有悬浮窗权限）、`show`、`update`、
     * `hide`、`setTextScale`、`setColor`、`requestPermission`（跳系统设置页）。
     *
     * 这里**不做节流**：Dart 侧只在"换行"时推 update（`LyricsView` 那个
     * 只在换行才滚的判据同一个思路），所以一秒最多几次，不需要再压。
     * 位置推进完全由原生 Text 自己显示，不涉及这里。
     */
    private fun setupLyricsChannel(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, LYRICS_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isSupported" -> result.success(DesktopLyrics.canShow(this))
                    "requestPermission" -> {
                        // 悬浮窗权限只能跳系统页让用户手动开 —— 它不在运行时
                        // 权限模型里，没有 requestPermissions() 那条路。
                        try {
                            val intent = Intent(
                                Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                Uri.parse("package:$packageName")
                            )
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("NO_SETTINGS", e.localizedMessage, null)
                        }
                    }
                    "show" -> {
                        val text = call.argument<String>("text") ?: ""
                        val next = call.argument<String>("next") ?: ""
                        DesktopLyrics.show(this, text, next)
                        result.success(DesktopLyrics.isShowing)
                    }
                    "update" -> {
                        DesktopLyrics.update(
                            call.argument<String>("text") ?: "",
                            call.argument<String>("next") ?: ""
                        )
                        result.success(true)
                    }
                    "hide" -> {
                        DesktopLyrics.hide()
                        result.success(true)
                    }
                    "setTextScale" -> {
                        DesktopLyrics.setTextScale(
                            (call.argument<Number>("percent") ?: 100).toInt()
                        )
                        result.success(true)
                    }
                    "setColor" -> {
                        // Dart 的 ARGB 常量是 0xFFFFFFFF（4294967295）→ 走 Int64；必须按 Number 读，
                        // 原来 argument<Int> 会 ClassCastException，颜色设置其实一直没落到原生。
                        DesktopLyrics.setColor(
                            (call.argument<Number>("color") ?: 0xFFFFFFFFL).toLong().toInt()
                        )
                        result.success(true)
                    }
                    // 2026-12-19：native 歌词的显示设置镜像（强停后服务读得到）。
                    "syncNativeSettings" -> {
                        val changed = NativeLyricsSettings.applyFromDart(
                            this,
                            widgetLyricEnabled = call.argument<Boolean>("widgetLyricEnabled") ?: false,
                            desktopLyricsEnabled = call.argument<Boolean>("desktopLyricsEnabled") ?: false,
                            textScale = (call.argument<Number>("textScale") ?: 100).toInt(),
                            color = (call.argument<Number>("color") ?: 0xFFFFFFFFL).toLong().toInt(),
                        )
                        MusicNotificationBridge.applyLyricsOn(
                            NativeLyricsSettings.desktopLyricsEnabled(this)
                        )
                        MusicPlaybackService.refresh(this)
                        if (changed) MusicPlaybackService.lyricsSettingsChanged()
                        result.success(true)
                    }
                    // Dart 的 Hive 存了用户手动选的本地歌词路径；原生没有 Hive，镜像成小 JSON。
                    "setLocalLyricPaths" -> {
                        val raw = call.argument<Map<*, *>>("paths")
                        val paths = HashMap<String, String>()
                        if (raw != null) {
                            for ((k, v) in raw) {
                                if (k is String && v is String && k.isNotBlank() && v.isNotBlank()) {
                                    paths[k] = v
                                }
                            }
                        }
                        if (NativeLyricsSettings.setLocalPaths(this, paths)) {
                            MusicPlaybackService.lyricsFilesChanged()
                        }
                        result.success(true)
                    }
                    "reloadLyrics" -> {
                        MusicPlaybackService.lyricsFilesChanged()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun setupMethodChannel(flutterEngine: FlutterEngine) {
        createNotificationChannel()

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                // 只给 App 内「检查更新 / 下载更新包」用（2026-12-20 选项 A）：
                // Dart HttpClient 不会自己读 Android 的 Wi-Fi HTTP 代理，这里把系统当前
                // 代理地址（host:port；没开返回 null）交出去，只命中 GitHub 域名才使用。
                "getSystemHttpProxy" -> {
                    result.success(systemHttpProxyAddress())
                }
                // 歌词 GBK/GB18030 兜底解码（#75）：Dart 没有 GBK 码表，用系统自带
                // 编码库解；只读字节，不写文件。失败返回 null，由 Dart 明确报错。
                "decodeGbkBytes" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    result.success(if (bytes == null) null else decodeGbkBytes(bytes))
                }
                // 新鲜定位（#78，2026-12-25）：无 GMS/室内无 GPS 的机器上 geolocator 只等
                // GPS_PROVIDER；这里同时问全部系统 provider，拿网络定位兜底。
                "getFreshLocation" -> {
                    val timeoutMs = call.argument<Number>("timeoutMs")?.toLong() ?: 12000L
                    FreshLocation.fetch(applicationContext, timeoutMs) { loc ->
                        result.success(loc)
                    }
                }
                // 定位失败后取系统定位模式（只读）：区分「仅设备」和普通超时，
                // 见 FreshLocation.currentLocationMode。读不到返回 -1，Dart 侧按未知原因处理。
                "getLocationMode" -> {
                    result.success(FreshLocation.currentLocationMode(applicationContext))
                }
                "requestNotificationPermission" -> {
                    val granted = requestNotificationPermissionIfNeeded()
                    result.success(granted)
                }
                "checkNotificationPermission" -> {
                    val granted = isNotificationPermissionGranted()
                    result.success(granted)
                }
                "openUrl" -> {
                    val url = call.argument<String>("url")
                    if (!url.isNullOrEmpty()) {
                        try {
                            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
                            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("OPEN_FAILED", e.localizedMessage, null)
                        }
                    } else {
                        result.error("INVALID_URL", "URL is null or empty", null)
                    }
                }
                "showDownloadNotification" -> {
                    val progress = call.argument<Int>("progress") ?: 0
                    val max = call.argument<Int>("max") ?: 100
                    val title = call.argument<String>("title") ?: "正在下载安装包"
                    val content = call.argument<String>("content") ?: "$progress%"
                    updateProgressNotification(progress, max, title, content)
                    result.success(true)
                }
                "completeDownloadNotification" -> {
                    val title = call.argument<String>("title") ?: "下载完成"
                    val content = call.argument<String>("content") ?: "点击立即安装新版本"
                    val apkPath = call.argument<String>("apkPath") ?: ""
                    completeNotification(title, content, apkPath)
                    result.success(true)
                }
                "cancelNotification" -> {
                    cancelNotification()
                    result.success(true)
                }
                "installApk" -> {
                    val apkPath = call.argument<String>("apkPath")
                    if (!apkPath.isNullOrEmpty()) {
                        val success = triggerInstallApk(apkPath)
                        result.success(success)
                    } else {
                        result.error("INVALID_PATH", "APK path is null or empty", null)
                    }
                }
                "startKeepAliveService" -> {
                    setKeepAliveFlag(true)
                    val granted = requestNotificationPermissionIfNeeded()
                    LxForegroundService.start(this)
                    // granted=false 表示正在向用户申请通知权限，服务仍已拉起
                    result.success(granted)
                }
                "stopKeepAliveService" -> {
                    setKeepAliveFlag(false)
                    LxForegroundService.stop(this)
                    result.success(true)
                }
                "isKeepAliveRunning" -> {
                    result.success(isServiceRunning(LxForegroundService::class.java))
                }
                "isIgnoringBatteryOptimizations" -> {
                    result.success(isIgnoringBatteryOptimizations())
                }
                "requestIgnoreBatteryOptimizations" -> {
                    requestIgnoreBatteryOptimizationsInternal()
                    // 该操作会跳转系统弹窗，返回值不代表用户已同意，仅表示已发起请求
                    result.success(true)
                }
                "openAppSettings" -> {
                    // 打开本应用的系统详情页：用户可以在这里手动允许「后台数据」、
                    // 开启自启动等 —— 这些开关没有公开 API，只能引导用户去点。
                    try {
                        val intent = Intent(
                            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            Uri.parse("package:$packageName")
                        )
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("OPEN_FAILED", e.localizedMessage, null)
                    }
                }
                "openBatteryOptimizationSettings" -> {
                    // 部分机型（如国产 ROM）没有上方的直接授权弹窗，退回电池优化列表页
                    try {
                        val intent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("OPEN_FAILED", e.localizedMessage, null)
                    }
                }
                "saveImageToGallery" -> {
                    // 长按图片「保存到相册」（2026-11-27）。
                    // 优先用 path（本地原图，画质无损）；没有原图时用 bytes
                    // （App 里那份缩略图 base64 解出来的字节）—— 有总比没有好，
                    // 但一定要如实告诉调用方存的是哪一种。
                    val path = call.argument<String>("path")
                    val bytes = call.argument<ByteArray>("bytes")
                    val fileName = call.argument<String>("fileName")
                    // Android 9 及以下写公共目录要存储权限。申请必须发生在 UI 线程
                    // （ActivityCompat.requestPermissions 不能从工作线程调），
                    // 所以先在这里挡一道，缺权限就直接如实返回、不起后台线程。
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q &&
                        checkSelfPermission(android.Manifest.permission.WRITE_EXTERNAL_STORAGE) !=
                        PackageManager.PERMISSION_GRANTED
                    ) {
                        ActivityCompat.requestPermissions(
                            this,
                            arrayOf(android.Manifest.permission.WRITE_EXTERNAL_STORAGE),
                            STORAGE_PERMISSION_REQUEST_CODE
                        )
                        result.error(
                            "NEED_PERMISSION",
                            "需要存储权限：已弹出授权请求，允许后再长按保存一次",
                            null
                        )
                    } else {
                        Thread {
                            try {
                                val saved = saveImageToGallery(path, bytes, fileName)
                                runOnUiThread { result.success(saved) }
                            } catch (e: Exception) {
                                runOnUiThread {
                                    result.error("SAVE_FAILED", e.localizedMessage ?: "保存失败", null)
                                }
                            }
                        }.start()
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * 读取当前系统 HTTP 代理（只读，不改设置）。
     *
     * ① 先看当前活动网络（ConnectivityManager → LinkProperties.httpProxy）——
     *    Wi‑Fi 设置里填的代理、部分代理工具设置的网络级代理走这里；
     * ② 再兜底 Settings.Global 的 `http_proxy`（有些工具只改这个全局项）。
     * 读不到/格式不对返回 null，由 Dart 侧按直连处理（读不到代理不该让更新失败）。
     * 不限 Android 版本，现有 minSdk 24 上 API 均可用。
     */
    private fun systemHttpProxyAddress(): String? {
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            val network = cm?.activeNetwork
            val proxyInfo = if (network != null) cm?.getLinkProperties(network)?.httpProxy else null
            val host = proxyInfo?.host?.trim()
            val port = proxyInfo?.port ?: 0
            if (!host.isNullOrEmpty() && port in 1..65535) return "$host:$port"
        } catch (_: Exception) {
            // 某些 ROM 上拿 LinkProperties 可能抛 SecurityException；继续兜底
        }
        try {
            return normalizeHttpProxyAddress(
                Settings.Global.getString(contentResolver, "http_proxy")
            )
        } catch (_: Exception) {
            return null
        }
    }

    private fun normalizeHttpProxyAddress(raw: String?): String? {
        var value = raw?.trim().orEmpty()
        if (value.isEmpty()) return null
        if (value.equals("null", true) || value.equals("direct", true) ||
            value.equals("default", true) || value == ":0") return null
        if (value.startsWith("http://", true)) value = value.substring(7)
        else if (value.startsWith("https://", true)) value = value.substring(8)
        val slash = value.indexOf('/')
        if (slash >= 0) value = value.substring(0, slash)
        value = value.trim()
        val sep = value.lastIndexOf(':')
        if (sep <= 0 || sep == value.length - 1) return null
        val host = value.substring(0, sep).trim()
        val port = value.substring(sep + 1).toIntOrNull() ?: return null
        if (host.isEmpty() || host.any { it.isWhitespace() } || port !in 1..65535) return null
        return "$host:$port"
    }

    /** GBK 的超集 GB18030；遇到非法字节返回 null，不替调用方吞成乱码。 */
    private fun decodeGbkBytes(bytes: ByteArray): String? {
        if (bytes.isEmpty()) return null
        return try {
            Charset.forName("GB18030").newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes))
                .toString()
        } catch (_: Exception) {
            null
        }
    }

    /**
     * 把一张图片写进系统相册（Pictures/LxAI/），返回相册里看到的文件名。
     *
     * 为什么不落一个临时文件再让相册去扫：Android 10 起有 [MediaStore] 的
     * IS_PENDING 机制，能保证"写一半就被相册看到"的坏图不会出现在相册里，
     * 而且不需要任何存储权限。所以优先走这条路。
     *
     * 传进来的东西有两种：
     * - [path]：本机原图（`cache/images/gallery_*.jpg`）—— 直接搬字节，画质无损；
     * - [bytes]：没有原图时 App 手里那份缩略图字节。
     * 两者都没有才报错，绝不静默返回成功。
     */
    private fun saveImageToGallery(path: String?, bytes: ByteArray?, fileName: String?): String {
        val data: ByteArray
        if (!path.isNullOrEmpty()) {
            val file = File(path)
            if (!file.exists()) {
                throw IllegalStateException("原图文件已经不在了，可能被系统清理过")
            }
            data = file.readBytes()
        } else if (bytes != null && bytes.isNotEmpty()) {
            data = bytes
        } else {
            throw IllegalArgumentException("没有可保存的图片数据")
        }

        // 相册靠扩展名和 MIME 决定能不能显示，所以要按真实文件头判断，
        // 不能一律当 jpg —— 用户存的图里 PNG 占相当一部分。
        val (ext, mime) = guessImageType(data)
        val baseName = if (fileName.isNullOrEmpty()) {
            "LxAI_${System.currentTimeMillis()}"
        } else {
            fileName
        }
        val displayName = if (baseName.endsWith(".$ext")) baseName else "$baseName.$ext"

        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, displayName)
            put(MediaStore.Images.Media.MIME_TYPE, mime)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                put(
                    MediaStore.Images.Media.RELATIVE_PATH,
                    "${Environment.DIRECTORY_PICTURES}/LxAI"
                )
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
        }

        val resolver = contentResolver
        val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
            ?: throw IllegalStateException("相册拒绝了写入（可能是空间不足）")

        try {
            val out = resolver.openOutputStream(uri)
                ?: throw IllegalStateException("打不开相册里的目标文件")
            out.use { stream ->
                stream.write(data)
                stream.flush()
            }
        } catch (e: Exception) {
            // 写失败就把半成品从相册里撤掉，不留一个 0 字节的坏图。
            try {
                resolver.delete(uri, null, null)
            } catch (ignored: Exception) {
            }
            throw e
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val done = ContentValues().apply {
                put(MediaStore.Images.Media.IS_PENDING, 0)
            }
            resolver.update(uri, done, null, null)
        }

        return displayName
    }

    /** 按文件头猜图片类型，返回 (扩展名, MIME)。认不出就当 jpg —— 相册多半也能显示。 */
    private fun guessImageType(data: ByteArray): Pair<String, String> {
        if (data.size >= 3 &&
            data[0] == 0xFF.toByte() &&
            data[1] == 0xD8.toByte() &&
            data[2] == 0xFF.toByte()
        ) {
            return "jpg" to "image/jpeg"
        }
        if (data.size >= 8 &&
            data[0] == 0x89.toByte() &&
            data[1] == 0x50.toByte() &&
            data[2] == 0x4E.toByte() &&
            data[3] == 0x47.toByte()
        ) {
            return "png" to "image/png"
        }
        if (data.size >= 12 &&
            data[0] == 'R'.code.toByte() &&
            data[8] == 'W'.code.toByte() &&
            data[9] == 'E'.code.toByte() &&
            data[10] == 'B'.code.toByte() &&
            data[11] == 'P'.code.toByte()
        ) {
            return "webp" to "image/webp"
        }
        return "jpg" to "image/jpeg"
    }

    private fun isNotificationPermissionGranted(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
    }

    private fun requestNotificationPermissionIfNeeded(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                ActivityCompat.requestPermissions(
                    this,
                    arrayOf(android.Manifest.permission.POST_NOTIFICATIONS),
                    NOTIFICATION_PERMISSION_REQUEST_CODE
                )
                return false
            }
        }
        return true
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val name = "应用更新下载"
            val descriptionText = "显示应用更新下载进度与安装通知"
            val importance = NotificationManager.IMPORTANCE_LOW
            val channel = NotificationChannel(NOTIFICATION_CHANNEL_ID, name, importance).apply {
                description = descriptionText
                enableVibration(false)
                setSound(null, null)
            }
            val notificationManager: NotificationManager =
                getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            notificationManager.createNotificationChannel(channel)
        }
    }

    private fun updateProgressNotification(progress: Int, max: Int, title: String, content: String) {
        val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val builder = NotificationCompat.Builder(this, NOTIFICATION_CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(content)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setProgress(max, progress, false)

        notificationManager.notify(NOTIFICATION_ID, builder.build())
    }

    private fun completeNotification(title: String, content: String, apkPath: String) {
        val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val installIntent = getInstallIntent(apkPath)

        val pendingFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }

        val pendingIntent = PendingIntent.getActivity(
            this,
            NOTIFICATION_ID,
            installIntent,
            pendingFlags
        )

        val builder = NotificationCompat.Builder(this, NOTIFICATION_CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(content)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setOngoing(false)
            .setAutoCancel(true)
            .setProgress(0, 0, false)
            .setContentIntent(pendingIntent)

        notificationManager.notify(NOTIFICATION_ID, builder.build())
    }

    private fun cancelNotification() {
        val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.cancel(NOTIFICATION_ID)
    }

    private fun getInstallIntent(apkPath: String): Intent {
        val file = File(apkPath)
        val intent = Intent(Intent.ACTION_VIEW)
        val uri: Uri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        } else {
            Uri.fromFile(file)
        }
        intent.setDataAndType(uri, "application/vnd.android.package-archive")
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return intent
    }

    private fun triggerInstallApk(apkPath: String): Boolean {
        try {
            val file = File(apkPath)
            if (!file.exists() || file.length() == 0L) {
                return false
            }

            // Android 8.0+ 未知应用安装权限提示
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (!packageManager.canRequestPackageInstalls()) {
                    val manageIntent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES).apply {
                        data = Uri.parse("package:$packageName")
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    startActivity(manageIntent)
                }
            }

            val installIntent = getInstallIntent(apkPath)
            startActivity(installIntent)
            return true
        } catch (e: Exception) {
            e.printStackTrace()
            return false
        }
    }

    // ==================== 常驻保活相关 ====================

    /** 记录“是否开启常驻”，供 BootReceiver 在开机后决定是否自启。 */
    private fun setKeepAliveFlag(enabled: Boolean) {
        getSharedPreferences(LxForegroundService.PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(LxForegroundService.KEY_KEEP_ALIVE, enabled)
            .apply()
    }

    /** 常驻前台服务是否正在运行（读取进程内共享状态，比 getRunningServices 可靠）。 */
    private fun isServiceRunning(serviceClass: Class<*>): Boolean {
        return if (serviceClass == LxForegroundService::class.java) {
            LxForegroundService.isRunning
        } else {
            false
        }
    }

    /** 当前是否已加入电池优化白名单（未加入时系统更容易在后台回收进程）。 */
    private fun isIgnoringBatteryOptimizations(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return true
        }
        val manager = getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
        return manager.isIgnoringBatteryOptimizations(packageName)
    }

    /** 拉起系统“忽略电池优化”授权弹窗。 */
    private fun requestIgnoreBatteryOptimizationsInternal() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return
        }
        if (isIgnoringBatteryOptimizations()) {
            return
        }
        try {
            val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                data = Uri.parse("package:$packageName")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
        } catch (e: Exception) {
            // 部分 ROM 屏蔽该 Intent，降级到电池优化设置列表页
            try {
                startActivity(
                    Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
            } catch (e2: Exception) {
                e2.printStackTrace()
            }
        }
    }
}
