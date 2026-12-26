package dcm.player

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val APP_CONTROL_CHANNEL = "dcm/app_control"
    }

    private var multiScreenPlugin: MultiScreenPlugin? = null
    private var secondaryDisplays: SecondaryDisplayController? = null
    private var webRtcProjectionPlugin: WebRtcProjectionPlugin? = null
    private var screenCapturePlugin: ScreenCapturePlugin? = null
    private var appControlChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        appControlChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            APP_CONTROL_CHANNEL,
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method != "restartApp") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }

                val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
                if (launchIntent == null) {
                    result.error(
                        "restart_unavailable",
                        "Could not resolve the application launch activity",
                        null,
                    )
                    return@setMethodCallHandler
                }

                launchIntent.addFlags(
                    android.content.Intent.FLAG_ACTIVITY_NEW_TASK or
                        android.content.Intent.FLAG_ACTIVITY_CLEAR_TASK,
                )
                try {
                    startActivity(launchIntent)
                    result.success(true)
                    finish()
                } catch (error: RuntimeException) {
                    result.error("restart_failed", error.message, null)
                }
            }
        }
        multiScreenPlugin = MultiScreenPlugin(this).also {
            it.register(flutterEngine.dartExecutor.binaryMessenger)
        }
        secondaryDisplays = SecondaryDisplayController(this).also {
            it.start()
        }
        webRtcProjectionPlugin = WebRtcProjectionPlugin().also {
            flutterEngine.plugins.add(it)
        }
        screenCapturePlugin = ScreenCapturePlugin().also {
            flutterEngine.plugins.add(it)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        appControlChannel?.setMethodCallHandler(null)
        appControlChannel = null
        screenCapturePlugin = null
        webRtcProjectionPlugin = null
        secondaryDisplays?.stop()
        secondaryDisplays = null
        multiScreenPlugin?.unregister()
        multiScreenPlugin = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
