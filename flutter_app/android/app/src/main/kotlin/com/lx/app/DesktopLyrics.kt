package com.lx.app

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.TextView

/**
 * 桌面歌词浮窗。
 *
 * ## 为什么是原生 `WindowManager.addView` 而不是第二个 Flutter 引擎
 *
 * 用户 2026-11-29 明确：**走 Android 原生 WindowManager.addView，不引第二个
 * Flutter 引擎、不用第三方悬浮窗包。**
 *
 * 理由是账算不过来：第二个 FlutterEngine 常驻要多占 80~150 MB 内存（这台
 * V60 只有 8 GB，还开着音乐解码），而歌词浮窗要显示的东西只有两行字。原生
 * 两个 TextView 就够，还天然支持「不受 Activity 生命周期影响」——
 * Flutter 的 Overlay 一退到后台就没了。
 *
 * ## 它不持有任何状态
 *
 * 和 `MusicNotificationBridge` 一个原则：**原生只画，Dart 是唯一真相源。**
 * 歌词文本、当前行、播放位置全由 Dart 推过来（[update]），这里只负责把
 * 「当前行 + 下一行」画在屏幕上。
 *
 * ## 拖动与吸附
 *
 * 用户手指拖动位置，松手后贴到最近的左右边缘（歌词浮窗在中间会挡视线）。
 * 位置**不持久化** —— 每次开启都回到默认位置（底部居中偏上）。理由：持久化
 * 位置要再加一份 SharedPreferences 与 Android 的分屏/旋转坐标换算，
 * 而用户一年也未必调一次位置。
 */
object DesktopLyrics {

    private const val TAG = "DesktopLyrics"

    /** Dart 侧方法通道名。 */
    const val CHANNEL = "com.lx.app/desktop_lyrics"

    private var windowManager: WindowManager? = null
    private var rootView: View? = null
    private var currentLine: TextView? = null
    private var nextLine: TextView? = null
    private var layoutParams: WindowManager.LayoutParams? = null

    private val mainHandler = Handler(Looper.getMainLooper())

    /** 是否显示中。 */
    @Volatile
    var isShowing: Boolean = false
        private set

    /**
     * 能不能显示 —— 需要「显示在其他应用上层」权限。
     *
     * Android 11 起 `SYSTEM_ALERT_WINDOW` 里「显示在其他应用上层」和
     * 「显示在锁屏上」是两个开关，这里只要求前者（歌词不需要上锁屏）。
     */
    fun canShow(context: Context): Boolean = Settings.canDrawOverlays(context)

    /**
     * 显示（或更新）桌面歌词。
     *
     * @param text 当前行；空字符串表示"暂时没有歌词"，浮窗保留但不显示字。
     * @param next 下一行，用来给用户一点上下文；不需要就传空。
     */
    fun show(context: Context, text: String, next: String) {
        if (!canShow(context)) {
            Log.w(TAG, "没有悬浮窗权限，无法显示桌面歌词")
            return
        }
        mainHandler.post {
            try {
                if (!isShowing) createView(context)
                update(text, next)
                isShowing = true
            } catch (e: Exception) {
                Log.e(TAG, "显示桌面歌词失败: ${e.localizedMessage}")
                hide()
            }
        }
    }

    /** 只改文字，不重建视图 —— 每句歌词都调这个，不能每次都 addView。 */
    fun update(text: String, next: String) {
        mainHandler.post {
            currentLine?.text = text
            nextLine?.text = next
            // 没有歌词时整块透明，但**不移除视图** —— 移除再添加会让浮窗闪一下，
            // 而且用户拖动好的位置会重置。
            val alpha = if (text.isEmpty()) 0f else 1f
            currentLine?.alpha = alpha
            nextLine?.alpha = if (text.isEmpty()) 0f else 0.55f
        }
    }

    fun hide() {
        mainHandler.post {
            try {
                rootView?.let { windowManager?.removeView(it) }
            } catch (e: Exception) {
                Log.w(TAG, "移除浮窗失败: ${e.localizedMessage}")
            }
            rootView = null
            currentLine = null
            nextLine = null
            layoutParams = null
            isShowing = false
        }
    }

    /** 改字号。百分比 100 = 默认 17sp。 */
    fun setTextScale(percent: Int) {
        mainHandler.post {
            val sp = (17f * (percent.coerceIn(60, 200) / 100f))
            currentLine?.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp)
            nextLine?.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp * 0.78f)
        }
    }

    /** 改颜色（Dart 传 ARGB int）。 */
    fun setColor(color: Int) {
        mainHandler.post {
            currentLine?.setTextColor(color)
            nextLine?.setTextColor(
                Color.argb(
                    (Color.alpha(color) * 0.62f).toInt(),
                    Color.red(color),
                    Color.green(color),
                    Color.blue(color)
                )
            )
        }
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun createView(context: Context) {
        val wm = context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
        windowManager = wm

        // 竖排两行：当前行（大、亮）+ 下一行（小、淡）。
        val column = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setPadding(dp(context, 14), dp(context, 8), dp(context, 14), dp(context, 10))
        }

        val cur = TextView(context).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 17f)
            setTypeface(typeface, Typeface.BOLD)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            gravity = Gravity.CENTER
            // 描边靠阴影做：纯白字压在亮背景壁纸上会看不清。
            setShadowLayer(6f, 0f, 1f, Color.argb(230, 0, 0, 0))
            includeFontPadding = false
        }
        val nxt = TextView(context).apply {
            setTextColor(Color.argb(160, 255, 255, 255))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            gravity = Gravity.CENTER
            setShadowLayer(6f, 0f, 1f, Color.argb(200, 0, 0, 0))
            includeFontPadding = false
        }
        column.addView(cur)
        column.addView(nxt)
        currentLine = cur
        nextLine = nxt

        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            // O 起要用 OVERLAY 类型；用旧的 PHONE 类型会直接抛 BadTokenException。
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }

        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            type,
            // NOT_FOCUSABLE：不抢焦点，浮窗在时键盘、输入框照常用。
            // NOT_TOUCH_MODAL：浮窗之外的点击照常传给下面的 App。
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
            // 底部往上留一段，避开输入法和导航栏。
            y = dp(context, 160)
        }
        layoutParams = params

        // 拖动：跟手挪 x / y，松手贴边。
        var downX = 0f
        var downY = 0f
        var startX = 0
        var startY = 0
        column.setOnTouchListener { _, event ->
            when (event.action) {
                MotionEvent.ACTION_DOWN -> {
                    downX = event.rawX
                    downY = event.rawY
                    startX = params.x
                    startY = params.y
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    params.x = startX + (event.rawX - downX).toInt()
                    params.y = startY - (event.rawY - downY).toInt()
                    try {
                        wm.updateViewLayout(column, params)
                    } catch (e: Exception) {
                        Log.w(TAG, "拖动更新失败: ${e.localizedMessage}")
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    snapToEdge(context, wm, column, params)
                    true
                }
                else -> false
            }
        }

        rootView = column
        try {
            wm.addView(column, params)
        } catch (e: Exception) {
            Log.e(TAG, "addView 失败: ${e.localizedMessage}")
            rootView = null
            throw e
        }
    }

    /**
     * 松手后横向贴到最近的一侧。
     *
     * 为什么只贴左右不贴上下：歌词浮窗停屏幕中间会挡内容，但垂直位置是他自己
     * 调的（往上挪开键盘、往下贴近导航条），不该被自动改。
     */
    private fun snapToEdge(
        context: Context,
        wm: WindowManager,
        view: View,
        params: WindowManager.LayoutParams
    ) {
        val width = context.resources.displayMetrics.widthPixels
        // params.x 是相对 gravity 中心的偏移。左边时把 x 设成 -(屏宽 - 视图宽)/2。
        view.post {
            val viewWidth = view.width
            val halfSpan = ((width - viewWidth) / 2).coerceAtLeast(0)
            params.x = if (params.x > 0) halfSpan else -halfSpan
            try {
                wm.updateViewLayout(view, params)
            } catch (e: Exception) {
                Log.w(TAG, "贴边失败: ${e.localizedMessage}")
            }
        }
    }

    private fun dp(context: Context, value: Int): Int =
        (value * context.resources.displayMetrics.density).toInt()
}