package com.lx.app

import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.SharedPreferences
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetLaunchIntent
import es.antonborri.home_widget.HomeWidgetProvider

/**
 * LxAI 音乐窗口小部件。
 *
 * ## 这个类故意很薄
 *
 * `home_widget` 只负责 Flutter/Dart 和 SharedPreferences 的管道；真正的
 * RemoteViews 外观、有哪些按钮、点了按钮发什么 Intent，都是我们自己的。
 * 播放控制不在这里实现 —— Widget 点击只负责打开音乐模块；后台时真正的
 * 播放控制由 MusicSessionCompat 接收系统媒体按键。
 *
 * ## 为什么不让按钮直接控制播放
 *
 * RemoteViews 的 PendingIntent 能拉起广播，但 Flutter 引擎可能没在运行；
 * 直接在广播里调播放器会出现「小组件显示播放、实际没声音」。所以小组件
 * 只做展示 + 点击进入 App，播放真相仍在 MusicPlayerProvider。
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
                // `getActivity` 的第三个参数是 Uri（不是 Intent）—— 它内部自己
                // 建 Intent 并把 data 设成这个 Uri。传 Intent 会编译不过。
                val openMusic = HomeWidgetLaunchIntent.getActivity(
                    context,
                    MainActivity::class.java,
                    Uri.parse("lxai://music")
                )
                setOnClickPendingIntent(R.id.music_widget_root, openMusic)
                setOnClickPendingIntent(R.id.music_widget_play, openMusic)

                val hasTrack = widgetData.getBoolean(KEY_HAS_TRACK, false)
                val title = widgetData.getString(KEY_TITLE, null)
                    ?.takeIf { it.isNotBlank() } ?: "没有正在播放"
                val artist = widgetData.getString(KEY_ARTIST, null)
                    ?.takeIf { it.isNotBlank() } ?: "打开音乐播放器"
                val playing = widgetData.getBoolean(KEY_PLAYING, false)

                setTextViewText(R.id.music_widget_title, title)
                setTextViewText(R.id.music_widget_artist, artist)
                setImageViewResource(
                    R.id.music_widget_play,
                    if (playing) R.drawable.ic_music_pause else R.drawable.ic_music_play
                )
                // RemoteViews 没有 setAlpha(id, float) —— 那方法在 RemoteViews 上
                // 不存在。API 31 起要走 setFloat(id, "setAlpha", v)；低版本直接
                // 不动 alpha（没有歌时图标本来也是 play，观感可以接受）。
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    setFloat(
                        R.id.music_widget_play,
                        "setAlpha",
                        if (hasTrack) 1f else 0.55f
                    )
                }
                // 没歌时把标题颜色调淡，比 alpha 兼容性更好。
                setTextColor(
                    R.id.music_widget_title,
                    if (hasTrack) Color.parseColor("#F8FAFC")
                    else Color.parseColor("#94A3B8")
                )
            }
            appWidgetManager.updateAppWidget(id, views)
        }
    }

    companion object {
        const val KEY_HAS_TRACK = "music_has_track"
        const val KEY_TITLE = "music_title"
        const val KEY_ARTIST = "music_artist"
        const val KEY_PLAYING = "music_is_playing"
        const val KEY_DURATION_MS = "music_duration_ms"
        const val KEY_POSITION_MS = "music_position_ms"
    }
}
