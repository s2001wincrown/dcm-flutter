package dcm.player

import android.app.Activity
import android.app.AppOpsManager
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Process
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/**
 * Android 屏幕推流的配套插件：只负责 mediaProjection 前台服务的启停。
 *
 * 实际采集（MediaProjection 授权 + ScreenCapturerAndroid + VideoSource + VideoTrack）
 * 由 flutter_webrtc 的 getDisplayMedia 完成。
 *
 * Android 14+ 的约束是：startForeground(mediaProjection) 需要已持有
 * android:project_media appop，而该 appop 只有在用户同意录屏授权后才有；同时
 * 虚拟显示又必须在 startForeground 之后创建。flutter_webrtc 的授权弹窗内部
 * 不暴露回调，因此这里先自行弹一次授权以拿到 appop，再启动前台服务，之后
 * getDisplayMedia 自己的授权流程就能正常创建采集器。
 */
class WebRtcProjectionPlugin : FlutterPlugin, ActivityAware,
    MethodChannel.MethodCallHandler, PluginRegistry.ActivityResultListener {

    companion object {
        private const val CHANNEL = "dcm/webrtc_projection"
        private const val TAG = "DCM_WebRtc"
        private const val REQUEST_CODE = 0x4A23
        private const val OP_PROJECT_MEDIA = "android:project_media"
    }

    private var channel: MethodChannel? = null
    private var context: Context? = null
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var pendingResult: MethodChannel.Result? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context?.let { WebRtcProjectionService.stop(it) }
        context = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        detachActivity()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        detachActivity()
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() {
        detachActivity()
    }

    private fun detachActivity() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        activity = null
        pendingResult?.success(false)
        pendingResult = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val ctx = context
        if (ctx == null) {
            result.error("NO_CONTEXT", "Plugin not attached to engine", null)
            return
        }
        when (call.method) {
            "startService" -> startProjectionService(ctx, result)

            "stopService" -> {
                WebRtcProjectionService.stop(ctx)
                result.success(true)
            }

            else -> result.notImplemented()
        }
    }

    private fun startProjectionService(ctx: Context, result: MethodChannel.Result) {
        if (hasProjectMediaAppOp(ctx)) {
            startForegroundService(ctx, result)
            return
        }
        val act = activity
        if (act == null) {
            android.util.Log.w(TAG, "no activity to request screen capture permission")
            result.success(false)
            return
        }
        pendingResult = result
        val manager =
            ctx.getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        act.startActivityForResult(manager.createScreenCaptureIntent(), REQUEST_CODE)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CODE) {
            return false
        }
        val result = pendingResult ?: return true
        pendingResult = null
        val ctx = context ?: run {
            result.success(false)
            return true
        }
        if (resultCode != Activity.RESULT_OK || data == null) {
            android.util.Log.w(TAG, "screen capture permission denied")
            result.success(false)
            return true
        }
        // 用户同意后 appop 已生效，此时启动前台服务；MediaProjection 由
        // flutter_webrtc 的 getDisplayMedia 自己获取（它必须在 FGS 就绪之后）。
        startForegroundService(ctx, result)
        return true
    }

    private fun startForegroundService(ctx: Context, result: MethodChannel.Result) {
        try {
            WebRtcProjectionService.start(ctx) { ready -> result.success(ready) }
        } catch (t: Throwable) {
            android.util.Log.e(TAG, "startForegroundService failed", t)
            result.success(false)
        }
    }

    private fun hasProjectMediaAppOp(ctx: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            return true
        }
        return try {
            val appOps = ctx.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
            appOps.unsafeCheckOpNoThrow(
                OP_PROJECT_MEDIA, Process.myUid(), ctx.packageName,
            ) == AppOpsManager.MODE_ALLOWED
        } catch (_: Throwable) {
            false
        }
    }
}
