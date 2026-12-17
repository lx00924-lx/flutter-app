package com.lx.app

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.Log
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.cache.Cache
import androidx.media3.datasource.cache.CacheEvictor
import androidx.media3.datasource.cache.CacheSpan
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder

/**
 * 原生云歌的「票」：B 方案纵向切片（2026-12-18）。
 *
 * 为什么要原生自己换票：以前云端曲目的播放地址是 Dart 调 `/api/music/list` 时
 * 顺带签出来的（6 小时有效）；App 界面不在 / 进程被强停后 Dart 不会跑，
 * 原生只有旧地址，过期就播不了。B 方案让原生凭同一份登录态自己去换新票。
 *
 * ⚠️ 这里**不是**把账号密码交给原生：
 * - 凭证只有 App 登录时服务端签发的 clientSessionId（`x-client-session-id`）
 *   与用户名（`x-user-id`），由 Dart 经 `setNativeAuth` 同步进来，存在原生 SP；
 * - 绝不存密码；
 * - 退出登录 / 换账号 / 被顶下线时 Dart 会同步清空/更新这里的值。
 */
object NativeCloudTicket {
    private const val TAG = "NativeCloudTicket"
    private const val CONNECT_TIMEOUT_MS = 10_000
    private const val READ_TIMEOUT_MS = 20_000

    data class Ticket(
        val url: String,
        val expiresAt: Long,
        val sha256: String,
        val mime: String,
    )

    class TicketException(message: String) : Exception(message)

    /**
     * 重新拉一次 `/api/music/list`，从返回里取这首歌的新 streamUrl。
     *
     * 为什么是 list 而不是专门的换票接口：服务端每次 `publicTrack()` 都会重签一张
     * 6 小时票，list 是现有唯一发新票的入口（且要过 verifyUserIdentity）。
     * 拿不到（未登录 / 被顶 / 列表里没这首 / 网络错）一律抛异常，调用方必须
     * 明确告诉用户，不能静默。
     */
    fun fetch(ctx: Context, serverId: String): Ticket {
        if (serverId.isBlank()) throw TicketException("缺少云端曲目 id")
        val userId = NativePlaybackStore.authUserId(ctx).trim()
        val sessionId = NativePlaybackStore.authSessionId(ctx).trim()
        val base = NativePlaybackStore.authBaseUrl(ctx).trim().trimEnd('/')
        val device = NativePlaybackStore.authDeviceType(ctx).trim().ifBlank { "mobile" }
        if (userId.isEmpty() || sessionId.isEmpty() || base.isEmpty()) {
            throw TicketException("原生还没有登录凭证，请打开 App 登录")
        }
        val url = URL("$base/api/music/list?userId=" + URLEncoder.encode(userId, "UTF-8"))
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
            val stream = if (code in 200..299) conn.inputStream else conn.errorStream
            val body = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() } ?: ""
            if (code !in 200..299) {
                val message = runCatching {
                    JSONObject(body).optString("error")
                }.getOrNull().orEmpty().ifBlank { "HTTP $code" }
                throw TicketException(
                    when (code) {
                        401 -> "登录凭证已失效，请打开 App 重新登录（$message）"
                        403 -> "原生没有权限读取曲库：$message"
                        else -> "换票失败：$message"
                    }
                )
            }
            val tracks = JSONObject(body).optJSONArray("tracks")
                ?: throw TicketException("曲库返回里没有 tracks")
            for (i in 0 until tracks.length()) {
                val o = tracks.optJSONObject(i) ?: continue
                if (o.optString("id") != serverId) continue
                val streamUrl = o.optString("streamUrl")
                if (streamUrl.isBlank()) throw TicketException("这首歌没有播放地址")
                val absolute = if (streamUrl.startsWith("http://") || streamUrl.startsWith("https://")) {
                    streamUrl
                } else {
                    base + (if (streamUrl.startsWith("/")) streamUrl else "/$streamUrl")
                }
                Log.i(TAG, "取票成功 track=$serverId expires=${o.optLong("ticketExpiresAt", 0L)}")
                return Ticket(
                    url = absolute,
                    expiresAt = o.optLong("ticketExpiresAt", 0L),
                    sha256 = o.optString("sha256"),
                    mime = o.optString("mime"),
                )
            }
            throw TicketException("服务器曲库里已经没有这首歌了")
        } catch (e: TicketException) {
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "取票异常: ${e.message}")
            throw TicketException("网络错误，换票失败：${e.message ?: e.javaClass.simpleName}")
        } finally {
            conn.disconnect()
        }
    }
}

/**
 * 原生播放的流缓存（Media3 SimpleCache）。
 *
 * 2026-12-18 的 B 方案纵向切片只做**读/写都在原生这一套**的流缓存；
 * Dart 原来的 `music_cache`（LockCachingAudioSource 的整文件缓存）此时还没并进来。
 * 2026-12-18 05:3x（B 缓存合并第一批）：把这一套的「已缓存」字节快照 / 总大小 / 清理 /
 * 上限查询开放给 Dart，由 Dart 统一并入已缓存标签、缓存统计、清理与上限。
 * 旧的 Dart `music_cache` 仍由 Dart 管理（Dart 引擎回退用），是否迁移/删除留用户拍板。
 *
 * 缓存键用 `music:<sha256|serverId>` 而不是 URL：URL 里带一次性票据，每次换票都会变，
 * 用 URL 做 key 等于永远命中不了。
 */
@androidx.annotation.OptIn(UnstableApi::class)
object NativeMusicCache {
    private const val TAG = "NativeMusicCache"
    private const val DIR_NAME = "native_music_cache"

    @Volatile
    private var cache: SimpleCache? = null

    @Volatile
    private var evictor: DynamicLruEvictor? = null

    fun keyFor(serverId: String, sha256: String): String =
        "music:" + if (sha256.isNotBlank()) sha256 else "id_$serverId"

    fun cache(ctx: Context): SimpleCache {
        synchronized(this) {
            cache?.let { return it }
            val capMb = NativePlaybackStore.authCacheCapMb(ctx)
            // 0 = 不限（与 Dart 设置里的语义一致）；给一个够大的上限，避免 Long.MAX 的边界。
            val maxBytes = if (capMb <= 0) 100L * 1024 * 1024 * 1024 else capMb.toLong() * 1024 * 1024
            val ev = DynamicLruEvictor(maxBytes)
            evictor = ev
            val c = SimpleCache(
                File(ctx.filesDir, DIR_NAME),
                ev,
            )
            cache = c
            return c
        }
    }

    /** 设置改了上限时让写入端的淘汰器也换新阈值（不用重启进程）；读取侧仍会 enforceCap 兜底。 */
    fun onCapChanged(capMb: Int) {
        val maxBytes = if (capMb <= 0) 100L * 1024 * 1024 * 1024 else capMb.toLong() * 1024 * 1024
        synchronized(this) { evictor?.setMaxBytes(maxBytes) }
    }

    /** 已缓存的字节数（只用于日志 / 下一步的「已缓存」标签；不是完成度保证）。 */
    fun cachedBytes(ctx: Context, key: String): Long =
        runCatching { cache(ctx).getCachedSpans(key).sumOf { it.length } }
            .onFailure { Log.d(TAG, "读缓存大小失败: ${it.message}") }
            .getOrDefault(0L)

    /**
     * 2026-12-18（B 缓存合并第一批）：所有 cloud 缓存 key（带 `music:` 前缀）→ 已缓存字节数。
     *
     * 只把字节数交给 Dart：是不是「已缓存」要由 Dart 拿曲目的 sizeBytes 比完才算，
     * 半首 / 中断留下的部分 span 不能被标成已缓存。
     */
    fun snapshot(ctx: Context): Map<String, Long> =
        runCatching {
            val c = cache(ctx)
            val out = LinkedHashMap<String, Long>()
            for (key in c.keys) {
                if (!key.startsWith("music:")) continue
                out[key] = c.getCachedSpans(key).sumOf { it.length }
            }
            out
        }.onFailure { Log.w(TAG, "读缓存快照失败: ${it.message}") }
            .getOrDefault(emptyMap())

    fun totalBytes(ctx: Context): Long =
        runCatching { cache(ctx).cacheSpace }
            .onFailure { Log.w(TAG, "读缓存总大小失败: ${it.message}") }
            .getOrDefault(0L)

    /** 清掉所有 cloud 缓存（可保留正在播放的那首）。返回 removeResource 的 key 数。 */
    fun clearAll(ctx: Context, keepKey: String?): Int {
        val c = cache(ctx)
        var removed = 0
        for (key in c.keys.toList()) {
            if (!key.startsWith("music:")) continue
            if (!keepKey.isNullOrBlank() && key == keepKey) continue
            try {
                c.removeResource(key)
                removed++
            } catch (e: Exception) {
                Log.w(TAG, "清理缓存失败 key=$key: ${e.message}")
            }
        }
        return removed
    }

    /**
     * 按最久没用的整首 key 淘汰，直到总量 ≤ capBytes。keepKey（正在播放那首）不删。
     * 返回释放的字节数。0 = 没超或者没有可删的。
     */
    fun enforceCap(ctx: Context, capBytes: Long, keepKey: String?): Long {
        if (capBytes <= 0) return 0L
        val c = cache(ctx)
        var total = c.cacheSpace
        if (total <= capBytes) return 0L
        val rows = c.keys.mapNotNull { key ->
            val spans = c.getCachedSpans(key)
            if (spans.isEmpty()) null
            else Triple(key, spans.sumOf { it.length }, spans.maxOf { it.lastTouchTimestamp })
        }.sortedBy { it.third }
        var freed = 0L
        for ((key, bytes, _) in rows) {
            if (total - freed <= capBytes) break
            if (!keepKey.isNullOrBlank() && key == keepKey) continue
            try {
                c.removeResource(key)
                freed += bytes
            } catch (e: Exception) {
                Log.w(TAG, "超限淘汰失败 key=$key: ${e.message}")
            }
        }
        if (freed > 0) Log.i(TAG, "超限淘汰缓存 ${freed}B，当前 ${c.cacheSpace}B，上限 ${capBytes}B")
        return freed
    }
}

/**
 * 2026-12-18：SimpleCache 的 evictor 构造时定死 maxBytes；换上限要重启才生效（旧缺口）。
 * 包一层可换 delegate，setNativeAuth 里换阈值即可，不必重建正在用的 SimpleCache。
 */
@androidx.annotation.OptIn(UnstableApi::class)
private class DynamicLruEvictor(maxBytes: Long) : CacheEvictor {
    private var delegate: LeastRecentlyUsedCacheEvictor = LeastRecentlyUsedCacheEvictor(maxBytes)

    fun setMaxBytes(maxBytes: Long) {
        delegate = LeastRecentlyUsedCacheEvictor(maxBytes)
    }

    override fun requiresCacheSpanTouches(): Boolean = delegate.requiresCacheSpanTouches()
    override fun onCacheInitialized() = delegate.onCacheInitialized()
    override fun onStartFile(cache: Cache, key: String, position: Long, length: Long) =
        delegate.onStartFile(cache, key, position, length)
    override fun onSpanAdded(cache: Cache, span: CacheSpan) = delegate.onSpanAdded(cache, span)
    override fun onSpanRemoved(cache: Cache, span: CacheSpan) = delegate.onSpanRemoved(cache, span)
    override fun onSpanTouched(cache: Cache, oldSpan: CacheSpan, newSpan: CacheSpan) =
        delegate.onSpanTouched(cache, oldSpan, newSpan)
}

/**
 * 2026-12-18（B 云歌封面）：原生给通知栏 / 小组件取云端封面。
 *
 * 走和 Dart `MusicCoverCache` 同一个 `GET /api/music/:id/cover`（同样要
 * x-user-id / x-client-session-id / x-device-type 三个身份头），共享同一个
 * 落盘目录 `<filesDir>/music_covers/<serverId>.png`（Dart 之前已取过的直接用）。
 * `*.none` 是服务器明确 404「没有封面」的负缓存；断网/5xx 不记，下次还试。
 */
object NativeCloudCover {
    private const val TAG = "NativeCloudCover"
    private const val DIR_NAME = "music_covers"
    private const val CONNECT_TIMEOUT_MS = 10_000
    private const val READ_TIMEOUT_MS = 20_000
    private const val ART_MAX_SIDE = 512

    private data class Fetched(val bytes: ByteArray?, val notFound: Boolean)

    private fun safeId(id: String): String = id.replace(Regex("[^A-Za-z0-9_-]"), "_")
    private fun coverFile(ctx: Context, id: String): File =
        File(File(ctx.filesDir, DIR_NAME), safeId(id) + ".png")
    private fun noneFile(ctx: Context, id: String): File =
        File(File(ctx.filesDir, DIR_NAME), safeId(id) + ".none")

    /** 读本地（Dart 共享）封面缓存或取网络；返回 ≤512 的 JPEG 字节；没有/失败返回 null，不抛。 */
    fun load(ctx: Context, serverId: String): ByteArray? {
        if (serverId.isBlank()) return null
        val img = coverFile(ctx, serverId)
        val none = noneFile(ctx, serverId)
        try {
            if (img.exists() && img.length() > 0) return img.readBytes()
        } catch (e: Exception) {
            Log.d(TAG, "读封面缓存失败 $serverId: ${e.message}")
        }
        if (none.exists()) return null
        val f = fetch(ctx, serverId)
        if (f.notFound) {
            try {
                img.parentFile?.mkdirs()
                none.writeText("")
            } catch (_: Exception) { }
            return null
        }
        val raw = f.bytes ?: return null
        val jpeg = scaleToJpeg(raw) ?: return null
        try {
            img.parentFile?.mkdirs()
            val tmp = File(img.path + ".tmp")
            tmp.writeBytes(jpeg)
            if (!tmp.renameTo(img)) {
                img.writeBytes(jpeg)
                tmp.delete()
            }
        } catch (e: Exception) {
            Log.d(TAG, "封面落盘失败 $serverId: ${e.message}")
        }
        return jpeg
    }

    private fun fetch(ctx: Context, serverId: String): Fetched {
        val userId = NativePlaybackStore.authUserId(ctx).trim()
        val sessionId = NativePlaybackStore.authSessionId(ctx).trim()
        val base = NativePlaybackStore.authBaseUrl(ctx).trim().trimEnd('/')
        val device = NativePlaybackStore.authDeviceType(ctx).trim().ifBlank { "mobile" }
        if (userId.isEmpty() || sessionId.isEmpty() || base.isEmpty()) return Fetched(null, false)
        val url = URL("$base/api/music/$serverId/cover?userId=" + URLEncoder.encode(userId, "UTF-8"))
        val conn = (url.openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = CONNECT_TIMEOUT_MS
            readTimeout = READ_TIMEOUT_MS
            setRequestProperty("x-user-id", userId)
            setRequestProperty("x-client-session-id", sessionId)
            setRequestProperty("x-device-type", device)
        }
        try {
            val code = conn.responseCode
            if (code == 404) return Fetched(null, true)
            if (code !in 200..299) {
                Log.w(TAG, "取封面失败 $serverId: HTTP $code")
                return Fetched(null, false)
            }
            val bytes = conn.inputStream.use { it.readBytes() }
            if (bytes.isEmpty()) return Fetched(null, false)
            return Fetched(bytes, false)
        } catch (e: Exception) {
            Log.w(TAG, "取封面异常 $serverId: ${e.message}")
            return Fetched(null, false)
        } finally {
            conn.disconnect()
        }
    }

    /** 解码 + 按 ≤512 缩放 + JPEG 90（和本地内嵌封面的 readEmbeddedArt 同一约束）。 */
    private fun scaleToJpeg(raw: ByteArray): ByteArray? {
        try {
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
            Log.d(TAG, "封面解码失败: ${e.message}")
            return null
        }
    }
}
