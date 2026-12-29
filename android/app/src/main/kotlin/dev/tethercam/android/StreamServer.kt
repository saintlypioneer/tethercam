package dev.tethercam.android

import android.content.Context
import android.net.LocalServerSocket
import android.net.LocalSocket
import android.os.PowerManager
import android.os.Process
import android.system.Os
import android.system.OsConstants
import android.util.Log
import android.view.OrientationEventListener
import org.json.JSONObject
import java.io.DataInputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicInteger

const val TAG = "TetherCam"

/** Message types. Every message is [u32 length of the rest][u8 type][body], big endian. */
object Msg {
    const val JSON = 1
    const val CODEC_CONFIG = 2
    const val HEVC_FRAME = 3   // [i64 ptsNs][u8 isKey][annex-B data]
    const val RAW_FRAME = 4    // [i64 ptsNs][u16 width][u16 height][NV12, tightly packed]
}

/**
 * Listens on an abstract unix socket that the Mac reaches through adb over USB.
 * Nothing is exposed on a network interface.
 */
class StreamServer(private val context: Context, private val wakeLock: PowerManager.WakeLock) : Thread("server") {
    private val socket = LocalServerSocket("tethercam")
    @Volatile private var running = true
    @Volatile private var client: Connection? = null

    override fun run() {
        CameraService.status("Ready. Waiting for the Mac…")
        while (running) {
            val s = try { socket.accept() } catch (e: IOException) { break }
            // Any app on the phone can reach an abstract socket, so only accept adbd (shell or root).
            val uid = s.peerCredentials.uid
            if (uid != Process.SHELL_UID && uid != Process.ROOT_UID) {
                Log.w(TAG, "rejected connection from uid $uid")
                s.close()
                continue
            }
            client?.close()
            client?.join()
            client = Connection(s).also { it.start() }
        }
        client?.close()
    }

    fun shutdown() {
        running = false
        try { Os.shutdown(socket.fileDescriptor, OsConstants.SHUT_RDWR) } catch (_: Exception) {}
        socket.close()
        client?.close()
    }

    private inner class Connection(private val s: LocalSocket) : Thread("reader"), FrameSink {
        private val queue = LinkedBlockingQueue<ByteBuffer>()
        private val queuedFrames = AtomicInteger()
        @Volatile private var closed = false
        private val writeLock = Any()

        private val writer = Thread({
            try {
                while (!closed) {
                    val buf = queue.take()
                    if (buf === END) break
                    val isFrame = buf.get(4).toInt() == Msg.HEVC_FRAME
                    synchronized(writeLock) { writeFully(buf) }
                    if (isFrame) queuedFrames.decrementAndGet()
                }
            } catch (e: Exception) {
                close()
            }
        }, "writer")

        private val streamer = CameraStreamer(context, this)
        private val orientation = object : OrientationEventListener(context) {
            var last = -1
            override fun onOrientationChanged(degrees: Int) {
                if (degrees == ORIENTATION_UNKNOWN) return
                // Hysteresis: only switch once clearly past the 45° boundary.
                if (last >= 0) {
                    val diff = Math.abs(degrees - last).let { minOf(it, 360 - it) }
                    if (diff < 60) return
                }
                val snapped = ((degrees + 45) / 90 * 90) % 360
                if (snapped != last) {
                    last = snapped
                    json(JSONObject().put("event", "orientation").put("degrees", snapped))
                }
            }
        }

        override fun run() {
            wakeLock.acquire()
            writer.start()
            orientation.enable()
            CameraService.status("Connected to the Mac")
            try {
                json(CameraCatalog(context).describe())
                val input = DataInputStream(s.inputStream.buffered())
                while (!closed) {
                    val len = input.readInt()
                    if (len < 1 || len > 1 shl 20) throw IOException("bad message length $len")
                    val type = input.readUnsignedByte()
                    val body = ByteArray(len - 1).also(input::readFully)
                    if (type == Msg.JSON) streamer.handle(JSONObject(String(body)))
                }
            } catch (e: Exception) {
                Log.i(TAG, "connection ended: $e")
            } finally {
                orientation.disable()
                close()
                streamer.release()
                queue.add(END)
                wakeLock.release()
                CameraService.status("Ready. Waiting for the Mac…")
            }
        }

        fun close() {
            if (closed) return
            closed = true
            try { s.shutdownInput(); s.shutdownOutput() } catch (_: Exception) {}
            try { s.close() } catch (_: Exception) {}
        }

        private fun writeFully(buf: ByteBuffer) {
            val out = s.fileDescriptor ?: throw IOException("closed")
            while (buf.hasRemaining()) Os.write(out, buf)
        }

        override val backlog get() = queuedFrames.get()

        override fun json(message: JSONObject) {
            val body = message.toString().toByteArray()
            queue.add(ByteBuffer.allocate(5 + body.size).apply {
                putInt(1 + body.size); put(Msg.JSON.toByte()); put(body); flip()
            })
        }

        override fun codecConfig(data: ByteBuffer) {
            queue.add(ByteBuffer.allocate(5 + data.remaining()).apply {
                putInt(1 + data.remaining()); put(Msg.CODEC_CONFIG.toByte()); put(data); flip()
            })
        }

        override fun hevcFrame(ptsNs: Long, key: Boolean, data: ByteBuffer) {
            queuedFrames.incrementAndGet()
            queue.add(ByteBuffer.allocateDirect(14 + data.remaining()).apply {
                putInt(10 + data.remaining()); put(Msg.HEVC_FRAME.toByte())
                putLong(ptsNs); put(if (key) 1 else 0); put(data); flip()
            })
        }

        /** Blocks until sent, so an overloaded link drops camera frames rather than queueing them. */
        override fun rawFrame(message: ByteBuffer) {
            try {
                synchronized(writeLock) { writeFully(message) }
            } catch (e: Exception) {
                close()
            }
        }
    }

    private companion object { val END: ByteBuffer = ByteBuffer.allocate(0) }
}

interface FrameSink {
    /** Encoded frames waiting to be written. */
    val backlog: Int
    fun json(message: JSONObject)
    fun codecConfig(data: ByteBuffer)
    fun hevcFrame(ptsNs: Long, key: Boolean, data: ByteBuffer)
    fun rawFrame(message: ByteBuffer)
}
