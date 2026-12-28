package com.lx.app

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings

/**
 * 一次新鲜定位（#78，2026-12-25）。
 *
 * 为什么不用 geolocator 独占：geolocator 在 Android 11 走系统 LocationManager 时
 * 只挑 GPS_PROVIDER（见 LocationManagerClient.determineProvider），没有 Google Play
 * 服务的移植 ROM 室内等不到 GPS 就永远拿不到位置；微信能定位是因为走网络定位。
 * 这里同时向系统所有可用 provider（gps / network / fused）要位置，谁先给 2 分钟内的
 * 新鲜定位就用谁；只读不存，权限由 Dart 侧先申请。
 */
object FreshLocation {
    private const val MAX_FIX_AGE_MS = 2 * 60 * 1000L

    @SuppressLint("MissingPermission")
    fun fetch(context: Context, timeoutMs: Long, onDone: (Map<String, Any?>?) -> Unit) {
        val main = Handler(Looper.getMainLooper())
        val lm = context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
        if (lm == null) {
            onDone(null)
            return
        }
        val fine = context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
        val coarse = context.checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
        if (!fine && !coarse) {
            onDone(null)
            return
        }
        val providers = try {
            lm.getProviders(true).filter { it != LocationManager.PASSIVE_PROVIDER }
        } catch (_: Throwable) {
            emptyList()
        }
        if (providers.isEmpty()) {
            onDone(null)
            return
        }

        var finished = false
        lateinit var listener: LocationListener
        fun stop() {
            try {
                lm.removeUpdates(listener)
            } catch (_: Throwable) {
            }
        }
        fun finish(loc: Location?) {
            if (finished) return
            finished = true
            stop()
            if (loc == null) {
                onDone(null)
                return
            }
            onDone(
                mapOf(
                    "latitude" to loc.latitude,
                    "longitude" to loc.longitude,
                    "accuracy" to loc.accuracy.toDouble(),
                    "time" to loc.time,
                    "provider" to (loc.provider ?: ""),
                )
            )
        }
        listener = object : LocationListener {
            override fun onLocationChanged(location: Location) {
                if (isFresh(location)) main.post { finish(location) }
            }

            override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
            override fun onProviderEnabled(provider: String) {}
            override fun onProviderDisabled(provider: String) {}
        }
        // 已有缓存里就新鲜的直接用，不重复等。
        val cached = providers
            .mapNotNull { p ->
                try {
                    lm.getLastKnownLocation(p)
                } catch (_: Throwable) {
                    null
                }
            }
            .filter { isFresh(it) }
            .maxByOrNull { it.time }
        if (cached != null) {
            finish(cached)
            return
        }
        var requested = 0
        for (p in providers) {
            try {
                lm.requestLocationUpdates(p, 1000L, 0f, listener, Looper.getMainLooper())
                requested++
            } catch (_: Throwable) {
            }
        }
        if (requested == 0) {
            finish(null)
            return
        }
        main.postDelayed({ finish(null) }, timeoutMs)
    }

    private fun isFresh(location: Location): Boolean =
        System.currentTimeMillis() - location.time <= MAX_FIX_AGE_MS

    /**
     * 当前系统定位模式（只读，定位失败后用来细分提示文案）：
     * 3=高精度，2=省电（仅网络），1=仅设备（GPS only），0=关闭，-1=读不到。
     * Android 9+ 上部分 ROM 可能对普通应用隐藏该值；读不到返回 -1，由 Dart 侧按未知原因处理。
     */
    fun currentLocationMode(context: Context): Int {
        return try {
            Settings.Secure.getInt(context.contentResolver, Settings.Secure.LOCATION_MODE, -1)
        } catch (_: Throwable) {
            -1
        }
    }
}
