package dcm.player

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Point
import android.graphics.Rect
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.Image
import android.media.ImageReader
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import android.view.WindowManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

/**
 * 桌面采集插件（Android 实现）。
 *
 * 与 Windows 侧描述一致：按 `tasks` 启动采集，MediaProjection 抓屏后
 * 由 MediaCodec 编码成 H.264，再通过 FLV/RTMP 推送；同时把缩放后的
 * JPEG 帧通过 EventChannel 交给 Dart 的 MJPEG 预览服务。
 *
 * Android 只能镜像默认显示屏，配置中的其它 displayId 会被忽略（多路 task
 * 会得到相同的画面）。
 */
class ScreenCapturePlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler,
    PluginRegistry.ActivityResultListener {

    companion object {
        private const val TAG = "DCM_Capture"
        private const val CHANNEL = "dcm/desktop_capture"
        private const val PREVIEW_CHANNEL = "dcm/desktop_capture/preview"
        private const val REQUEST_CODE = 0x4A21

        /**
         * 镜像尺寸上限。
         *
         * 实测：VirtualDisplay 镜像到 1728x1080 及以上时，本机（MTK）会冻住前台播放器的
         * 视频画面（CPU/合成并未过载，是平台镜像路径的问题）；1280x720 及以下正常。
         */
        private const val MAX_CAPTURE_WIDTH = 1280
        private const val MAX_CAPTURE_HEIGHT = 720

        /** 帧中继上限，避免满帧拷贝与 GPU 合成拖慢前台视频渲染。 */
        private const val MAX_RELAY_FPS = 30
    }

    private data class TaskConfig(
        val index: Int,
        val displayId: Int,
        val rtmpUrl: String,
        val bitrate: Int,
        val fps: Int,
        val gop: Int,
        val width: Int,
        val height: Int,
    )

    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var appContext: Context? = null
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null

    @Volatile private var eventSink: EventChannel.EventSink? = null
    private var pendingResult: MethodChannel.Result? = null
    private var tasks: List<TaskConfig> = emptyList()
    private var previewFps = 15
    private var previewWidth = 640
    private var previewHeight = 360
    private var previewQuality = 70
    private var projection: MediaProjection? = null
    private var engine: CaptureEngine? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        methodChannel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        eventChannel = EventChannel(binding.binaryMessenger, PREVIEW_CHANNEL).also {
            it.setStreamHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        eventChannel?.setStreamHandler(null)
        eventChannel = null
        eventSink = null
        stopCapture()
        appContext = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        activityBinding = binding
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        onDetachedFromActivity()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        activity = null
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> handleStart(call, result)
            "stop" -> {
                stopCapture()
                result.success(true)
            }
            "listDisplays" -> result.success(listDisplays())
            "setPreviewParams" -> {
                applyPreviewParams(call)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun handleStart(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *>
        val rawTasks = arguments?.get("tasks") as? List<*>
        if (rawTasks == null) {
            result.error("invalid_arguments", "Missing tasks", null)
            return
        }
        tasks = rawTasks.mapIndexedNotNull { position, item ->
            val map = item as? Map<*, *> ?: return@mapIndexedNotNull null
            TaskConfig(
                index = (map["index"] as? Number)?.toInt() ?: position,
                displayId = (map["displayId"] as? Number)?.toInt() ?: 0,
                rtmpUrl = map["rtmpUrl"] as? String ?: "",
                bitrate = (map["bitrate"] as? Number)?.toInt() ?: 4000,
                fps = (map["fps"] as? Number)?.toInt() ?: 25,
                gop = (map["gop"] as? Number)?.toInt() ?: 50,
                width = (map["width"] as? Number)?.toInt() ?: 0,
                height = (map["height"] as? Number)?.toInt() ?: 0,
            )
        }
        previewFps = (arguments?.get("previewFps") as? Number)?.toInt() ?: 15
        previewWidth = (arguments?.get("previewWidth") as? Number)?.toInt() ?: 640
        previewHeight = (arguments?.get("previewHeight") as? Number)?.toInt() ?: 360
        previewQuality = (arguments?.get("previewQuality") as? Number)?.toInt() ?: 70

        if (tasks.isEmpty()) {
            stopCapture()
            result.success(false)
            return
        }

        if (projection != null) {
            result.success(startCapture())
            return
        }

        val act = activity
        val ctx = appContext
        if (act == null || ctx == null) {
            Log.w(TAG, "start requested without a foreground activity")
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
        val result = pendingResult
        pendingResult = null
        val ctx = appContext ?: run {
            result?.success(false)
            return true
        }
        if (resultCode != Activity.RESULT_OK || data == null) {
            Log.w(TAG, "screen capture permission denied")
            result?.success(false)
            return true
        }
        val manager =
            ctx.getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        // Android 14+ 的顺序：用户同意（拿到 project_media appop）→ 启动
        // mediaProjection 前台服务 → 才能调用 getMediaProjection 与创建虚拟显示。
        try {
            WebRtcProjectionService.start(ctx) { ready ->
                if (!ready) {
                    result?.success(false)
                    return@start
                }
                val captured = try {
                    manager.getMediaProjection(resultCode, data)
                } catch (t: Throwable) {
                    Log.e(TAG, "getMediaProjection failed", t)
                    null
                }
                if (captured == null) {
                    result?.success(false)
                    return@start
                }
                projection = captured
                captured.registerCallback(object : MediaProjection.Callback() {
                    override fun onStop() {
                        mainHandler.post { stopCapture() }
                    }
                }, mainHandler)
                result?.success(startCapture())
            }
        } catch (t: Throwable) {
            Log.e(TAG, "startForegroundService failed", t)
            result?.success(false)
        }
        return true
    }

    private fun applyPreviewParams(call: MethodCall) {
        val arguments = call.arguments as? Map<*, *> ?: return
        val width = (arguments["width"] as? Number)?.toInt() ?: 0
        val height = (arguments["height"] as? Number)?.toInt() ?: 0
        val quality = (arguments["quality"] as? Number)?.toInt() ?: previewQuality
        if (width > 0) previewWidth = width
        if (height > 0) previewHeight = height
        previewQuality = quality
        engine?.setPreviewParams(previewWidth, previewHeight, previewQuality)
    }

    private fun startCapture(): Boolean {
        stopEngineOnly()
        val ctx = appContext ?: return false
        val mediaProjection = projection ?: return false
        val captureEngine = CaptureEngine(
            ctx,
            mediaProjection,
            tasks,
            previewFps,
            previewWidth,
            previewHeight,
            previewQuality,
        ) { eventSink }
        if (!captureEngine.start()) {
            captureEngine.stop()
            return false
        }
        engine = captureEngine
        Log.i(TAG, "capture started, tasks=${tasks.size}")
        return true
    }

    private fun stopEngineOnly() {
        engine?.stop()
        engine = null
    }

    private fun stopCapture() {
        stopEngineOnly()
        val mediaProjection = projection
        projection = null
        try {
            mediaProjection?.stop()
        } catch (_: Throwable) {
        }
        appContext?.let {
            try {
                WebRtcProjectionService.stop(it)
            } catch (_: Throwable) {
            }
        }
    }

    private fun listDisplays(): List<Map<String, Any>> {
        val ctx = appContext ?: return emptyList()
        val bounds = screenBounds(ctx) ?: return emptyList()
        return listOf(
            mapOf(
                "displayId" to 0,
                "name" to "Default display",
                "left" to bounds.left,
                "top" to bounds.top,
                "width" to bounds.width(),
                "height" to bounds.height(),
            ),
        )
    }

    private fun screenBounds(context: Context): Rect? {
        val manager = context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            ?: return null
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            manager.currentWindowMetrics.bounds
        } else {
            val point = Point()
            @Suppress("DEPRECATION")
            manager.defaultDisplay.getRealSize(point)
            Rect(0, 0, point.x, point.y)
        }
    }

    /** 一路 task 的编码 + 推流管线，以及共享的 JPEG 预览。 */
    private class CaptureEngine(
        private val context: Context,
        private val projection: MediaProjection,
        private val tasks: List<TaskConfig>,
        private val previewFps: Int,
        requestedPreviewWidth: Int,
        requestedPreviewHeight: Int,
        requestedQuality: Int,
        private val sinkProvider: () -> EventChannel.EventSink?,
    ) {
        private val workers = ArrayList<VideoWorker>()
        private var previewThread: HandlerThread? = null
        private var previewHandler: Handler? = null
        private var imageReader: ImageReader? = null
        private var previewDisplay: VirtualDisplay? = null
        private var captureWidth = 0
        private var captureHeight = 0
        private var screenWidth = 0
        private var screenHeight = 0
        private var densityDpi = 0
        private var running = false
        private var lastPreviewAt = 0L
        private var lastRelayAt = 0L

        /**
         * 帧中继频率：取编码与预览需求的最大值并限幅。
         *
         * 重活（缩放/JPEG/绘制到编码器 Surface）放在独立的 relay 线程，
         * ImageReader 线程只做一次像素拷贝并把最新帧交接出去，
         * 保证 VirtualDisplay 的消费端始终能及时归还缓冲，避免卡死镜像屏合成。
         */
        private var relayFps = 15
        private var relayThread: HandlerThread? = null
        private var relayHandler: Handler? = null
        private val frameLock = Any()
        private var pendingFrame: Bitmap? = null
        private var pendingSeq = 0L
        private var processedSeq = 0L

        /** 复用帧缓冲，避免每帧分配数 MB 位图导致的 GC/内存压力。 */
        private val freeBuffers = ArrayList<Bitmap>(3)
        private var previewBitmap: Bitmap? = null
        private var previewCanvas: Canvas? = null
        private val drawPaint = Paint()
        private val mainHandler = Handler(Looper.getMainLooper())

        @Volatile private var targetPreviewWidth = requestedPreviewWidth
        @Volatile private var targetPreviewHeight = requestedPreviewHeight
        @Volatile private var previewQuality = requestedQuality.coerceIn(10, 95)

        fun start(): Boolean {
            val bounds = boundsOf(context) ?: return false
            val screenW = bounds.width()
            val screenH = bounds.height()
            if (screenW <= 0 || screenH <= 0) {
                return false
            }
            val dpi = context.resources.displayMetrics.densityDpi
            screenWidth = screenW
            screenHeight = screenH
            densityDpi = dpi
            running = true

            val rtmpTasks = tasks.filter { it.rtmpUrl.isNotEmpty() }
            if (rtmpTasks.isEmpty() && previewFps <= 0) {
                Log.w(TAG, "no rtmp task and preview disabled, skip capture")
                running = false
                return false
            }

            // Android 14+ 同一个 MediaProjection 只允许一个 VirtualDisplay，
            // 因此镜像到 ImageReader，再把同一帧分发给预览与各编码器。
            // 采集尺寸：优先使用任务配置（CaptureWidth/Height），否则按屏幕尺寸，
            // 最后按 MAX_CAPTURE_* 等比缩小。
            val requestedWidth = tasks.firstOrNull { it.width > 0 }?.width ?: 0
            val requestedHeight = tasks.firstOrNull { it.height > 0 }?.height ?: 0
            var captureW = if (requestedWidth > 0) requestedWidth else screenW
            var captureH = if (requestedHeight > 0) requestedHeight else screenH
            val scale = minOf(
                1.0,
                MAX_CAPTURE_WIDTH.toDouble() / captureW,
                MAX_CAPTURE_HEIGHT.toDouble() / captureH,
            )
            captureW = (captureW * scale).toInt() and 1.inv()
            captureH = (captureH * scale).toInt() and 1.inv()
            if (captureW < 16 || captureH < 16) {
                Log.w(TAG, "invalid capture size ${captureW}x$captureH")
                running = false
                return false
            }
            captureWidth = captureW
            captureHeight = captureH

            for (task in rtmpTasks) {
                val worker = VideoWorker(task, captureW, captureH)
                if (worker.start()) {
                    workers.add(worker)
                } else {
                    worker.stop()
                }
            }

            var relay = previewFps
            for (worker in workers) {
                relay = maxOf(relay, worker.targetFps)
            }
            relayFps = relay.coerceIn(1, MAX_RELAY_FPS)

            if (!startFrameLoop(captureW, captureH)) {
                running = false
                for (worker in workers) {
                    worker.stop()
                }
                workers.clear()
                return false
            }
            Log.i(
                TAG,
                "engine started, video=${workers.size}, capture=${captureW}x$captureH, previewFps=$previewFps",
            )
            return true
        }

        fun stop() {
            running = false
            for (worker in workers) {
                worker.stop()
            }
            workers.clear()
            relayThread?.quitSafely()
            relayThread = null
            relayHandler = null
            synchronized(frameLock) {
                val pending = pendingFrame
                pendingFrame = null
                pending?.let { releaseBuffer(it) }
            }
            try {
                previewDisplay?.release()
            } catch (_: Throwable) {
            }
            previewDisplay = null
            try {
                imageReader?.close()
            } catch (_: Throwable) {
            }
            imageReader = null
            previewThread?.quitSafely()
            previewThread = null
            previewHandler = null
        }

        /** 运行期覆盖预览编码参数（宽高需大于 0）；仅影响 JPEG 缩放，不重建虚拟显示。 */
        fun setPreviewParams(width: Int, height: Int, quality: Int) {
            if (quality in 10..95) {
                previewQuality = quality
            }
            val w = width and 1.inv()
            val h = height and 1.inv()
            if (w >= 16 && h >= 16) {
                targetPreviewWidth = w
                targetPreviewHeight = h
            }
        }

        private fun startFrameLoop(width: Int, height: Int): Boolean {
            val thread = HandlerThread("dcm-capture")
            thread.start()
            previewThread = thread
            val handler = Handler(thread.looper)
            previewHandler = handler
            val reader = try {
                ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 4)
            } catch (t: Throwable) {
                Log.e(TAG, "create ImageReader failed", t)
                return false
            }
            reader.setOnImageAvailableListener({ source -> onCaptureFrame(source) }, handler)
            imageReader = reader
            val display = projection.createVirtualDisplay(
                "dcm-capture",
                width,
                height,
                densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                reader.surface,
                null,
                handler,
            )
            if (display == null) {
                Log.e(TAG, "createVirtualDisplay returned null")
                try {
                    reader.close()
                } catch (_: Throwable) {
                }
                imageReader = null
                return false
            }
            previewDisplay = display
            val relay = HandlerThread("dcm-relay")
            relay.start()
            relayThread = relay
            val relayHandlerRef = Handler(relay.looper)
            relayHandler = relayHandlerRef
            val loop = object : Runnable {
                override fun run() {
                    if (!running) {
                        return
                    }
                    try {
                        processPendingFrame()
                    } catch (t: Throwable) {
                        Log.w(TAG, "relay frame failed: ${t.message}")
                    }
                    relayHandlerRef.postDelayed(this, 1000L / relayFps.coerceAtLeast(1))
                }
            }
            relayHandlerRef.post(loop)
            return true
        }

        /** 把最新一帧分发给各编码器与预览；无新帧则直接返回。 */
        private fun processPendingFrame() {
            val bitmap: Bitmap
            synchronized(frameLock) {
                if (pendingSeq == processedSeq) {
                    return
                }
                bitmap = pendingFrame ?: return
                pendingFrame = null
                processedSeq = pendingSeq
            }
            try {
                for (worker in workers) {
                    worker.pushFrame(bitmap)
                }
                publishPreview(bitmap)
            } finally {
                releaseBuffer(bitmap)
            }
        }

        /** 预览尺寸：在请求的框内等比缩放，避免变形。 */
        private fun resolvePreviewSize(): Pair<Int, Int>? {
            if (captureWidth <= 0 || captureHeight <= 0) {
                return null
            }
            var width: Int
            var height: Int
            if (targetPreviewWidth >= 16 && targetPreviewHeight >= 16) {
                val scale = minOf(
                    targetPreviewWidth.toDouble() / captureWidth,
                    targetPreviewHeight.toDouble() / captureHeight,
                    1.0,
                )
                width = (captureWidth * scale).toInt()
                height = (captureHeight * scale).toInt()
            } else {
                width = captureWidth
                height = captureHeight
            }
            width = width and 1.inv()
            height = height and 1.inv()
            if (width < 16 || height < 16) {
                return null
            }
            return width to height
        }

        private fun onCaptureFrame(reader: ImageReader) {
            // 必须始终取帧并释放：ImageReader 队列满了会阻塞 VirtualDisplay 的生产端，
            // 进而卡住 SurfaceFlinger 对镜像屏的合成，表现为整个屏幕（含视频）冻结。
            if (!running) {
                return
            }
            val image = try {
                reader.acquireLatestImage()
            } catch (t: Throwable) {
                null
            } ?: return
            var bitmap: Bitmap? = null
            try {
                // 到点才做像素拷贝，但每帧都要取走并关闭，保证消费端不堵。
                val nowMs = SystemClock.elapsedRealtime()
                val interval = 1000L / relayFps.coerceAtLeast(1)
                if (nowMs - lastRelayAt < interval) {
                    return
                }
                lastRelayAt = nowMs
                bitmap = fillFrameBitmap(image) ?: return
                val previous: Bitmap?
                synchronized(frameLock) {
                    previous = pendingFrame
                    pendingFrame = bitmap
                    pendingSeq += 1
                }
                bitmap = null
                if (previous != null) {
                    releaseBuffer(previous)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "capture frame failed: ${t.message}")
            } finally {
                try {
                    image.close()
                } catch (_: Throwable) {
                }
                bitmap?.recycle()
            }
        }

        /** 从复用池取一块位图填充当前帧；行对齐产生的右侧留白不裁切，后续按 src 区域绘制。 */
        private fun fillFrameBitmap(image: Image): Bitmap? {
            val plane = image.planes[0]
            val rowStride = plane.rowStride
            val pixelStride = plane.pixelStride
            if (pixelStride <= 0) {
                return null
            }
            val padding = rowStride - pixelStride * captureWidth
            val paddedWidth = captureWidth + if (padding > 0) padding / pixelStride else 0
            val bitmap = synchronized(frameLock) {
                val reused = freeBuffers.removeLastOrNull()
                when {
                    reused == null -> null
                    reused.width != paddedWidth || reused.height != captureHeight -> {
                        reused.recycle()
                        null
                    }
                    else -> reused
                }
            } ?: Bitmap.createBitmap(paddedWidth, captureHeight, Bitmap.Config.ARGB_8888)
            bitmap.copyPixelsFromBuffer(plane.buffer)
            return bitmap
        }

        /** 归还帧缓冲；池满则回收。 */
        private fun releaseBuffer(bitmap: Bitmap) {
            synchronized(frameLock) {
                if (freeBuffers.size < 3 && !bitmap.isRecycled) {
                    freeBuffers.add(bitmap)
                } else {
                    bitmap.recycle()
                }
            }
        }

        private fun publishPreview(bitmap: Bitmap) {
            if (previewFps <= 0) {
                return
            }
            val now = SystemClock.elapsedRealtime()
            val interval = 1000L / previewFps.coerceAtLeast(1)
            if (now - lastPreviewAt < interval) {
                return
            }
            lastPreviewAt = now
            val size = resolvePreviewSize() ?: return
            val width = size.first
            val height = size.second
            val target = obtainPreviewBitmap(width, height) ?: return
            val canvas = previewCanvas ?: return
            canvas.drawBitmap(
                bitmap,
                Rect(0, 0, captureWidth, captureHeight),
                Rect(0, 0, width, height),
                drawPaint,
            )
            val stream = ByteArrayOutputStream(64 * 1024)
            target.compress(Bitmap.CompressFormat.JPEG, previewQuality, stream)
            val jpeg = stream.toByteArray()
            if (jpeg.isEmpty()) {
                return
            }
            val sink = sinkProvider() ?: return
            mainHandler.post {
                for (task in tasks) {
                    sink.success(
                        mapOf(
                            "index" to task.index,
                            "width" to width,
                            "height" to height,
                            "jpeg" to jpeg,
                        ),
                    )
                }
            }
        }

        /** 复用预览位图与其 Canvas，避免每帧新建位图。 */
        private fun obtainPreviewBitmap(width: Int, height: Int): Bitmap? {
            val current = previewBitmap
            if (current != null && current.width == width && current.height == height) {
                return current
            }
            val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            previewBitmap = bitmap
            previewCanvas = Canvas(bitmap)
            return bitmap
        }

        private companion object {
            fun boundsOf(context: Context): Rect? {
                val manager = context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
                    ?: return null
                return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    manager.currentWindowMetrics.bounds
                } else {
                    val point = Point()
                    @Suppress("DEPRECATION")
                    manager.defaultDisplay.getRealSize(point)
                    Rect(0, 0, point.x, point.y)
                }
            }
        }
    }

    /** 单路 H.264 + RTMP 管线。帧由 CaptureEngine 的统一虚拟显示提供。 */
    private class VideoWorker(
        private val task: TaskConfig,
        private val captureWidth: Int,
        private val captureHeight: Int,
    ) {
        private var codec: MediaCodec? = null
        private var inputSurface: Surface? = null
        private var thread: Thread? = null
        private var lastFrameAt = 0L

        val targetFps: Int get() = task.fps.coerceAtLeast(1)

        @Volatile private var running = false
        private var publisher: RtmpPublisher? = null

        /** 把一帧绘制到编码器输入 Surface（GPU 合成，不改分辨率）。 */
        fun pushFrame(bitmap: Bitmap) {
            val surface = inputSurface ?: return
            if (!running) {
                return
            }
            val fps = task.fps.coerceAtLeast(1)
            val now = SystemClock.elapsedRealtime()
            if (now - lastFrameAt < 1000L / fps) {
                return
            }
            lastFrameAt = now
            try {
                val canvas = surface.lockHardwareCanvas()
                try {
                    canvas.drawBitmap(
                        bitmap,
                        Rect(0, 0, captureWidth, captureHeight),
                        Rect(0, 0, captureWidth, captureHeight),
                        null,
                    )
                } finally {
                    surface.unlockCanvasAndPost(canvas)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "task ${task.index}: push frame failed: ${t.message}")
            }
        }

        fun start(): Boolean {
            val width = captureWidth and 1.inv()
            val height = captureHeight and 1.inv()
            if (width < 16 || height < 16) {
                Log.w(TAG, "task ${task.index}: invalid size ${width}x$height")
                return false
            }
            val fps = task.fps.coerceAtLeast(1)
            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height)
            format.setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
            )
            format.setInteger(MediaFormat.KEY_BIT_RATE, task.bitrate.coerceAtLeast(1) * 1000)
            format.setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            format.setInteger(
                MediaFormat.KEY_I_FRAME_INTERVAL,
                (task.gop.coerceAtLeast(fps) / fps).coerceAtLeast(1),
            )
            val encoder = try {
                MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC).apply {
                    configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                }
            } catch (t: Throwable) {
                Log.e(TAG, "task ${task.index}: create encoder failed", t)
                return false
            }
            val surface = try {
                encoder.createInputSurface()
            } catch (t: Throwable) {
                Log.e(TAG, "task ${task.index}: create input surface failed", t)
                try {
                    encoder.release()
                } catch (_: Throwable) {
                }
                return false
            }
            try {
                encoder.start()
            } catch (t: Throwable) {
                Log.e(TAG, "task ${task.index}: encoder start failed", t)
                try {
                    encoder.release()
                } catch (_: Throwable) {
                }
                return false
            }
            codec = encoder
            inputSurface = surface
            running = true
            publisher = RtmpPublisher(task.rtmpUrl, width, height, fps)
            thread = Thread({ drain(encoder) }, "dcm-video-${task.index}").also {
                it.isDaemon = true
                it.start()
            }
            Log.i(TAG, "task ${task.index}: encode ${width}x$height@$fps -> ${task.rtmpUrl}")
            return true
        }

        fun stop() {
            running = false
            thread?.join(800)
            thread = null
            val surface = inputSurface
            inputSurface = null
            val encoder = codec
            codec = null
            if (encoder != null) {
                try {
                    encoder.stop()
                } catch (_: Throwable) {
                }
                try {
                    encoder.release()
                } catch (_: Throwable) {
                }
            }
            try {
                surface?.release()
            } catch (_: Throwable) {
            }
            publisher?.close()
            publisher = null
        }

        private fun drain(encoder: MediaCodec) {
            val info = MediaCodec.BufferInfo()
            while (running) {
                val status = try {
                    encoder.dequeueOutputBuffer(info, 10000)
                } catch (t: Throwable) {
                    break
                }
                if (status == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val outputFormat = try {
                        encoder.outputFormat
                    } catch (t: Throwable) {
                        null
                    }
                    if (outputFormat != null) {
                        val csd0 = outputFormat.getByteBuffer("csd-0")?.let { toByteArray(it) }
                        val csd1 = outputFormat.getByteBuffer("csd-1")?.let { toByteArray(it) }
                        if (csd0 != null && csd1 != null) {
                            publisher?.setSequenceHeader(buildAvcConfig(csd0, csd1))
                        }
                    }
                    continue
                }
                if (status < 0) {
                    continue
                }
                val buffer = try {
                    encoder.getOutputBuffer(status)
                } catch (t: Throwable) {
                    null
                }
                if (buffer == null) {
                    try {
                        encoder.releaseOutputBuffer(status, false)
                    } catch (_: Throwable) {
                    }
                    continue
                }
                buffer.position(info.offset)
                buffer.limit(info.offset + info.size)
                val data = ByteArray(info.size)
                buffer.get(data)
                try {
                    encoder.releaseOutputBuffer(status, false)
                } catch (_: Throwable) {
                }
                if (data.isEmpty() || (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                    continue
                }
                val keyframe = (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0
                publisher?.publishVideo(
                    annexBToAvcc(data),
                    info.presentationTimeUs / 1000L,
                    keyframe,
                )
            }
        }

        private fun toByteArray(buffer: ByteBuffer): ByteArray {
            val copy = buffer.duplicate()
            val data = ByteArray(copy.remaining())
            copy.get(data)
            return data
        }

        private fun stripStartCode(data: ByteArray): ByteArray {
            var start = 0
            if (data.size >= 4 && data[0] == 0.toByte() && data[1] == 0.toByte() &&
                data[2] == 0.toByte() && data[3] == 1.toByte()
            ) {
                start = 4
            } else if (data.size >= 3 && data[0] == 0.toByte() && data[1] == 0.toByte() &&
                data[2] == 1.toByte()
            ) {
                start = 3
            }
            return if (start == 0) data else data.copyOfRange(start, data.size)
        }

        private fun buildAvcConfig(spsData: ByteArray, ppsData: ByteArray): ByteArray {
            val sps = stripStartCode(spsData)
            val pps = stripStartCode(ppsData)
            val out = ByteArrayOutputStream()
            out.write(1)
            if (sps.size >= 4) {
                out.write(sps[1].toInt() and 0xFF)
                out.write(sps[2].toInt() and 0xFF)
                out.write(sps[3].toInt() and 0xFF)
            } else {
                out.write(0x42)
                out.write(0x00)
                out.write(0x1F)
            }
            out.write(0xFF)
            out.write(0xE1)
            out.write((sps.size shr 8) and 0xFF)
            out.write(sps.size and 0xFF)
            out.write(sps)
            out.write(0x01)
            out.write((pps.size shr 8) and 0xFF)
            out.write(pps.size and 0xFF)
            out.write(pps)
            return out.toByteArray()
        }

        /** 把 MediaCodec 输出的 Annex-B 码流转成 FLV 需要的 AVCC（长度前缀）格式。 */
        private fun annexBToAvcc(data: ByteArray): ByteArray {
            val starts = ArrayList<Int>()
            val lengths = ArrayList<Int>()
            var index = 0
            while (index + 3 <= data.size) {
                if (data[index] == 0.toByte() && data[index + 1] == 0.toByte()) {
                    if (data[index + 2] == 1.toByte()) {
                        starts.add(index)
                        lengths.add(3)
                        index += 3
                        continue
                    }
                    if (index + 3 < data.size && data[index + 2] == 0.toByte() &&
                        data[index + 3] == 1.toByte()
                    ) {
                        starts.add(index)
                        lengths.add(4)
                        index += 4
                        continue
                    }
                }
                index += 1
            }
            if (starts.isEmpty()) {
                return data
            }
            val out = ByteArrayOutputStream(data.size + 16)
            for (position in starts.indices) {
                val nalStart = starts[position] + lengths[position]
                val nalEnd = if (position + 1 < starts.size) starts[position + 1] else data.size
                if (nalEnd <= nalStart) {
                    continue
                }
                val size = nalEnd - nalStart
                out.write((size shr 24) and 0xFF)
                out.write((size shr 16) and 0xFF)
                out.write((size shr 8) and 0xFF)
                out.write(size and 0xFF)
                out.write(data, nalStart, size)
            }
            return out.toByteArray()
        }
    }
}
