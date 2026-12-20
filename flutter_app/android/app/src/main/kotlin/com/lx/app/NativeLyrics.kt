package com.lx.app

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.nio.ByteBuffer
import java.nio.charset.Charset
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.util.concurrent.Executors

/**
 * 原生歌词（2026-12-19，第 9 块剩余项）。
 *
 * 以前歌词由 Dart 加载、解析、按播放位置算当前行，再经 MethodChannel 推给桌面浮窗和
 * 小组件。原生服务单独跑起来（强停后点小组件）时没有 Flutter engine，歌词就停在
 * 上一首 / 最后一行。这里把这条显示链搬进原生：
 *
 * - 和 Dart 读同一份歌词文件（本地同名 .lrc / `music_cache/lyrics_<serverId>.lrc`）；
 * - 云歌缓存没有时，原生用同一份登录态去 GET `/api/music/:id/lyrics`，并写回同一缓存；
 * - 解析规则与 `lyrics_service.dart` 的 parse 保持一致（多时间标签、offset、逐字标签）；
 * - 每秒只按播放位置算当前句 / 下一句，换行才更新小组件和浮窗，不把位置写进通知。
 *
 * Dart 在 native 模式下不再写小组件的歌词两键，也不再用 Dart 的 `DesktopLyricsService.sync`
 * 驱动浮窗（Dart 回退模式仍走原路）。这里不是第二份歌词数据，只是同一份文件的第二个读者。
 */

data class NativeLyricLine(val startMs: Long, val text: String)

class NativeLyrics(val lines: List<NativeLyricLine>) {
    val isEmpty: Boolean get() = lines.isEmpty()

    /** 与 Dart `activeLyricIndex` 完全一致：最后一个 start <= position 的行，早于首句返回 -1。 */
    fun activeIndex(positionMs: Long): Int {
        var found = -1
        for (i in lines.indices) {
            if (lines[i].startMs <= positionMs) found = i else break
        }
        return found
    }

    companion object {
        val EMPTY = NativeLyrics(emptyList())
    }
}

object NativeLyricsParser {
    private const val TAG = "NativeLyrics"

    // 与 Dart lyrics_service.dart 的三个正则保持同形（包括 . : 小数位的处理）。
    private val lineTimeRe = Regex("""\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]""")
    private val tagRe = Regex("""^\[([a-zA-Z]+):(.*)\]$""")
    private val wordTimeRe = Regex("""<(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?>""")

    private data class TimedLine(val startMs: Long, val text: String)

    private fun durationFromMatch(m: MatchResult): Long? {
        val minutes = m.groupValues[1].toLongOrNull() ?: return null
        val seconds = m.groupValues[2].toLongOrNull() ?: return null
        val fracRaw = m.groupValues[3]
        val millis = when (fracRaw.length) {
            1 -> (fracRaw.toLongOrNull() ?: 0L) * 100L
            2 -> (fracRaw.toLongOrNull() ?: 0L) * 10L
            else -> fracRaw.toLongOrNull() ?: 0L
        }
        return minutes * 60_000L + seconds * 1_000L + millis
    }

    /**
     * 与 Dart parse 同义：兼容一行多个时间标签、增强型 LRC 的逐字标签、[offset:]。
     * offset 与 Dart 口径一致：「正数让歌词提前」（start - offset）。
     * 2026-12-20 复核 LRC 规范/主流实现后确认此方向正确（#88 不是 bug）。
     */
    fun parse(raw: String): NativeLyrics {
        var offsetMs = 0L
        val collected = ArrayList<TimedLine>()
        for (line in raw.lineSequence()) {
            val trimmed = line.trim()
            if (trimmed.isEmpty()) continue

            val tag = tagRe.matchEntire(trimmed)
            if (tag != null) {
                val key = tag.groupValues[1].lowercase()
                val value = tag.groupValues[2].trim()
                if (key == "offset") {
                    value.replace("+", "").toLongOrNull()?.let { offsetMs = it }
                }
                continue
            }

            val matches = lineTimeRe.findAll(trimmed).toList()
            if (matches.isEmpty()) continue

            val withoutLineTimes = lineTimeRe.replace(trimmed, "").trim()
            val text = wordTimeRe.replace(withoutLineTimes, "").trim()
            for (m in matches) {
                val start = durationFromMatch(m) ?: continue
                collected.add(TimedLine(start - offsetMs, text))
            }
        }

        if (collected.isEmpty()) return NativeLyrics.EMPTY

        collected.sortBy { it.startMs }
        val deduped = ArrayList<TimedLine>(collected.size)
        for (line in collected) {
            if (deduped.isNotEmpty() &&
                deduped.last().startMs == line.startMs &&
                deduped.last().text == line.text
            ) continue
            deduped.add(line)
        }
        val lines = deduped.map {
            NativeLyricLine(maxOf(0L, it.startMs), it.text)
        }
        return NativeLyrics(lines)
    }

    fun parseFile(file: File): NativeLyrics? {
        if (!file.isFile) return null
        return try {
            val bytes = file.readBytes()
            val raw = decodeUtf8Strict(bytes) ?: decodeGbk(bytes)
            if (raw == null) {
                Log.w(TAG, "歌词既不是合法 UTF-8 也不是 GBK，按 Dart 同规则拒绝：${file.path}")
                NativeLyrics.EMPTY
            } else {
                parse(raw)
            }
        } catch (e: Exception) {
            Log.w(TAG, "读歌词失败 ${file.path}: ${e.message}")
            null
        }
    }

    /** 与 Dart `_decodeBytes` 一样先去 UTF-8 BOM，再严格解码。 */
    private fun decodeUtf8Strict(bytes: ByteArray): String? {
        val start = if (bytes.size >= 3 &&
            bytes[0] == 0xEF.toByte() &&
            bytes[1] == 0xBB.toByte() &&
            bytes[2] == 0xBF.toByte()
        ) 3 else 0
        val decoder = Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
        return try {
            decoder.decode(ByteBuffer.wrap(bytes, start, bytes.size - start)).toString()
        } catch (e: CharacterCodingException) {
            null
        }
    }

    /** #75：非 UTF-8 时按 GB18030（GBK 超集）兜底；解不动返回 null，不吐乱码。 */
    private fun decodeGbk(bytes: ByteArray): String? {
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
}

/**
 * 原生自己可读的歌词设置镜像（强停后服务仍能拿到）。
 *
 * 值仍由 Dart 的 AppSettings 负责同步；这里只保存一份，供没有 Flutter engine 时读取。
 * `widgetLyricEnabled` 控制小组件那一行是否显示，`desktopLyricsEnabled` 同时决定浮窗和
 * 通知/小组件的「词」按钮亮不亮；字号、颜色与 Dart 设置页同一份语义。
 */
object NativeLyricsSettings {
    private const val PREFS = "lx_native_lyrics"
    private const val K_WIDGET = "widget_lyric_enabled"
    private const val K_DESKTOP = "desktop_lyrics_enabled"
    private const val K_SCALE = "desktop_text_scale"
    private const val K_COLOR = "desktop_color"
    private const val K_LOCAL_PATHS = "local_lyric_paths"

    private fun sp(ctx: Context) =
        ctx.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun applyFromDart(
        ctx: Context,
        widgetLyricEnabled: Boolean,
        desktopLyricsEnabled: Boolean,
        textScale: Int,
        color: Int,
    ): Boolean {
        val scale = textScale.coerceIn(60, 200)
        val s = sp(ctx)
        val changed = s.getBoolean(K_WIDGET, false) != widgetLyricEnabled ||
            s.getBoolean(K_DESKTOP, false) != desktopLyricsEnabled ||
            s.getInt(K_SCALE, 100) != scale ||
            s.getInt(K_COLOR, 0xFFFFFFFF.toInt()) != color
        if (changed) {
            s.edit()
                .putBoolean(K_WIDGET, widgetLyricEnabled)
                .putBoolean(K_DESKTOP, desktopLyricsEnabled)
                .putInt(K_SCALE, scale)
                .putInt(K_COLOR, color)
                .commit()
        }
        return changed
    }

    fun widgetLyricEnabled(ctx: Context): Boolean =
        sp(ctx).getBoolean(K_WIDGET, false)

    fun desktopLyricsEnabled(ctx: Context): Boolean =
        sp(ctx).getBoolean(K_DESKTOP, false)

    fun textScale(ctx: Context): Int = sp(ctx).getInt(K_SCALE, 100)

    fun color(ctx: Context): Int = sp(ctx).getInt(K_COLOR, 0xFFFFFFFF.toInt())

    /** Dart 手动选过的本地歌词路径映射（按 track.id）。原生没有 Hive，只镜像这份小 JSON。 */
    fun setLocalPaths(ctx: Context, paths: Map<String, String>): Boolean {
        val obj = JSONObject()
        for ((k, v) in paths) {
            if (k.isNotBlank() && v.isNotBlank()) obj.put(k, v)
        }
        val newJson = obj.toString()
        val s = sp(ctx)
        if (s.getString(K_LOCAL_PATHS, "") == newJson) return false
        s.edit().putString(K_LOCAL_PATHS, newJson).commit()
        return true
    }

    fun localPathFor(ctx: Context, trackId: String): String? {
        if (trackId.isBlank()) return null
        val raw = sp(ctx).getString(K_LOCAL_PATHS, "") ?: ""
        if (raw.isEmpty()) return null
        return try {
            JSONObject(raw).optString(trackId).takeIf { it.isNotBlank() }
        } catch (e: Exception) {
            null
        }
    }
}

/**
 * 原生歌词加载：本地同名 .lrc / 手动选过的路径 / 云端本地缓存；云歌缓存缺失时用同一份
 * 登录态拉 `/api/music/:id/lyrics` 并写回 Dart 也会读的同一个缓存文件。
 */
object NativeLyricsLoader {
    private const val TAG = "NativeLyrics"
    private const val CONNECT_TIMEOUT_MS = 10_000
    private const val READ_TIMEOUT_MS = 20_000

    /**
     * 返回 null = **加载失败**（网络 / HTTP / 读盘异常，界面要显示「歌词加载失败」）；
     * 返回 [NativeLyrics.EMPTY] = 明确没有歌词（本地没有 .lrc，或服务端 404 + error=这首歌没有歌词）。
     * ⚠️ 2026-12-19：以前失败也返回 EMPTY，浮窗就显示「没有歌词」—— 把断网 / 500 伪装成没词，不允许。
     */
    fun load(
        ctx: Context,
        trackId: String,
        serverId: String,
        sha256: String,
        audioPath: String,
    ): NativeLyrics? {
        return try {
            if (serverId.isNotBlank()) loadCloud(ctx, serverId, sha256)
            else loadLocal(ctx, trackId, audioPath)
        } catch (e: Exception) {
            Log.w(TAG, "加载歌词异常 track=$trackId: ${e.message}")
            null
        }
    }

    private fun loadLocal(ctx: Context, trackId: String, audioPath: String): NativeLyrics? {
        if (audioPath.isNotBlank()) {
            val sep = audioPath.lastIndexOf('/')
            val dot = audioPath.lastIndexOf('.')
            val stem = if (dot > sep) audioPath.substring(0, dot) else audioPath
            val sidecar = File("$stem.lrc")
            if (sidecar.isFile) {
                return NativeLyricsParser.parseFile(sidecar)
            }
        }
        val picked = NativeLyricsSettings.localPathFor(ctx, trackId)
        if (picked != null) {
            val f = File(picked)
            if (f.isFile) return NativeLyricsParser.parseFile(f)
        }
        return NativeLyrics.EMPTY
    }

    private fun loadCloud(ctx: Context, serverId: String, sha256: String): NativeLyrics? {
        val dir = File(ctx.filesDir, "music_cache")
        val fresh = File(dir, "lyrics_$serverId.lrc")
        if (fresh.isFile) return NativeLyricsParser.parseFile(fresh)
        val legacyKey = if (sha256.isNotBlank()) sha256 else "id_$serverId"
        val legacy = File(dir, "$legacyKey.lrc")
        if (legacy.isFile) return NativeLyricsParser.parseFile(legacy)

        // 2026-12-19：只有服务端明确说没有歌词才返回 null（→ EMPTY）；其它错误抛到这里变成加载失败（返回 null），
        // 不写缓存 —— 下次 reload / 换歌还会再试。
        val lrc = try {
            fetchLyrics(ctx, serverId)
        } catch (e: Exception) {
            Log.w(TAG, "取歌词失败 $serverId: ${e.message}")
            return null
        } ?: return NativeLyrics.EMPTY
        try {
            dir.mkdirs()
            fresh.writeText(lrc, Charsets.UTF_8)
        } catch (e: Exception) {
            Log.w(TAG, "写歌词缓存失败 $serverId: ${e.message}")
        }
        return NativeLyricsParser.parse(lrc)
    }

    /**
     * 取云歌歌词。返回 null = 服务端明确说「这首歌没有歌词」（404 + error=="这首歌没有歌词"，
     * 与 Dart `music_api_service.dart` 的 getLyrics 同口径）；其它 HTTP / 网络 / 未登录一律抛异常。
     */
    private fun fetchLyrics(ctx: Context, serverId: String): String? {
        val userId = NativePlaybackStore.authUserId(ctx).trim()
        val sessionId = NativePlaybackStore.authSessionId(ctx).trim()
        val base = NativePlaybackStore.authBaseUrl(ctx).trim().trimEnd('/')
        val device = NativePlaybackStore.authDeviceType(ctx).trim().ifBlank { "mobile" }
        if (userId.isEmpty() || sessionId.isEmpty() || base.isEmpty()) {
            throw IOException("未登录或缺少服务器地址")
        }
        val url = URL(
            "$base/api/music/${URLEncoder.encode(serverId, "UTF-8")}/lyrics?userId=" +
                URLEncoder.encode(userId, "UTF-8")
        )
        val conn = (url.openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = CONNECT_TIMEOUT_MS
            readTimeout = READ_TIMEOUT_MS
            setRequestProperty("x-user-id", userId)
            setRequestProperty("x-client-session-id", sessionId)
            setRequestProperty("x-device-type", device)
            setRequestProperty("Accept", "application/json")
        }
        try {
            val code = conn.responseCode
            if (code == 404) {
                val body = conn.errorStream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() } ?: ""
                val err = try {
                    JSONObject(body).optString("error", "")
                } catch (e: Exception) {
                    ""
                }
                if (err == "这首歌没有歌词") return null
                throw IOException("HTTP 404（$err）")
            }
            if (code !in 200..299) throw IOException("HTTP $code")
            val body = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            val lrc = JSONObject(body).optString("lrc", "")
            if (lrc.isBlank()) return null
            Log.i(TAG, "原生取歌词成功 track=$serverId bytes=${lrc.toByteArray(Charsets.UTF_8).size}")
            return lrc
        } finally {
            conn.disconnect()
        }
    }
}

/**
 * 原生歌词的唯一调度者（只在 native 引擎下创建）。
 *
 * 输入只有「播放位置」和当前 track；输出是小组件歌词两键、桌面歌词浮窗与 bridge 的
 * `lyricLine/lyricNext`（快照带给 Dart）。换歌 / reload 走单线程加载，回调前核对
 * generation，慢的旧歌结果不会盖到新歌。
 */
class NativeLyricsController(
    context: Context,
    private val positionMs: () -> Long,
) {
    private val app = context.applicationContext
    private val handler = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()
    private var released = false
    private var activeTrackId = ""
    private var generation = 0
    private var loaded = false
    /** 2026-12-19：本次加载失败（网络 / HTTP / 读盘），与「明确没有歌词」区分开显示。 */
    private var loadFailed = false
    private var lyrics: NativeLyrics = NativeLyrics.EMPTY
    private var lastDesktopText: String? = null
    private var lastDesktopNext: String? = null
    /** 已应用到浮窗的字号 / 颜色（Int.MIN_VALUE = 还没应用过；首次显示时必设一次）。 */
    private var appliedTextScale = Int.MIN_VALUE
    private var appliedColor = Int.MIN_VALUE

    /** 由 LxNativePlayer.pushSnapshot 的每秒 / 每次状态变化回调。 */
    fun onPositionChanged(posMs: Long) {
        if (released) return
        val id = NativePlaybackStore.lastTrackId(app)
        if (id != activeTrackId) {
            activeTrackId = id
            loaded = false
            loadFailed = false
            lyrics = NativeLyrics.EMPTY
            generation++
            // 换歌先清掉上一首的字（保留浮窗位置），加载完再显示新句。
            applyDisplay(posMs)
            if (id.isNotBlank()) load(id, generation)
            return
        }
        if (loaded) applyDisplay(posMs)
    }

    /** 设置 / 字号颜色 / 本地路径变化：不重读文件，立刻按当前位置重画。 */
    fun refreshNow() {
        if (released) return
        val pos = positionMs()
        if (activeTrackId.isEmpty() || activeTrackId != NativePlaybackStore.lastTrackId(app)) {
            onPositionChanged(pos)
            return
        }
        // 即使还没加载完也要重画：设置从开→关时得立刻把旧浮窗收掉。
        applyDisplay(pos)
    }

    /** 歌词文件 / 服务端歌词变化后重新加载当前曲目（过期结果由 generation 丢弃）。 */
    fun reloadNow() {
        if (released) return
        val id = NativePlaybackStore.lastTrackId(app)
        activeTrackId = id
        loaded = false
        loadFailed = false
        lyrics = NativeLyrics.EMPTY
        generation++
        applyDisplay(positionMs())
        if (id.isNotBlank()) load(id, generation)
    }

    private fun load(id: String, gen: Int) {
        val serverId = NativePlaybackStore.lastServerId(app)
        val sha = NativePlaybackStore.lastSha256(app)
        val path = NativePlaybackStore.lastPath(app)
        try {
            executor.execute {
                val loadedLyrics = NativeLyricsLoader.load(app, id, serverId, sha, path)
                handler.post {
                    if (released || gen != generation) return@post
                    // 2026-12-19：null = 加载失败（不是「没有歌词」）；EMPTY 才是明确没有歌词。
                    if (loadedLyrics == null) {
                        lyrics = NativeLyrics.EMPTY
                        loadFailed = true
                    } else {
                        lyrics = loadedLyrics
                        loadFailed = false
                    }
                    loaded = true
                    applyDisplay(positionMs())
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "歌词加载未排队: ${e.message}")
        }
    }

    private fun applyDisplay(posMs: Long) {
        val desktopOn = NativeLyricsSettings.desktopLyricsEnabled(app)
        val widgetOn = NativeLyricsSettings.widgetLyricEnabled(app)
        // 2026-12-19：加载失败时不能显示成「没有歌词」—— hasLines 为 false，浮窗文案走「歌词加载失败」。
        val hasLines = loaded && !loadFailed && !lyrics.isEmpty
        val found = if (loaded) lyrics.activeIndex(posMs) else -1
        val index = if (found < 0) 0 else found
        // 小组件 / 快照用「真正唱到的那句」：还没到首句时为空（与 Dart `_currentLyricLine` 一致）；
        // 桌面浮窗允许预览首句（与 Dart `DesktopLyricsService.sync` 一致）。
        val currentLine = if (hasLines && found >= 0) lyrics.lines[found].text else ""
        val line = if (hasLines) lyrics.lines[index].text else ""
        val next = if (hasLines && index + 1 < lyrics.lines.size) {
            lyrics.lines[index + 1].text
        } else ""

        MusicWidgetProviderBase.pushLyricsFromNative(app, if (widgetOn) currentLine else "", desktopOn)
        MusicNotificationBridge.lyricLine = currentLine
        MusicNotificationBridge.lyricNext = next
        MusicNotificationBridge.lyricIndex = if (hasLines) found else -1
        MusicNotificationBridge.applyLyricsOn(desktopOn)

        if (!desktopOn) {
            if (DesktopLyrics.isShowing) DesktopLyrics.hide()
            lastDesktopText = null
            lastDesktopNext = null
            return
        }
        if (!DesktopLyrics.canShow(app)) return
        if (!loaded) {
            if (DesktopLyrics.isShowing) {
                DesktopLyrics.update("", "")
                lastDesktopText = ""
                lastDesktopNext = ""
            }
            return
        }

        val text = when {
            hasLines -> line
            loadFailed -> "歌词加载失败"
            else -> "没有歌词"
        }
        val nextText = if (hasLines) next else ""
        val wasShowing = DesktopLyrics.isShowing
        if (wasShowing) {
            if (text != lastDesktopText || nextText != lastDesktopNext) {
                DesktopLyrics.update(text, nextText)
            }
        } else {
            DesktopLyrics.show(app, text, nextText)
        }
        lastDesktopText = text
        lastDesktopNext = nextText
        // 2026-12-19：只在首次显示 / 设置值真的变了才重设字号颜色（以前每秒 applyDisplay 都调一次）。
        // 首次 show 的 createView 已排进同一个主线程 Looper 队列，这里紧接着排的 setTextScale/setColor
        // 在它后面执行，视图已建好 —— 不会像旧实现那样落在 null TextView 上。
        val scale = NativeLyricsSettings.textScale(app)
        val color = NativeLyricsSettings.color(app)
        if (!wasShowing || scale != appliedTextScale) {
            DesktopLyrics.setTextScale(scale)
            appliedTextScale = scale
        }
        if (!wasShowing || color != appliedColor) {
            DesktopLyrics.setColor(color)
            appliedColor = color
        }
    }

    fun release() {
        if (released) return
        released = true
        generation++
        executor.shutdownNow()
        handler.removeCallbacksAndMessages(null)
        if (DesktopLyrics.isShowing) DesktopLyrics.hide()
    }

    companion object {
        private const val TAG = "NativeLyrics"
    }
}
