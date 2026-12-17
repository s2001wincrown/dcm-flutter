package dcm.player

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log

/**
 * MediaProjection 前台服务：Android 10+ 要求屏幕捕获必须由前台服务托管。
 *
 * Android 14 起 startForeground 必须带 mediaProjection 类型，且只有在用户同意
 * 录屏授权（拿到 android:project_media appop）之后才能成功，因此本服务必须在
 * onActivityResult 拿到授权后再启动。
 */
class WebRtcProjectionService : Service() {

    private var wakeLock: PowerManager.WakeLock? = null

    override fun onCreate() {
        super.onCreate()
        val notification = buildNotification()
        val started = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            true
        } catch (t: Throwable) {
            // 缺少 android:project_media appop 时会抛 SecurityException。
            // 这里必须捕获，否则 Service.onCreate 的异常会直接杀掉进程。
            Log.e(TAG, "startForeground(mediaProjection) failed", t)
            false
        }
        val callback = readyCallback
        readyCallback = null
        if (!started) {
            stopSelf()
            if (callback != null) {
                Handler(Looper.getMainLooper()).post { callback(false) }
            }
            return
        }
        foregroundReady = true
        acquireWakeLock()
        if (callback != null) {
            Handler(Looper.getMainLooper()).post { callback(true) }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        foregroundReady = false
        wakeLock?.let { lock ->
            if (lock.isHeld) {
                lock.release()
            }
        }
        wakeLock = null
        super.onDestroy()
    }

    private fun acquireWakeLock() {
        try {
            val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = powerManager.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "$packageName:screen-capture",
            ).apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (t: Throwable) {
            Log.e(TAG, "acquire capture wake lock failed", t)
        }
    }

    private fun buildNotification(): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val channel = NotificationChannel(
                CHANNEL_ID,
                "DCM 屏幕推流",
                NotificationManager.IMPORTANCE_LOW,
            )
            channel.description = "桌面采集正在进行"
            nm.createNotificationChannel(channel)
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle("DCM Player")
            .setContentText("正在采集屏幕画面")
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setOngoing(true)
            .build()
    }

    companion object {
        private const val TAG = "WebRtcProjectionService"
        private const val NOTIFICATION_ID = 0x4450
        private const val CHANNEL_ID = "dcm_webrtc_projection"

        /** 前台服务已进入 startForeground 状态；虚拟显示/MediaProjection 必须在此之后创建。 */
        @Volatile
        private var foregroundReady = false
        @Volatile
        private var readyCallback: ((Boolean) -> Unit)? = null

        /**
         * 启动前台服务，[onReady] 在前台服务就绪（true）或启动失败（false）后回调。
         *
         * 必须在用户同意 MediaProjection 授权之后调用：先有 project_media appop，
         * `startForeground(mediaProjection)` 才不会被系统拒绝。
         */
        fun start(context: Context, onReady: ((Boolean) -> Unit)? = null) {
            if (foregroundReady) {
                if (onReady != null) {
                    Handler(Looper.getMainLooper()).post { onReady(true) }
                }
                return
            }
            readyCallback = onReady
            val intent = Intent(context, WebRtcProjectionService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            readyCallback = null
            context.stopService(Intent(context, WebRtcProjectionService::class.java))
        }
    }
}
