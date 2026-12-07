package com.lx.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import java.io.File

/**
 * ⚠️ 阶段 0 探针，验证完整体删除（连同 Manifest 的 <service> 和 build.gradle 的 media3 行）。
 *
 * 验证：强停后小组件广播 → startForegroundService → 这里 ExoPlayer 原生出声，界面不跳。
 * 刻意不复用 MusicPlaybackService 的 MediaSession / 通知渠道。
 * 日志统一 TAG = LxProbe。
 */
class ProbePlaybackService : Service() {

    companion object {
        private const val TAG = "LxProbe"
        private const val CHANNEL_ID = "lx_probe"
        private const val NOTIF_ID = 2029
    }

    private var player: ExoPlayer? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Log.i(TAG, "SVC_START startId=$startId pid=${android.os.Process.myPid()} playing=${player != null}")

        // 每次都先 startForeground：startForegroundService 的每次调用都要求 5 秒内调用它，
        // 第二次（停止）也不例外。
        try {
            val n = buildNotification()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
            } else {
                startForeground(NOTIF_ID, n)
            }
            Log.i(TAG, "FGS_STARTED")
        } catch (e: Exception) {
            // 按类名字符串区分：MissingForegroundServiceTypeException 是 API 34 的类，不能直接引用。
            val name = e.javaClass.name
            val kind = when {
                name.endsWith("ForegroundServiceStartNotAllowedException") -> "BACKGROUND_START_BLOCKED"
                name.endsWith("MissingForegroundServiceTypeException") -> "MISSING_TYPE"
                else -> "OTHER"
            }
            Log.e(TAG, "FGS_DENIED kind=$kind class=$name msg=${e.message}")
            stopSelf()
            return START_NOT_STICKY
        }

        // 第二次点击 = 停止。
        if (player != null) {
            Log.i(TAG, "PROBE_STOP")
            stopProbe()
            return START_NOT_STICKY
        }

        val file = File(getExternalFilesDir(null), "probe.mp3")
        if (!file.exists()) {
            Log.w(TAG, "PROBE_NO_FILE path=${file.absolutePath}")
            stopProbe()
            return START_NOT_STICKY
        }

        val p = ExoPlayer.Builder(this).build()
        p.addListener(object : Player.Listener {
            override fun onPlaybackStateChanged(state: Int) {
                Log.i(TAG, "onPlaybackStateChanged state=$state")
                if (state == Player.STATE_ENDED) stopProbe()
            }

            override fun onIsPlayingChanged(isPlaying: Boolean) {
                Log.i(TAG, "isPlaying=$isPlaying")
            }

            override fun onPlayerError(error: PlaybackException) {
                Log.e(TAG, "onPlayerError code=${error.errorCodeName} msg=${error.message}")
                stopProbe()
            }
        })
        p.setMediaItem(MediaItem.fromUri(Uri.fromFile(file)))
        p.prepare()
        p.playWhenReady = true
        player = p
        Log.i(TAG, "PROBE_PLAY path=${file.absolutePath}")
        return START_NOT_STICKY
    }

    private fun stopProbe() {
        player?.release()
        player = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf()
    }

    private fun buildNotification(): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(NotificationManager::class.java)
            if (nm.getNotificationChannel(CHANNEL_ID) == null) {
                nm.createNotificationChannel(
                    NotificationChannel(CHANNEL_ID, "验证播放（临时）", NotificationManager.IMPORTANCE_LOW)
                )
            }
        }
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle("验证播放")
            .setOngoing(true)
            .build()
    }

    override fun onDestroy() {
        Log.i(TAG, "SVC_DESTROY")
        player?.release()
        player = null
        super.onDestroy()
    }
}
