package com.lx.app

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.graphics.BitmapFactory
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.view.View
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetLaunchIntent
import es.antonborri.home_widget.HomeWidgetProvider

/**
 * 桌面音乐小组件。
 *
 * ## 四种预设尺寸（2026-12-01 加）
 *
 * 用户原话：「桌面小组件添加更多预设大小」。
 *
 * | 尺寸 | 类 | 布局 | 有哪几颗按钮 |
 * |---|---|---|---|
 * | 2x1 迷你 | [LxMusicWidgetMiniProvider] | `lx_music_widget_mini` | 播放 |
 * | 2x2 方形 | [LxMusicWidgetSquareProvider] | `lx_music_widget_square` | 播放 / 下一首 |
 * | 4x1 标准 | [LxMusicWidgetProvider] | `lx_music_widget` | 全部 6 颗 |
 * | 4x2 大号 | [LxMusicWidgetLargeProvider] | `lx_music_widget_large` | 全部 6 颗（封面更大、歌词两行） |
 *
 * ⚠️ **每种尺寸必须是一个独立的 [HomeWidgetProvider] 子类**：
 * Android 的 `appwidget-provider` 是**在 AndroidManifest 里静态声明**的，
 * 一个 `<receiver>` 对应一个类、一个 info xml。没法用一个类注册四次。
 *
 * ⚠️ **Dart 侧每次要更新全部四个**（见 `music_widget_service.dart` 的
 * `_providers` 列表）—— 只更新一个的话，用户放的其它尺寸就不刷新。
 *
 * ## 为什么这样绑控件（而不是先 set 再判断存在）
 *
 * `RemoteViews.setTextViewText(id, ...)` 对**布局里不存在的 id** 不会静默失败：
 * 它把一个 Action 记进队列，等真正 apply 的时候抛 `ActionException`
 * （"Can't find view"）。所以小尺寸布局里没有的控件**绝对不能 set** ——
 * 必须先按 [MusicWidgetForm] 判断。
 *
 * ## 按钮为什么走广播
 *
 * 除了播放键（见下面 `playIntent` 的长注释），其余按钮都发广播给
 * [MusicControlReceiver] → [MusicNotificationBridge] → Dart 侧唯一的播放器。
 *
 * ⚠️ 不要改成 `registerBackgroundCallback` 直接调 Dart：那个回调跑在
 * **另一个 Flutter engine** 里，它没有正在播放的播放器实例，只能干着急。
 */
enum class MusicWidgetForm {
    /** 2x1：只有封面 / 标题 / 播放键。 */
    MINI,

    /** 4x1：原来的布局，六颗按钮。 */
    STANDARD,

    /** 2x2：竖排，封面 + 标题 + 歌手 + 播放/下一首。 */
    SQUARE,

    /** 4x2：大封面 + 六颗按钮 + 两行歌词。 */
    LARGE,
}

/**
 * 四种尺寸共用的绑定逻辑。
 *
 * 子类只需要声明 [form] 和 [layoutRes]，其它都一样 —— 这样加尺寸不会
 * 复制一份 200 行的绑定代码（复制的那份迟早跟主份不一致）。
 */
abstract class MusicWidgetProviderBase : HomeWidgetProvider() {

    /** 这套控件形态。 */
    protected abstract val form: MusicWidgetForm

    /** 对应的 `R.layout.*`。 */
    protected abstract val layoutRes: Int

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
        widgetData: SharedPreferences,
    ) {
        appWidgetIds.forEach { id ->
            val views = RemoteViews(context.packageName, layoutRes)
            bind(views, context, widgetData)
            appWidgetManager.updateAppWidget(id, views)
        }
    }

    private fun bind(
        views: RemoteViews,
        context: Context,
        widgetData: SharedPreferences,
    ) {
        // ---------- 点击：文字区整体进音乐模块 ----------
        //
        // `getActivity` 的第三个参数是 Uri（不是 Intent）—— 它内部自己
        // 建 Intent 并把 data 设成这个 Uri。传 Intent 会编译不过。
        val openMusic = HomeWidgetLaunchIntent.getActivity(
            context,
            MainActivity::class.java,
            Uri.parse("lxai://music")
        )
        views.setOnClickPendingIntent(R.id.music_widget_root, openMusic)
        views.setOnClickPendingIntent(R.id.music_widget_art, openMusic)
        views.setOnClickPendingIntent(R.id.music_widget_title, openMusic)
        // artist 只有非 MINI 才有。
        if (form != MusicWidgetForm.MINI) {
            views.setOnClickPendingIntent(R.id.music_widget_artist, openMusic)
        }

        // ---------- 点击：控制按钮 ----------
        if (form == MusicWidgetForm.STANDARD || form == MusicWidgetForm.LARGE) {
            views.setOnClickPendingIntent(
                R.id.music_widget_prev,
                controlIntent(context, MusicNotificationBridge.CMD_PREV)
            )
            views.setOnClickPendingIntent(
                R.id.music_widget_next,
                controlIntent(context, MusicNotificationBridge.CMD_NEXT)
            )
            // 2026-11-30 晚用户要的：单曲循环 / 随机播放 / 显示歌词
            views.setOnClickPendingIntent(
                R.id.music_widget_repeat,
                controlIntent(context, MusicNotificationBridge.CMD_REPEAT)
            )
            views.setOnClickPendingIntent(
                R.id.music_widget_shuffle,
                controlIntent(context, MusicNotificationBridge.CMD_SHUFFLE)
            )
            views.setOnClickPendingIntent(
                R.id.music_widget_lyrics,
                controlIntent(context, MusicNotificationBridge.CMD_LYRICS)
            )
        } else if (form == MusicWidgetForm.SQUARE) {
            views.setOnClickPendingIntent(
                R.id.music_widget_next,
                controlIntent(context, MusicNotificationBridge.CMD_NEXT)
            )
        }

        // 播放键：**发广播，不再直接拉起 App**（2026-12-01 改）。
        //
        // 用户原话：「小组件点击播放暂停会进app，通知栏的没事」——
        // 也就是 App 明明在跑，点小组件的播放键却把它切到前台了。
        //
        // 上一版为了修「App 没跑时点播放没反应」，把这颗键改成了 `getActivity`
        // （见 git 历史）。那个修法对，但**过头了**：App 在跑的时候不该跳走。
        //
        // 现在改成发 `CMD_TOGGLE`，由 [MusicControlReceiver] 判断：
        //   - `MusicNotificationBridge.channel != null`（App 在跑）→ 只控制播放；
        //   - 否则（App 没跑）→ 才拉起 App 并带 `?play=1` 续播。
        //
        // 判断逻辑放在 Receiver 而不是这里，是因为**组件在桌面上的时候
        // App 可能还没起**，这里拿不到运行时状态。
        views.setOnClickPendingIntent(
            R.id.music_widget_play,
            controlIntent(context, MusicNotificationBridge.CMD_TOGGLE)
        )

        // ---------- 数据 ----------
        val hasTrack = widgetData.getBoolean(KEY_HAS_TRACK, false)
        val title = widgetData.getString(KEY_TITLE, null)
            ?.takeIf { it.isNotBlank() } ?: "没有正在播放"
        val artist = widgetData.getString(KEY_ARTIST, null)
            ?.takeIf { it.isNotBlank() } ?: "点这里打开音乐播放器"
        val playing = widgetData.getBoolean(KEY_PLAYING, false)
        val lyric = widgetData.getString(KEY_LYRIC, null) ?: ""
        val shuffle = widgetData.getBoolean(KEY_SHUFFLE, false)
        // 「循环」三态：all / one / off，各用一张图（2026-12-07：原来 all 和 one 同图，点了像没反应）。
        val repeatMode = widgetData.getString(KEY_REPEAT, null) ?: "all"
        val lyricsOn = widgetData.getBoolean(KEY_LYRICS_ON, false)

        views.setTextViewText(R.id.music_widget_title, title)
        if (form != MusicWidgetForm.MINI) {
            views.setTextViewText(R.id.music_widget_artist, artist)
        }

        // 歌词：只有 STANDARD / LARGE 有这一行。
        // 有内容才显示，否则整行收起（不占高度）。
        if (form == MusicWidgetForm.STANDARD || form == MusicWidgetForm.LARGE) {
            if (lyric.isNotBlank()) {
                views.setTextViewText(R.id.music_widget_lyric, lyric)
                views.setViewVisibility(R.id.music_widget_lyric, View.VISIBLE)
            } else {
                views.setViewVisibility(R.id.music_widget_lyric, View.GONE)
            }
        }

        // 播放/暂停图标。
        views.setImageViewResource(
            R.id.music_widget_play,
            if (playing) R.drawable.ic_music_pause else R.drawable.ic_music_play
        )

        // 循环 / 随机 / 词 三颗的「亮/暗」状态。
        //
        // ⚠️ 不用 `setInt(id, "setColorFilter", ...)`：`RemoteViews` 只允许
        // 反射调用带 `@RemotableViewMethod` 注解的方法，而
        // `ImageView.setColorFilter` **没有**那个注解 —— 真机上会被拒绝
        // （Android 7 起收紧，症状是「那颗按钮点了没反应」而且没有异常弹出来）。
        //
        // 所以用 `setImageViewResource` 换整张图：每颗按钮备 on/off 两张，
        // 只差 tint 颜色。这是 RemoteViews 唯一可靠的做法。
        if (form == MusicWidgetForm.STANDARD || form == MusicWidgetForm.LARGE) {
            val modeButtonVisibility = if (hasTrack) View.VISIBLE else View.GONE
            views.setViewVisibility(R.id.music_widget_repeat, modeButtonVisibility)
            views.setViewVisibility(R.id.music_widget_shuffle, modeButtonVisibility)
            views.setViewVisibility(R.id.music_widget_lyrics, modeButtonVisibility)
            if (hasTrack) {
                views.setImageViewResource(
                    R.id.music_widget_repeat,
                    when (repeatMode) {
                        "one" -> R.drawable.ic_music_repeat_one_on
                        "off" -> R.drawable.ic_music_repeat
                        else -> R.drawable.ic_music_repeat_on
                    }
                )
                views.setContentDescription(
                    R.id.music_widget_repeat,
                    when (repeatMode) {
                        "one" -> "单曲循环"
                        "off" -> "不循环"
                        else -> "全部循环"
                    }
                )
                views.setImageViewResource(
                    R.id.music_widget_shuffle,
                    if (shuffle) R.drawable.ic_music_shuffle_on else R.drawable.ic_music_shuffle
                )
                views.setImageViewResource(
                    R.id.music_widget_lyrics,
                    if (lyricsOn) R.drawable.ic_music_lyrics_on else R.drawable.ic_music_lyrics_off
                )
            }
        }

        // 专辑封面：从 SharedPreferences 里取 PNG 字节。
        // ⚠️ RemoteViews 传 Bitmap 有大小限制（跨进程 Binder 1MB），
        // 所以 Dart 侧必须先压到 512px 以内再存。
        val artBytes = widgetData.getString(KEY_ART_PNG, null)?.let {
            android.util.Base64.decode(it, android.util.Base64.NO_WRAP)
        }
        if (artBytes != null && artBytes.isNotEmpty()) {
            val bmp = BitmapFactory.decodeByteArray(artBytes, 0, artBytes.size)
            if (bmp != null) {
                views.setImageViewBitmap(R.id.music_widget_art, bmp)
            } else {
                // 解码失败退回默认图标 —— 不能因为封面坏了整个小组件空白。
                views.setImageViewResource(R.id.music_widget_art, R.drawable.ic_stat_music)
            }
        } else {
            views.setImageViewResource(R.id.music_widget_art, R.drawable.ic_stat_music)
        }

        // RemoteViews 没有 setAlpha(id, float)，API 31 起要走 setFloat。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            views.setFloat(
                R.id.music_widget_play,
                "setAlpha",
                if (hasTrack) 1f else 0.55f
            )
        }
        // 没歌时把标题颜色调淡，比 alpha 兼容性更好。
        // ⚠️ 背景已改成灰白半透明，所以这里用**深色**而不是原来的近白。
        views.setTextColor(
            R.id.music_widget_title,
            if (hasTrack) Color.parseColor("#0F172A")
            else Color.parseColor("#94A3B8")
        )
    }

    /**
     * 控制按钮的 PendingIntent：发广播给 [MusicControlReceiver]。
     *
     * ⚠️ `requestCode` 必须按命令区分 —— 全用同一个常量会让后设置的
     * PendingIntent 覆盖先前的（`FLAG_UPDATE_CURRENT` 的语义），
     * 表现成「三颗按钮全都执行同一个动作」。用 `cmd.hashCode()` 区分。
     */
    private fun controlIntent(context: Context, cmd: String): PendingIntent {
        val intent = Intent(context, MusicControlReceiver::class.java).apply {
            action = MusicPlaybackService.ACTION_CONTROL
            putExtra(MusicPlaybackService.EXTRA_COMMAND, cmd)
        }
        return PendingIntent.getBroadcast(
            context,
            cmd.hashCode(),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    companion object {
        const val KEY_HAS_TRACK = "music_has_track"
        const val KEY_TITLE = "music_title"
        const val KEY_ARTIST = "music_artist"
        const val KEY_PLAYING = "music_is_playing"
        const val KEY_DURATION_MS = "music_duration_ms"
        const val KEY_POSITION_MS = "music_position_ms"

        /** 歌词（一行）。空 = 不显示。 */
        const val KEY_LYRIC = "music_lyric"

        // 专辑封面（Base64 编码的 PNG）。
        //
        // 为什么用 Base64 而不是直接存字节：`HomeWidget.saveWidgetData` 底层
        // 是 SharedPreferences，只支持基础类型；`Uint8List` 存进去再读出来
        // 会变成 `List<int>`，跨语言取用还得再转一次，不如一开始就 Base64。
        const val KEY_ART_PNG = "music_art_png"

        // 随机播放开着没有。
        const val KEY_SHUFFLE = "music_shuffle"

        // 循环模式：`all` / `one` / `off`。
        //
        // 存的是一串而不是布尔 —— 播放器那边是三态，小组件虽然只画
        // 「亮/暗」两态，但数据不能丢：`one` 和 `all` 都是亮，`off` 是暗。
        const val KEY_REPEAT = "music_repeat"

        // 桌面歌词浮窗当前开着没有（决定「词」那颗按钮画成实心还是空心）。
        const val KEY_LYRICS_ON = "music_lyrics_on"

        /**
         * 原生引擎切歌时写曲目信息并重画所有尺寸（2026-12-10）。
         *
         * 原先这份 SP 只有 Dart 的 music_widget_service.dart 会写；原生引擎下 Dart 不再同步，
         * 小组件就停在旧歌。这里只写曲目三项 + 先清封面（清空总比挂上一首的图强；新封面随后由
         * LxNativePlayer.loadArtwork 后台读出，经 [pushArtFromNative] 补上 —— 2026-12-11 修正：原句「原生侧拿不到封面字节」不成立）。
         * 播放态 / 随机 / 循环由 [pushPlayStateFromNative] 写，不在这里；歌词行与「词」按钮仍归 Dart
         * （MusicWidgetService.syncLyricOnly），进度键原生不写 —— 2026-12-11 修正：原句「播放态、进度等其余键不碰」已不成立。
         * SP 名 "HomeWidgetPreferences" 是 home_widget 插件固定用的那份，与 widgetData 同源。
         *
         * 2026-12-11 修正（小组件闪一下）：上面「先清封面」只在换歌时成立。[keepArt] = true（同曲续播）时保留现有封面；
         * [redraw] = false 时只落盘不重画，记下 [pendingRedraw]，由随后的 [pushArtFromNative] 一次画好曲目 + 封面。
         */
        fun pushTrackFromNative(
            context: Context,
            title: String,
            artist: String,
            keepArt: Boolean = false,
            redraw: Boolean = true,
        ) {
            val app = context.applicationContext
            val e = app.getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE).edit()
                .putBoolean(KEY_HAS_TRACK, true)
                .putString(KEY_TITLE, title)
                .putString(KEY_ARTIST, artist)
            if (!keepArt) e.putString(KEY_ART_PNG, "")
            e.apply()
            if (redraw) {
                pendingRedraw = false
                redrawAll(app)
            } else {
                pendingRedraw = true
            }
        }

        /** 曲目已落盘但还没重画（等封面一起画）。只在主线程读写（transition 与 loadArtwork 回调都在 handler 上）。 */
        @Volatile
        private var pendingRedraw = false

        /**
         * 原生引擎写播放态 / 随机 / 循环（2026-12-11，现象 B）。
         *
         * 原先这三项只有 Dart 的 music_widget_service.dart 会写；强停后由小组件拉起的原生播放、
         * 以及原生里改循环 / 随机，都没人写 → 图标停在旧值。
         * 按 SP 现值判重：publish() 每次状态变化都会调到这里，没变就不重画（重画要 IPC 到 launcher）。
         */
        fun pushPlayStateFromNative(context: Context, playing: Boolean, shuffle: Boolean, repeat: String) {
            val app = context.applicationContext
            val sp = app.getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)
            if (sp.getBoolean(KEY_PLAYING, !playing) == playing &&
                sp.getBoolean(KEY_SHUFFLE, !shuffle) == shuffle &&
                sp.getString(KEY_REPEAT, null) == repeat
            ) return
            sp.edit()
                .putBoolean(KEY_PLAYING, playing)
                .putBoolean(KEY_SHUFFLE, shuffle)
                .putString(KEY_REPEAT, repeat)
                .apply()
            // 2026-12-11（审核补）：换歌后还在等封面（pendingRedraw）时，这里先画就会画出一帧无封面的
            // 中间态 —— 而那正是要消掉的「闪」。只落盘，等 pushArtFromNative 一次画好。
            if (pendingRedraw) return
            redrawAll(app)
        }

        /** 原生读到的封面（已压到 ≤512px）写进小组件；null = 没封面，退回默认图标（2026-12-11，现象 C）。 */
        fun pushArtFromNative(context: Context, bytes: ByteArray?) {
            val app = context.applicationContext
            val b64 = if (bytes != null && bytes.isNotEmpty())
                android.util.Base64.encodeToString(bytes, android.util.Base64.NO_WRAP) else ""
            val sp = app.getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)
            // 2026-12-11：同曲续播时读出的封面与 SP 现值相同，又没有待补的曲目重画，就不再重画（少一次 IPC、少一次闪）。
            if (!pendingRedraw && sp.getString(KEY_ART_PNG, null) == b64) return
            sp.edit()
                .putString(KEY_ART_PNG, b64)
                .apply()
            pendingRedraw = false
            redrawAll(app)
        }

        /**
         * 2026-12-19：native 模式由原生歌词控制器写这两键。
         * Dart 的 `syncLyricOnly` 不再写（否则两边抢同一个词）；仍走同一份 HomeWidgetPreferences。
         * 只有值变了才落盘 / 重画；等封面时只落盘，随封面那帧一起画，避免无封面闪帧。
         */
        fun pushLyricsFromNative(context: Context, lyric: String, lyricsOn: Boolean) {
            val app = context.applicationContext
            val sp = app.getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)
            if (sp.getString(KEY_LYRIC, "") == lyric &&
                sp.getBoolean(KEY_LYRICS_ON, false) == lyricsOn
            ) return
            sp.edit()
                .putString(KEY_LYRIC, lyric)
                .putBoolean(KEY_LYRICS_ON, lyricsOn)
                .apply()
            if (pendingRedraw) return
            redrawAll(app)
        }

        /** 四个尺寸全部重画（同 Dart 侧 updateAll 的理由：只刷一个，另一个就一直是旧数据）。 */
        private fun redrawAll(app: Context) {
            val mgr = AppWidgetManager.getInstance(app)
            listOf(
                LxMusicWidgetProvider::class.java,
                LxMusicWidgetMiniProvider::class.java,
                LxMusicWidgetSquareProvider::class.java,
                LxMusicWidgetLargeProvider::class.java,
            ).forEach { cls ->
                val ids = mgr.getAppWidgetIds(android.content.ComponentName(app, cls))
                if (ids.isNotEmpty()) {
                    app.sendBroadcast(
                        android.content.Intent(app, cls).apply {
                            action = AppWidgetManager.ACTION_APPWIDGET_UPDATE
                            putExtra(AppWidgetManager.EXTRA_APPWIDGET_IDS, ids)
                        }
                    )
                }
            }
        }
    }
}

/** 4x1 标准尺寸（原来唯一的那一个）。六颗按钮。 */
class LxMusicWidgetProvider : MusicWidgetProviderBase() {
    override val form = MusicWidgetForm.STANDARD
    override val layoutRes = R.layout.lx_music_widget
}

/** 2x1 迷你尺寸：封面 + 标题 + 播放键。 */
class LxMusicWidgetMiniProvider : MusicWidgetProviderBase() {
    override val form = MusicWidgetForm.MINI
    override val layoutRes = R.layout.lx_music_widget_mini
}

/** 2x2 方形尺寸：大封面 + 标题/歌手 + 播放/下一首。 */
class LxMusicWidgetSquareProvider : MusicWidgetProviderBase() {
    override val form = MusicWidgetForm.SQUARE
    override val layoutRes = R.layout.lx_music_widget_square
}

/** 4x2 大号尺寸：大封面 + 六颗按钮 + 两行歌词。 */
class LxMusicWidgetLargeProvider : MusicWidgetProviderBase() {
    override val form = MusicWidgetForm.LARGE
    override val layoutRes = R.layout.lx_music_widget_large
}
