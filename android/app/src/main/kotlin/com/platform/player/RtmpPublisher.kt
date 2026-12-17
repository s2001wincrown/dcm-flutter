package dcm.player

import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket

/**
 * 极简 RTMP 推流客户端：完成握手、connect / createStream / publish，
 * 然后把 H.264（AVCC 形式）数据封装成 FLV 视频 tag 推送出去。
 *
 * 只服务于桌面采集场景，因此不实现音频、seek、丢包重传等能力，
 * 断线后由调用方继续喂帧触发按需重连。
 */
class RtmpPublisher(
    url: String,
    private val width: Int,
    private val height: Int,
    private val fps: Int,
) {

    companion object {
        private const val TAG = "DCM_Rtmp"
        private const val CHUNK_SIZE = 4096
        private const val CONNECT_TIMEOUT_MS = 4000
        private const val RECONNECT_INTERVAL_MS = 3000L
    }

    private data class Endpoint(
        val host: String,
        val port: Int,
        val app: String,
        val stream: String,
        val tcUrl: String,
    )

    private class ChunkState {
        var timestamp = 0
        var delta = 0
        var length = 0
        var type = 0
        var streamId = 0
        var remaining = 0
        var data = ByteArrayOutputStream()
        var hasExtendedTimestamp = false
    }

    private val endpoint: Endpoint? = parseUrl(url)
    private val sendLock = Any()
    private val chunkStates = HashMap<Int, ChunkState>()

    private var socket: Socket? = null
    private var input: InputStream? = null
    private var output: OutputStream? = null
    private var chunkSize = 128
    private var incomingChunkSize = 128
    private var streamId = 1
    private var ackWindow = 0
    @Volatile private var bytesRead = 0L
    @Volatile private var lastAck = 0L
    @Volatile private var connected = false
    @Volatile private var needsSequenceHeader = true
    @Volatile private var sequenceHeader: ByteArray? = null
    @Volatile private var readerRunning = false
    private var readerThread: Thread? = null
    private var lastAttempt = 0L

    val isConfigured: Boolean get() = endpoint != null

    fun setSequenceHeader(header: ByteArray) {
        sequenceHeader = header
    }

    /** 推送一帧 AVCC 形式的 H.264 数据。 */
    fun publishVideo(data: ByteArray, timestampMs: Long, keyframe: Boolean): Boolean {
        if (endpoint == null || data.isEmpty()) {
            return false
        }
        if (!ensureConnected()) {
            return false
        }
        if (needsSequenceHeader) {
            val header = sequenceHeader
            if (header != null && header.isNotEmpty()) {
                if (!sendVideoTag(header, 0L, true, true) || !sendMetadata()) {
                    close()
                    return false
                }
                needsSequenceHeader = false
            }
        }
        if (!sendVideoTag(data, timestampMs, keyframe, false)) {
            close()
            return false
        }
        return true
    }

    fun close() {
        readerRunning = false
        try {
            socket?.close()
        } catch (_: Throwable) {
        }
        readerThread?.let { thread ->
            try {
                thread.join(1000)
            } catch (_: Throwable) {
            }
        }
        readerThread = null
        socket = null
        input = null
        output = null
        connected = false
        needsSequenceHeader = true
        chunkStates.clear()
        chunkSize = 128
        incomingChunkSize = 128
    }

    private fun ensureConnected(): Boolean {
        if (connected) {
            return true
        }
        val now = System.currentTimeMillis()
        if (now - lastAttempt < RECONNECT_INTERVAL_MS) {
            return false
        }
        lastAttempt = now
        return connect()
    }

    private fun connect(): Boolean {
        val target = endpoint ?: return false
        close()
        val sock = Socket()
        return try {
            sock.connect(InetSocketAddress(target.host, target.port), CONNECT_TIMEOUT_MS)
            sock.tcpNoDelay = true
            sock.soTimeout = CONNECT_TIMEOUT_MS
            socket = sock
            input = sock.getInputStream()
            output = sock.getOutputStream()
            if (!handshake()) {
                close()
                return false
            }
            chunkSize = CHUNK_SIZE
            sendMessage(1, 0, 0, uint32be(CHUNK_SIZE), 2)

            val connectPayload = ByteArrayOutputStream().apply {
                write(amfString("connect"))
                write(amfNumber(1.0))
                write(amfObjectStart())
                write(amfProperty("app", amfString(target.app)))
                write(amfProperty("type", amfString("nonprivate")))
                write(amfProperty("tcUrl", amfString(target.tcUrl)))
                write(amfProperty("flashVer", amfString("FMLE/3.0 (compatible; dcmplayer)")))
                write(amfObjectEnd())
            }.toByteArray()
            if (!sendMessage(20, 0, 0, connectPayload, 3)) {
                close()
                return false
            }
            if (waitFor("_result") == null) {
                close()
                return false
            }

            val createPayload = ByteArrayOutputStream().apply {
                write(amfString("createStream"))
                write(amfNumber(2.0))
                write(amfNull())
            }.toByteArray()
            if (!sendMessage(20, 0, 0, createPayload, 3)) {
                close()
                return false
            }
            val numbers = waitFor("_result")
            if (numbers == null) {
                close()
                return false
            }
            streamId = if (numbers.size >= 2) {
                numbers.last().toInt().coerceAtLeast(1)
            } else {
                1
            }

            val publishPayload = ByteArrayOutputStream().apply {
                write(amfString("publish"))
                write(amfNumber(3.0))
                write(amfNull())
                write(amfString(target.stream))
                write(amfString("live"))
            }.toByteArray()
            if (!sendMessage(20, streamId, 0, publishPayload, 4)) {
                close()
                return false
            }
            if (waitFor("NetStream.Publish.Start") == null) {
                Log.w(TAG, "publish command was not accepted")
                close()
                return false
            }

            socket?.soTimeout = 0
            connected = true
            needsSequenceHeader = true
            startReader()
            Log.i(TAG, "publish started: ${target.tcUrl}/${target.stream}")
            true
        } catch (t: Throwable) {
            Log.w(TAG, "connect failed: ${t.message}")
            close()
            false
        }
    }

    private fun handshake(): Boolean {
        val request = ByteArray(1537)
        request[0] = 3
        val random = java.util.Random()
        for (index in 9 until request.size) {
            request[index] = random.nextInt(256).toByte()
        }
        if (!writeAll(request)) {
            return false
        }
        val response = ByteArray(3073)
        if (!readFully(response)) {
            return false
        }
        if (response[0] != 3.toByte()) {
            return false
        }
        val c2 = response.copyOfRange(1, 1537)
        return writeAll(c2)
    }

    private fun writeAll(data: ByteArray): Boolean {
        val stream = output ?: return false
        return try {
            synchronized(sendLock) {
                stream.write(data)
                stream.flush()
            }
            true
        } catch (t: Throwable) {
            false
        }
    }

    private fun readFully(buffer: ByteArray): Boolean {
        val stream = input ?: return false
        var offset = 0
        while (offset < buffer.size) {
            val read = stream.read(buffer, offset, buffer.size - offset)
            if (read <= 0) {
                return false
            }
            offset += read
            bytesRead += read
        }
        return true
    }

    private fun sendMessage(
        messageType: Int,
        messageStreamId: Int,
        timestamp: Long,
        payload: ByteArray,
        chunkStreamId: Int,
    ): Boolean {
        val packet = ByteArrayOutputStream()
        packet.write(chunkStreamId and 0x3F)
        val extended = timestamp >= 0xFFFFFF
        val stamp = if (extended) 0xFFFFFF else timestamp.toInt()
        packet.write(uint24be(stamp))
        packet.write(uint24be(payload.size))
        packet.write(messageType)
        packet.write(messageStreamId and 0xFF)
        packet.write((messageStreamId shr 8) and 0xFF)
        packet.write((messageStreamId shr 16) and 0xFF)
        packet.write((messageStreamId shr 24) and 0xFF)
        if (extended) {
            packet.write(uint32be(timestamp.toInt()))
        }
        var offset = 0
        var first = true
        do {
            val remaining = payload.size - offset
            val size = minOf(remaining, chunkSize)
            if (!first) {
                packet.write(0xC0 or (chunkStreamId and 0x3F))
                if (extended) {
                    packet.write(uint32be(timestamp.toInt()))
                }
            }
            packet.write(payload, offset, size)
            offset += size
            first = false
        } while (offset < payload.size)
        return writeAll(packet.toByteArray())
    }

    private fun sendVideoTag(
        data: ByteArray,
        timestampMs: Long,
        keyframe: Boolean,
        sequenceHeaderTag: Boolean,
    ): Boolean {
        val payload = ByteArray(data.size + 5)
        payload[0] = if (keyframe) 0x17 else 0x27
        payload[1] = if (sequenceHeaderTag) 0 else 1
        payload[2] = 0
        payload[3] = 0
        payload[4] = 0
        System.arraycopy(data, 0, payload, 5, data.size)
        return sendMessage(9, streamId, timestampMs, payload, 6)
    }

    private fun sendMetadata(): Boolean {
        val payload = ByteArrayOutputStream().apply {
            write(amfString("@setDataFrame"))
            write(amfString("onMetaData"))
            write(amfObjectStart())
            write(amfProperty("width", amfNumber(width.toDouble())))
            write(amfProperty("height", amfNumber(height.toDouble())))
            write(amfProperty("framerate", amfNumber(fps.toDouble())))
            write(amfProperty("videocodecid", amfNumber(7.0)))
            write(amfProperty("encoder", amfString("dcmplayer")))
            write(amfObjectEnd())
        }.toByteArray()
        return sendMessage(18, streamId, 0, payload, 7)
    }

    private fun readMessage(): Pair<Int, ByteArray>? {
        while (true) {
            val basic = ByteArray(1)
            if (!readFully(basic)) {
                return null
            }
            val value = basic[0].toInt() and 0xFF
            val format = (value shr 6) and 0x03
            var chunkStreamId = value and 0x3F
            if (chunkStreamId == 0) {
                val extended = ByteArray(1)
                if (!readFully(extended)) {
                    return null
                }
                chunkStreamId = 64 + (extended[0].toInt() and 0xFF)
            } else if (chunkStreamId == 1) {
                val extended = ByteArray(2)
                if (!readFully(extended)) {
                    return null
                }
                chunkStreamId = 64 + (extended[0].toInt() and 0xFF) +
                    ((extended[1].toInt() and 0xFF) shl 8)
            }

            val state = chunkStates.getOrPut(chunkStreamId) { ChunkState() }
            when (format) {
                0 -> {
                    val header = ByteArray(11)
                    if (!readFully(header)) return null
                    state.timestamp = ((header[0].toInt() and 0xFF) shl 16) or
                        ((header[1].toInt() and 0xFF) shl 8) or (header[2].toInt() and 0xFF)
                    state.length = ((header[3].toInt() and 0xFF) shl 16) or
                        ((header[4].toInt() and 0xFF) shl 8) or (header[5].toInt() and 0xFF)
                    state.type = header[6].toInt() and 0xFF
                    state.streamId = (header[7].toInt() and 0xFF) or
                        ((header[8].toInt() and 0xFF) shl 8) or
                        ((header[9].toInt() and 0xFF) shl 16) or
                        ((header[10].toInt() and 0xFF) shl 24)
                    state.delta = 0
                    state.hasExtendedTimestamp = state.timestamp == 0xFFFFFF
                    if (state.hasExtendedTimestamp) {
                        val extended = ByteArray(4)
                        if (!readFully(extended)) return null
                        state.timestamp = ((extended[0].toInt() and 0xFF) shl 24) or
                            ((extended[1].toInt() and 0xFF) shl 16) or
                            ((extended[2].toInt() and 0xFF) shl 8) or
                            (extended[3].toInt() and 0xFF)
                    }
                    state.remaining = state.length
                    state.data = ByteArrayOutputStream()
                }
                1 -> {
                    val header = ByteArray(7)
                    if (!readFully(header)) return null
                    state.delta = ((header[0].toInt() and 0xFF) shl 16) or
                        ((header[1].toInt() and 0xFF) shl 8) or (header[2].toInt() and 0xFF)
                    state.length = ((header[3].toInt() and 0xFF) shl 16) or
                        ((header[4].toInt() and 0xFF) shl 8) or (header[5].toInt() and 0xFF)
                    state.type = header[6].toInt() and 0xFF
                    state.hasExtendedTimestamp = state.delta == 0xFFFFFF
                    if (state.hasExtendedTimestamp) {
                        val extended = ByteArray(4)
                        if (!readFully(extended)) return null
                        state.delta = ((extended[0].toInt() and 0xFF) shl 24) or
                            ((extended[1].toInt() and 0xFF) shl 16) or
                            ((extended[2].toInt() and 0xFF) shl 8) or
                            (extended[3].toInt() and 0xFF)
                    }
                    state.timestamp += state.delta
                    state.remaining = state.length
                    state.data = ByteArrayOutputStream()
                }
                2 -> {
                    val header = ByteArray(3)
                    if (!readFully(header)) return null
                    state.delta = ((header[0].toInt() and 0xFF) shl 16) or
                        ((header[1].toInt() and 0xFF) shl 8) or (header[2].toInt() and 0xFF)
                    state.hasExtendedTimestamp = state.delta == 0xFFFFFF
                    if (state.hasExtendedTimestamp) {
                        val extended = ByteArray(4)
                        if (!readFully(extended)) return null
                        state.delta = ((extended[0].toInt() and 0xFF) shl 24) or
                            ((extended[1].toInt() and 0xFF) shl 16) or
                            ((extended[2].toInt() and 0xFF) shl 8) or
                            (extended[3].toInt() and 0xFF)
                    }
                    state.timestamp += state.delta
                    state.remaining = state.length
                    state.data = ByteArrayOutputStream()
                }
                else -> {
                    if (state.remaining == 0) {
                        state.timestamp += state.delta
                        state.remaining = state.length
                        state.data = ByteArrayOutputStream()
                    }
                    if (state.hasExtendedTimestamp) {
                        val extended = ByteArray(4)
                        if (!readFully(extended)) return null
                    }
                }
            }

            if (state.remaining == 0) {
                return state.type to state.data.toByteArray()
            }
            val size = minOf(state.remaining, incomingChunkSize)
            val chunk = ByteArray(size)
            if (!readFully(chunk)) return null
            state.data.write(chunk)
            state.remaining -= size
            if (state.remaining == 0) {
                return state.type to state.data.toByteArray()
            }
        }
    }

    /** 读取消息直到出现指定 AMF0 字符串，返回其中解析到的数字。 */
    private fun waitFor(token: String): List<Double>? {
        repeat(32) {
            val message = readMessage() ?: return null
            val type = message.first
            val payload = message.second
            if (type == 1 && payload.size >= 4) {
                incomingChunkSize = ((payload[0].toInt() and 0xFF) shl 24) or
                    ((payload[1].toInt() and 0xFF) shl 16) or
                    ((payload[2].toInt() and 0xFF) shl 8) or (payload[3].toInt() and 0xFF)
            }
            if (type == 5 && payload.size >= 4) {
                ackWindow = ((payload[0].toInt() and 0xFF) shl 24) or
                    ((payload[1].toInt() and 0xFF) shl 16) or
                    ((payload[2].toInt() and 0xFF) shl 8) or (payload[3].toInt() and 0xFF)
            }
            val strings = ArrayList<String>()
            val numbers = ArrayList<Double>()
            collectAmf(payload, strings, numbers)
            if (strings.contains(token)) {
                return numbers
            }
        }
        return null
    }

    private fun startReader() {
        readerRunning = false
        readerThread?.join(300)
        readerRunning = true
        readerThread = Thread {
            val buffer = ByteArray(8192)
            val stream = input
            while (readerRunning && stream != null) {
                try {
                    val read = stream.read(buffer)
                    if (read <= 0) break
                    bytesRead += read
                    if (ackWindow > 0 && bytesRead - lastAck >= ackWindow) {
                        sendAcknowledgement()
                    }
                } catch (t: Throwable) {
                    break
                }
            }
            connected = false
        }.also {
            it.isDaemon = true
            it.name = "dcm-rtmp-reader"
            it.start()
        }
    }

    private fun sendAcknowledgement() {
        val value = (bytesRead and 0xFFFFFFFFL).toInt()
        sendMessage(3, 0, 0, uint32be(value), 2)
        lastAck = bytesRead
    }

    private fun uint24be(value: Int) = byteArrayOf(
        ((value shr 16) and 0xFF).toByte(),
        ((value shr 8) and 0xFF).toByte(),
        (value and 0xFF).toByte(),
    )

    private fun uint32be(value: Int) = byteArrayOf(
        ((value shr 24) and 0xFF).toByte(),
        ((value shr 16) and 0xFF).toByte(),
        ((value shr 8) and 0xFF).toByte(),
        (value and 0xFF).toByte(),
    )

    private fun amfNumber(value: Double): ByteArray {
        val out = ByteArrayOutputStream()
        out.write(0x00)
        val bits = java.lang.Double.doubleToLongBits(value)
        for (index in 7 downTo 0) {
            out.write(((bits shr (index * 8)) and 0xFF).toInt())
        }
        return out.toByteArray()
    }

    private fun amfString(value: String): ByteArray {
        val bytes = value.toByteArray(Charsets.UTF_8)
        val out = ByteArrayOutputStream()
        out.write(0x02)
        out.write((bytes.size shr 8) and 0xFF)
        out.write(bytes.size and 0xFF)
        out.write(bytes)
        return out.toByteArray()
    }

    /** AMF0 对象的属性名是不带类型标记的 UTF-8 字符串（仅长度 + 数据）。 */
    private fun amfUString(value: String): ByteArray {
        val bytes = value.toByteArray(Charsets.UTF_8)
        val out = ByteArrayOutputStream()
        out.write((bytes.size shr 8) and 0xFF)
        out.write(bytes.size and 0xFF)
        out.write(bytes)
        return out.toByteArray()
    }

    private fun amfProperty(name: String, value: ByteArray): ByteArray {
        return amfUString(name) + value
    }

    private fun amfObjectStart() = byteArrayOf(0x03)

    private fun amfObjectEnd() = byteArrayOf(0x00, 0x00, 0x09)

    private fun amfNull() = byteArrayOf(0x05)

    private fun collectAmf(payload: ByteArray, strings: ArrayList<String>, numbers: ArrayList<Double>) {
        var offset = 0
        while (offset < payload.size) {
            offset = skipAmfValue(payload, offset, strings, numbers, 0)
            if (offset < 0) return
        }
    }

    private fun skipAmfValue(
        payload: ByteArray,
        start: Int,
        strings: ArrayList<String>,
        numbers: ArrayList<Double>,
        depth: Int,
    ): Int {
        if (depth > 8 || start >= payload.size) return -1
        var offset = start
        val marker = payload[offset].toInt() and 0xFF
        offset += 1
        when (marker) {
            0x00 -> {
                if (offset + 8 > payload.size) return -1
                var bits = 0L
                for (index in 0 until 8) {
                    bits = (bits shl 8) or (payload[offset + index].toLong() and 0xFF)
                }
                numbers.add(java.lang.Double.longBitsToDouble(bits))
                return offset + 8
            }
            0x01 -> return offset + 1
            0x02 -> {
                if (offset + 2 > payload.size) return -1
                val length = ((payload[offset].toInt() and 0xFF) shl 8) or
                    (payload[offset + 1].toInt() and 0xFF)
                offset += 2
                if (offset + length > payload.size) return -1
                strings.add(String(payload, offset, length, Charsets.UTF_8))
                return offset + length
            }
            0x03 -> return skipAmfProperties(payload, offset, strings, numbers, depth)
            0x05, 0x06 -> return offset
            0x08 -> {
                if (offset + 4 > payload.size) return -1
                return skipAmfProperties(payload, offset + 4, strings, numbers, depth)
            }
            0x0A -> {
                if (offset + 4 > payload.size) return -1
                var count = 0
                for (index in 0 until 4) {
                    count = (count shl 8) or (payload[offset + index].toInt() and 0xFF)
                }
                offset += 4
                repeat(count) {
                    offset = skipAmfValue(payload, offset, strings, numbers, depth + 1)
                    if (offset < 0) return -1
                }
                return offset
            }
            0x0B -> return offset + 10
            0x0C, 0x0F -> {
                if (offset + 4 > payload.size) return -1
                var length = 0
                for (index in 0 until 4) {
                    length = (length shl 8) or (payload[offset + index].toInt() and 0xFF)
                }
                offset += 4
                if (offset + length > payload.size) return -1
                strings.add(String(payload, offset, length, Charsets.UTF_8))
                return offset + length
            }
            else -> return -1
        }
    }

    private fun skipAmfProperties(
        payload: ByteArray,
        start: Int,
        strings: ArrayList<String>,
        numbers: ArrayList<Double>,
        depth: Int,
    ): Int {
        var offset = start
        while (true) {
            if (offset + 2 > payload.size) return -1
            val length = ((payload[offset].toInt() and 0xFF) shl 8) or
                (payload[offset + 1].toInt() and 0xFF)
            offset += 2
            if (length == 0) {
                return offset + 1
            }
            if (offset + length > payload.size) return -1
            offset += length
            offset = skipAmfValue(payload, offset, strings, numbers, depth + 1)
            if (offset < 0) return -1
        }
    }

    private fun parseUrl(url: String): Endpoint? {
        val prefix = "rtmp://"
        if (!url.startsWith(prefix)) {
            return null
        }
        val rest = url.substring(prefix.length)
        val slash = rest.indexOf('/')
        if (slash <= 0) {
            return null
        }
        val authority = rest.substring(0, slash)
        val path = rest.substring(slash + 1)
        val colon = authority.indexOf(':')
        val host = if (colon >= 0) authority.substring(0, colon) else authority
        val port = if (colon >= 0) {
            authority.substring(colon + 1).toIntOrNull() ?: 1935
        } else {
            1935
        }
        val lastSlash = path.lastIndexOf('/')
        val app = if (lastSlash >= 0) path.substring(0, lastSlash) else ""
        val stream = if (lastSlash >= 0) path.substring(lastSlash + 1) else path
        if (host.isEmpty() || stream.isEmpty()) {
            return null
        }
        return Endpoint(host, port, app, stream, "rtmp://$authority/$app")
    }
}
