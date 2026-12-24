package com.lx.app

import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.SharedPreferences
import android.net.Uri
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetLaunchIntent
import es.antonborri.home_widget.HomeWidgetProvider
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * 桌面天气小组件（2026-12-24 新增）。
 *
 * 数据由 Dart 侧 `WeatherWidgetService` 写入 home_widget 的 SharedPreferences，
 * 这里只负责按尺寸渲染 RemoteViews；点小组件任意位置走 `lxai://weather`
 * 深链进入 App 的天气详情页。
 *
 * 五种预设尺寸（参考 LG 自带天气小部件的布局）：
 * | 尺寸 | 类 | 布局 |
 * |---|---|---|
 * | 2×1 迷你 | [LxWeatherWidgetMiniProvider] | 图标 + 温度 + 天气/地点 |
 * | 3×1 标准 | [LxWeatherWidgetProvider] | 图标 + 大温度 + 天气/地点/高低温 |
 * | 3×2 中号 | [LxWeatherWidgetMediumProvider] | 当前天气 + 地点/高低温/体感/AQI |
 * | 5×1 天气时钟 | [LxWeatherWidgetWideProvider] | 左时钟日期 + 右天气 |
 * | 5×2 天气预报 | [LxWeatherWidgetForecastProvider] | 当前天气 + 三天预报 |
 *
 * ⚠️ 每种尺寸必须是独立 receiver（appwidget-provider 静态声明），
 * 和音乐小组件同一套约束。
 *
 * ⚠️ RemoteViews 只允许 @RemoteView 标注过的控件：这里只用 LinearLayout /
 * TextView / ImageView / TextClock，别加 `<View>`、`<Space>` 这类占位控件，
 * 否则桌面会直接报「载入窗口小部件时出现问题」。
 */
enum class WeatherWidgetForm {
    MINI,
    STANDARD,
    MEDIUM,
    WIDE,
    FORECAST,
}

abstract class WeatherWidgetProviderBase : HomeWidgetProvider() {

    protected abstract val form: WeatherWidgetForm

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
        val openWeather = HomeWidgetLaunchIntent.getActivity(
            context,
            MainActivity::class.java,
            Uri.parse("lxai://weather")
        )
        views.setOnClickPendingIntent(R.id.weather_widget_root, openWeather)

        val hasData = widgetData.getBoolean(KEY_HAS_DATA, false)
        val iconName = if (hasData) widgetData.getString(KEY_ICON, null) else null
        val temp = if (hasData) widgetData.getString(KEY_TEMP, null) ?: "--" else "--"
        val condition = if (hasData) {
            widgetData.getString(KEY_CONDITION, null) ?: ""
        } else {
            "打开 App 获取天气"
        }
        val place = if (hasData) widgetData.getString(KEY_PLACE, null) ?: "" else ""
        val range = if (hasData) widgetData.getString(KEY_RANGE, null) ?: "" else ""
        val feels = if (hasData) widgetData.getString(KEY_FEELS, null) ?: "" else ""
        val aqi = if (hasData) widgetData.getString(KEY_AQI, null) ?: "" else ""
        val updated = if (hasData) widgetData.getString(KEY_UPDATED, null) ?: "" else ""

        // 每个布局只 set 自己有的控件 id（RemoteViews 对缺失 id 会在 apply 时抛 ActionException）。
        views.setImageViewResource(R.id.weather_widget_icon, iconRes(iconName))
        views.setTextViewText(R.id.weather_widget_temp, temp)

        when (form) {
            WeatherWidgetForm.MINI -> {
                views.setTextViewText(R.id.weather_widget_condition, condition)
                views.setTextViewText(R.id.weather_widget_place, place)
            }
            WeatherWidgetForm.STANDARD -> {
                views.setTextViewText(R.id.weather_widget_condition, condition)
                views.setTextViewText(R.id.weather_widget_place, place)
                views.setTextViewText(R.id.weather_widget_range, range)
            }
            WeatherWidgetForm.MEDIUM -> {
                views.setTextViewText(R.id.weather_widget_condition, condition)
                views.setTextViewText(R.id.weather_widget_place, place)
                views.setTextViewText(R.id.weather_widget_range, range)
                views.setTextViewText(R.id.weather_widget_feels, feels)
                views.setTextViewText(R.id.weather_widget_aqi, aqi)
                views.setTextViewText(R.id.weather_widget_updated, updated)
            }
            WeatherWidgetForm.WIDE -> {
                views.setTextViewText(R.id.weather_widget_condition, condition)
                views.setTextViewText(R.id.weather_widget_place, place)
                views.setTextViewText(R.id.weather_widget_range, range)
                views.setTextViewText(
                    R.id.weather_widget_date,
                    SimpleDateFormat("M月d日 EEE", Locale.CHINA).format(Date())
                )
            }
            WeatherWidgetForm.FORECAST -> {
                views.setTextViewText(R.id.weather_widget_condition, condition)
                views.setTextViewText(R.id.weather_widget_place, place)
                views.setTextViewText(R.id.weather_widget_range, range)
                views.setTextViewText(R.id.weather_widget_aqi, aqi)
                views.setTextViewText(R.id.weather_widget_updated, updated)
                bindDay(views, widgetData, hasData, 1)
                bindDay(views, widgetData, hasData, 2)
                bindDay(views, widgetData, hasData, 3)
            }
        }
    }

    private fun bindDay(
        views: RemoteViews,
        widgetData: SharedPreferences,
        hasData: Boolean,
        index: Int,
    ) {
        val prefix = "weather_widget_day${index}_"
        val labelId = when (index) {
            1 -> R.id.weather_widget_day1_label
            2 -> R.id.weather_widget_day2_label
            else -> R.id.weather_widget_day3_label
        }
        val iconId = when (index) {
            1 -> R.id.weather_widget_day1_icon
            2 -> R.id.weather_widget_day2_icon
            else -> R.id.weather_widget_day3_icon
        }
        val rangeId = when (index) {
            1 -> R.id.weather_widget_day1_range
            2 -> R.id.weather_widget_day2_range
            else -> R.id.weather_widget_day3_range
        }
        val label = if (hasData) widgetData.getString(prefix + "label", null) ?: "" else ""
        val icon = if (hasData) widgetData.getString(prefix + "icon", null) else null
        val range = if (hasData) widgetData.getString(prefix + "range", null) ?: "" else ""
        views.setTextViewText(labelId, label)
        views.setImageViewResource(iconId, iconRes(icon))
        views.setTextViewText(rangeId, range)
    }

    companion object {
        const val KEY_HAS_DATA = "weather_widget_has_data"
        const val KEY_ICON = "weather_widget_icon"
        const val KEY_TEMP = "weather_widget_temp"
        const val KEY_CONDITION = "weather_widget_condition"
        const val KEY_PLACE = "weather_widget_place"
        const val KEY_RANGE = "weather_widget_range"
        const val KEY_FEELS = "weather_widget_feels"
        const val KEY_AQI = "weather_widget_aqi"
        const val KEY_UPDATED = "weather_widget_updated"

        fun iconRes(name: String?): Int = when (name) {
            "clear" -> R.drawable.ic_wx_sunny
            "partly" -> R.drawable.ic_wx_partly
            "fog" -> R.drawable.ic_wx_fog
            "drizzle" -> R.drawable.ic_wx_drizzle
            "rain" -> R.drawable.ic_wx_rain
            "snow" -> R.drawable.ic_wx_snow
            "thunder" -> R.drawable.ic_wx_thunder
            "night" -> R.drawable.ic_wx_night
            else -> R.drawable.ic_wx_cloudy
        }
    }
}

class LxWeatherWidgetMiniProvider : WeatherWidgetProviderBase() {
    override val form = WeatherWidgetForm.MINI
    override val layoutRes = R.layout.lx_weather_widget_mini
}

class LxWeatherWidgetProvider : WeatherWidgetProviderBase() {
    override val form = WeatherWidgetForm.STANDARD
    override val layoutRes = R.layout.lx_weather_widget
}

class LxWeatherWidgetMediumProvider : WeatherWidgetProviderBase() {
    override val form = WeatherWidgetForm.MEDIUM
    override val layoutRes = R.layout.lx_weather_widget_medium
}

class LxWeatherWidgetWideProvider : WeatherWidgetProviderBase() {
    override val form = WeatherWidgetForm.WIDE
    override val layoutRes = R.layout.lx_weather_widget_wide
}

class LxWeatherWidgetForecastProvider : WeatherWidgetProviderBase() {
    override val form = WeatherWidgetForm.FORECAST
    override val layoutRes = R.layout.lx_weather_widget_forecast
}
