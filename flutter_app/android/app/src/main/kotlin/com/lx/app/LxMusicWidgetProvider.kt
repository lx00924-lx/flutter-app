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
 * LxAI 音乐窗口小部件。
 *
 * ## 按钮**真的会控制播放**
 *
 * 用户 2026-11-30 报的原话：**「桌面小组件没有控件播放，点击只能进app，
 * 播放暂停是假的，没有上一首下一首」**。
 *
 * 之前这里三颗按钮的 PendingIntent 全指向「打开 App」—— 点了只是拉起界面，
 * 看起来像在控制，其实什么都没做。这正是他说的"假的"。
 *
 * 现在按钮走**广播**：`MusicControlReceiver`（和通知栏按钮同一个 receiver）
 * → `MusicNotificationBridge.sendCommand(...)` → Dart 的
 * `MusicPlayerProvider` 执行。
 *
 * ### 为什么这样就真能控制（而不是又一层假象）
 *
 * 播放器在 Dart 侧，命令必须送到那个正在运行的 Flutter engine。
 * `sendCommand` 内部用的是 `MusicNotificationBridge.channel` —— 那是
 * **当前活着的那个 engine 注册的 MethodChannel**。
 * - App 在后台但进程活着 → 命令直达，真的暂停/切歌；
 * - App 被杀掉了 → channel 为 null，`sendCommand` 只打一行日志。
 *   此时**不会有"小组件显示在放、实际没声音"的假象**，因为本来就没在放。
 *
 * ⚠️ 不要改成 `registerBackgroundCallback` 直接调 Dart：那个回调跑在
 * **另一个 Flutter engine** 里，它没有正在播放的播放器实例，只能干着急。
 *
 * ## 为什么根布局单独接了「打开 App」
 *
 * 文字区（封面 + 标题）点了进音乐模块，这是用户对"看详情"的自然预期；
 * 三颗按钮才是控制。两者不能混。
 */
class LxMusicWidgetProvider : HomeWidgetProvider() {

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
        widgetData: SharedPreferences,
    ) {
        appWidgetIds.forEach { id ->
            val views = RemoteViews(context.packageName, R.layout.lx_music_widget).apply {
                // 文字区整体点进音乐模块。
                // `getActivity` 的第三个参数是 Uri（不是 Intent）—— 它内部自己
                // 建 Intent 并把 data 设成这个 Uri。传 Intent 会编译不过。
                val openMusic = HomeWidgetLaunchIntent.getActivity(
                    context,
                    MainActivity::class.java,
                    Uri.parse("lxai://music")
                )
                setOnClickPendingIntent(R.id.music_widget_root, openMusic)
                setOnClickPendingIntent(R.id.music_widget_art, openMusic)
                setOnClickPendingIntent(R.id.music_widget_title, openMusic)
                setOnClickPendingIntent(R.id.music_widget_artist, openMusic)

                // 六颗真正的控制按钮。
                setOnClickPendingIntent(
                    R.id.music_widget_prev,
                    controlIntent(context, MusicNotificationBridge.CMD_PREV)
                )
                // ⚠️ **播放键例外：它走 getActivity，不走广播。**
                //
                // 用户 2026-12-01 00:24 的原话：
                //   「因为放音乐需要 app 运行，没运行点小组件播放没反应，
                //     所以才需要点击播放能唤醒 app」
                //
                // 播放器实例活在 Dart 侧，App 进程被杀之后就没有活的播放器了 ——
                // 这时 `controlIntent` 发的广播**没有任何人接**，症状正是
                // 「点了没反应」。广播永远叫不醒一个没跑的 App。
                //
                // 所以这颗键改成拉起 MainActivity 并带上 `?play=1`，
                // App 起来后由 `WidgetDeepLinkService` 读那个标志、自己续播
                // （见 `MusicPlayerProvider.resumeForWidget`）。
                //
                // 其余五颗保持广播：它们只在「已经在放」时才有意义，
                // 那个时刻 App 必然在跑。
                setOnClickPendingIntent(
                    R.id.music_widget_play,
                    playIntent(context)
                )
                setOnClickPendingIntent(
                    R.id.music_widget_next,
                    controlIntent(context, MusicNotificationBridge.CMD_NEXT)
                )
                // 以下三颗是 2026-11-30 晚用户要的：
                // 「桌面小组件加单曲循环随机播放按钮显示歌词按钮」
                setOnClickPendingIntent(
                    R.id.music_widget_repeat,
                    controlIntent(context, MusicNotificationBridge.CMD_REPEAT)
                )
                setOnClickPendingIntent(
                    R.id.music_widget_shuffle,
                    controlIntent(context, MusicNotificationBridge.CMD_SHUFFLE)
                )
                setOnClickPendingIntent(
                    R.id.music_widget_lyrics,
                    controlIntent(context, MusicNotificationBridge.CMD_LYRICS)
                )

                val hasTrack = widgetData.getBoolean(KEY_HAS_TRACK, false)
                val title = widgetData.getString(KEY_TITLE, null)
                    ?.takeIf { it.isNotBlank() } ?: "没有正在播放"
                val artist = widgetData.getString(KEY_ARTIST, null)
                    ?.takeIf { it.isNotBlank() } ?: "点这里打开音乐播放器"
                val playing = widgetData.getBoolean(KEY_PLAYING, false)
                val lyric = widgetData.getString(KEY_LYRIC, null) ?: ""
                val shuffle = widgetData.getBoolean(KEY_SHUFFLE, false)
                // 「循环」在这个 App 里是三态（全部循环 / 单曲循环 / 不循环），
                // 小组件只区分「有没有循环」—— 有循环就点亮。
                val repeatOn = (widgetData.getString(KEY_REPEAT, null) ?: "all") != "off"
                val lyricsOn = widgetData.getBoolean(KEY_LYRICS_ON, false)

                setTextViewText(R.id.music_widget_title, title)
                setTextViewText(R.id.music_widget_artist, artist)

                // 歌词：有内容才显示，否则整行收起（不占高度）。
                if (lyric.isNotBlank()) {
                    setTextViewText(R.id.music_widget_lyric, lyric)
                    setViewVisibility(R.id.music_widget_lyric, View.VISIBLE)
                } else {
                    setViewVisibility(R.id.music_widget_lyric, View.GONE)
                }

                // 播放/暂停图标。
                setImageViewResource(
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
                setImageViewResource(
                    R.id.music_widget_repeat,
                    if (repeatOn) R.drawable.ic_music_repeat_on else R.drawable.ic_music_repeat
                )
                setImageViewResource(
                    R.id.music_widget_shuffle,
                    if (shuffle) R.drawable.ic_music_shuffle_on else R.drawable.ic_music_shuffle
                )
                setImageViewResource(
                    R.id.music_widget_lyrics,
                    if (lyricsOn) R.drawable.ic_music_lyrics_on else R.drawable.ic_music_lyrics_off
                )

                // 专辑封面：从 SharedPreferences 里取 PNG 字节。
                // ⚠️ RemoteViews 传 Bitmap 有大小限制（跨进程 Binder 1MB），
                // 所以 Dart 侧必须先压到 512px 以内再存。
                val artBytes = widgetData.getString(KEY_ART_PNG, null)?.let {
                    android.util.Base64.decode(it, android.util.Base64.NO_WRAP)
                }
                if (artBytes != null && artBytes.isNotEmpty()) {
                    val bmp = BitmapFactory.decodeByteArray(artBytes, 0, artBytes.size)
                    if (bmp != null) {
                        setImageViewBitmap(R.id.music_widget_art, bmp)
                    } else {
                        // 解码失败退回默认图标 —— 不能因为封面坏了整个小组件空白。
                        setImageViewResource(R.id.music_widget_art, R.drawable.ic_stat_music)
                    }
                } else {
                    setImageViewResource(R.id.music_widget_art, R.drawable.ic_stat_music)
                }

                // RemoteViews 没有 setAlpha(id, float)，API 31 起要走 setFloat。
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    setFloat(
                        R.id.music_widget_play,
                        "setAlpha",
                        if (hasTrack) 1f else 0.55f
                    )
                }
                // 没歌时把标题颜色调淡，比 alpha 兼容性更好。
                // ⚠️ 背景已改成灰白半透明，所以这里用**深色**而不是原来的近白。
                setTextColor(
                    R.id.music_widget_title,
                    if (hasTrack) Color.parseColor("#0F172A")
                    else Color.parseColor("#94A3B8")
                )
            }
            appWidgetManager.updateAppWidget(id, views)
        }
    }

    /**
     * 控制按钮的 PendingIntent：发广播给 [MusicControlReceiver]。
     *
     * ⚠️ `requestCode` 必须按命令区分 —— 全用同一个常量会让后设置的
     * PendingIntent 覆盖先前的（`FLAG_UPDATE_CURRENT` 的语义），
     * 表现成「三颗按钮全都执行同一个动作」。用 `cmd.hashCode()` 区分。
     */
    // 播放键专用：拉起 App 并带 `?play=1`，**不发广播**。
    //
    // 为什么不用 `controlIntent`：广播只能送到活着的进程。App 没跑时
    // 那颗键发出去就是石沉大海 —— 用户看到的是"点了没反应"，
    // 而日志里连一条错都没有（这正是它难查的地方）。
    //
    // 为什么 `getActivity` 能成：这是**用户手指点在桌面小组件上**发起的
    // PendingIntent，属于明确的前台交互，不受后台启动 Activity 的限制。
    //
    // ⚠️ requestCode 用固定值（不是 cmd.hashCode()）：这个 PendingIntent
    // 只有一个用途，且必须和 `openMusic` 的 Uri **区分开** —— 同 requestCode
    // 同 Intent 会被 PendingIntent 复用到同一个实例上，导致播放键变成"打开音乐页"。
    private fun playIntent(context: Context): PendingIntent {
        return HomeWidgetLaunchIntent.getActivity(
            context,
            MainActivity::class.java,
            Uri.parse("lxai://music?play=1")
        )
    }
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
    }
}
