package dev.tethercam.android

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.ImageFormat
import android.graphics.Rect
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.TotalCaptureResult
import android.hardware.camera2.params.MeteringRectangle
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.Image
import android.media.ImageReader
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.util.Range
import android.view.Surface
import org.json.JSONObject
import java.nio.ByteBuffer

/** Owns the open camera and the encoder. Everything runs on [handler]'s thread unless noted. */
class CameraStreamer(context: Context, private val sink: FrameSink) {
    private val manager = context.getSystemService(CameraManager::class.java)
    private val thread = HandlerThread("camera").apply { start() }
    private val handler = Handler(thread.looper)
    private val executor = java.util.concurrent.Executor { handler.post(it) }
    private val outputThread = HandlerThread("output").apply { start() }
    private val outputHandler = Handler(outputThread.looper)

    /** Bumped on every start/stop so late callbacks from a previous session are ignored. */
    private var generation = 0
    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var codec: MediaCodec? = null
    private var reader: ImageReader? = null
    private var surface: Surface? = null

    private lateinit var chars: CameraCharacteristics
    private lateinit var lens: CameraCharacteristics
    private var physicalId: String? = null
    private var width = 0
    private var height = 0
    private var fps = 30
    private var controls = JSONObject()
    private var focusRegion: MeteringRectangle? = null

    fun handle(message: JSONObject) {
        handler.post {
            try {
                when (message.getString("cmd")) {
                    "start" -> start(message)
                    "stop" -> stop()
                    "controls" -> { controls = message; applyControls() }
                    "focusAt" -> focusAt(message.getDouble("x"), message.getDouble("y"))
                    "keyframe" -> requestKeyframe()
                }
            } catch (e: Exception) {
                Log.e(TAG, "command failed: $message", e)
                fail(e.message ?: e.toString())
            }
        }
    }

    fun release() {
        handler.post { stop(); thread.quitSafely(); outputThread.quitSafely() }
        thread.join(3000)
    }

    private fun fail(text: String) {
        stop()
        sink.json(JSONObject().put("event", "error").put("message", text))
    }

    private fun stop() {
        generation++
        focusRegion = null
        try { session?.close() } catch (_: Exception) {}
        session = null
        device?.close(); device = null
        codec?.let { try { it.stop() } catch (_: Exception) {}; it.release() }; codec = null
        reader?.close(); reader = null
        surface?.release(); surface = null
    }

    @SuppressLint("MissingPermission") // The service only starts once CAMERA is granted.
    private fun start(m: JSONObject) {
        stop()
        val gen = generation
        val id = m.getString("id")
        physicalId = m.optString("physicalId").ifEmpty { null }
        chars = manager.getCameraCharacteristics(id)
        lens = physicalId?.let { manager.getCameraCharacteristics(it) } ?: chars
        width = m.getInt("width"); height = m.getInt("height"); fps = m.getInt("fps")
        controls = m.getJSONObject("controls")
        surface = if (m.getString("codec") == "raw") openRaw() else openEncoder(m.getInt("bitrate"), gen)

        manager.openCamera(id, executor, object : CameraDevice.StateCallback() {
            override fun onOpened(d: CameraDevice) {
                if (gen != generation) { d.close(); return }
                device = d
                try { createSession(d, gen) } catch (e: Exception) { fail(e.message ?: e.toString()) }
            }
            override fun onDisconnected(d: CameraDevice) {
                d.close()
                if (gen == generation) fail("Another app on the phone took the camera.")
            }
            override fun onError(d: CameraDevice, error: Int) {
                d.close()
                if (gen == generation) fail("The phone's camera reported error $error.")
            }
        })
    }

    private fun createSession(d: CameraDevice, gen: Int) {
        val output = OutputConfiguration(surface!!)
        physicalId?.let { output.setPhysicalCameraId(it) }
        val config = SessionConfiguration(SessionConfiguration.SESSION_REGULAR, listOf(output), executor,
            object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(s: CameraCaptureSession) {
                    if (gen != generation) return
                    session = s
                    try {
                        applyControls()
                        sink.json(JSONObject().put("event", "started")
                            .put("width", width).put("height", height).put("fps", fps))
                    } catch (e: Exception) { fail(e.message ?: e.toString()) }
                }
                override fun onConfigureFailed(s: CameraCaptureSession) {
                    if (gen == generation) fail("This camera doesn't support ${width}×$height at $fps fps.")
                }
            })
        // Lets the camera pick its pipeline for the right frame rate and stabilization up front.
        config.sessionParameters = request().build()
        d.createCaptureSession(config)
    }

    // region Request

    private fun request(): CaptureRequest.Builder {
        val pid = physicalId
        val b = if (pid == null) device!!.createCaptureRequest(CameraDevice.TEMPLATE_RECORD)
                else device!!.createCaptureRequest(CameraDevice.TEMPLATE_RECORD, setOf(pid))
        val physicalKeys = if (pid == null) emptyList() else chars.availablePhysicalCameraRequestKeys.orEmpty()

        fun <T : Any> set(key: CaptureRequest.Key<T>, value: T) {
            b.set(key, value)
            if (key in physicalKeys) b.setPhysicalCameraKey(key, value, pid!!)
        }

        set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, Range(fps, fps))

        val zoom = controls.optDouble("zoom", 1.0).toFloat()
        val zoomRange = lens.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE)
        set(CaptureRequest.CONTROL_ZOOM_RATIO, zoomRange?.clamp(zoom) ?: zoom)

        // Exposure
        val iso = controls.optInt("iso", 0)
        val exposure = controls.optLong("exposureNs", 0)
        if (iso > 0 && exposure > 0) {
            set(CaptureRequest.CONTROL_AE_MODE, CameraMetadata.CONTROL_AE_MODE_OFF)
            set(CaptureRequest.SENSOR_SENSITIVITY, iso)
            set(CaptureRequest.SENSOR_EXPOSURE_TIME, minOf(exposure, 1_000_000_000L / fps))
            set(CaptureRequest.SENSOR_FRAME_DURATION, 1_000_000_000L / fps)
        } else {
            set(CaptureRequest.CONTROL_AE_MODE, CameraMetadata.CONTROL_AE_MODE_ON)
            set(CaptureRequest.CONTROL_AE_LOCK, controls.optBoolean("aeLock"))
            val step = lens.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_STEP)?.toDouble() ?: 0.0
            if (step > 0) set(CaptureRequest.CONTROL_AE_EXPOSURE_COMPENSATION,
                Math.round(controls.optDouble("ev", 0.0) / step).toInt())
        }

        // Focus
        val region = focusRegion
        when {
            controls.has("focusDistance") -> {
                set(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_OFF)
                set(CaptureRequest.LENS_FOCUS_DISTANCE, controls.getDouble("focusDistance").toFloat())
            }
            region != null -> {
                set(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_AUTO)
                set(CaptureRequest.CONTROL_AF_REGIONS, arrayOf(region))
                if ((lens.get(CameraCharacteristics.CONTROL_MAX_REGIONS_AE) ?: 0) > 0)
                    set(CaptureRequest.CONTROL_AE_REGIONS, arrayOf(region))
            }
            else -> set(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO)
        }

        // White balance
        val kelvin = controls.optInt("kelvin", 0)
        if (Build.VERSION.SDK_INT >= 36 && kelvin > 0) {
            set(CaptureRequest.CONTROL_AWB_MODE, CameraMetadata.CONTROL_AWB_MODE_OFF)
            set(CaptureRequest.COLOR_CORRECTION_MODE, CameraMetadata.COLOR_CORRECTION_MODE_CCT)
            set(CaptureRequest.COLOR_CORRECTION_COLOR_TEMPERATURE, kelvin)
            set(CaptureRequest.COLOR_CORRECTION_COLOR_TINT, 0)
        } else {
            set(CaptureRequest.CONTROL_AWB_MODE, CameraMetadata.CONTROL_AWB_MODE_AUTO)
            set(CaptureRequest.CONTROL_AWB_LOCK, controls.optBoolean("awbLock"))
        }

        val stabilize = controls.optBoolean("stabilization")
        set(CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE,
            if (stabilize) CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_ON
            else CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_OFF)
        if (lens.get(CameraCharacteristics.LENS_INFO_AVAILABLE_OPTICAL_STABILIZATION)?.contains(1) == true)
            set(CaptureRequest.LENS_OPTICAL_STABILIZATION_MODE, CameraMetadata.LENS_OPTICAL_STABILIZATION_MODE_ON)

        if (chars.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true)
            set(CaptureRequest.FLASH_MODE, if (controls.optBoolean("torch")) CameraMetadata.FLASH_MODE_TORCH
                                           else CameraMetadata.FLASH_MODE_OFF)
        return b
    }

    private fun applyControls() {
        val s = session ?: return
        if (controls.has("focusDistance") || controls.optBoolean("resetFocus")) focusRegion = null
        val r = request().apply { addTarget(surface!!) }.build()
        s.setSingleRepeatingRequest(r, executor, results)
    }

    /** [x], [y] are 0..1 in the unrotated camera frame. */
    private fun focusAt(x: Double, y: Double) {
        val s = session ?: return
        if ((lens.get(CameraCharacteristics.CONTROL_MAX_REGIONS_AF) ?: 0) == 0) return
        val a: Rect = lens.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE)!!
        // The stream is a centered crop of the sensor's active area.
        val scale = minOf(a.width().toDouble() / width, a.height().toDouble() / height)
        val w = width * scale; val h = height * scale
        val side = (minOf(w, h) * 0.12).toInt()
        val cx = (a.width() - w) / 2 + x * w
        val cy = (a.height() - h) / 2 + y * h
        val left = (cx - side / 2).toInt().coerceIn(0, a.width() - side)
        val top = (cy - side / 2).toInt().coerceIn(0, a.height() - side)
        focusRegion = MeteringRectangle(left, top, side, side, MeteringRectangle.METERING_WEIGHT_MAX)
        controls.remove("focusDistance")
        applyControls()
        s.captureSingleRequest(request().apply {
            addTarget(surface!!)
            set(CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_START)
        }.build(), executor, object : CameraCaptureSession.CaptureCallback() {})
    }

    private val results = object : CameraCaptureSession.CaptureCallback() {
        private var last = 0L
        override fun onCaptureCompleted(s: CameraCaptureSession, r: CaptureRequest, total: TotalCaptureResult) {
            val now = System.nanoTime()
            if (now - last < 400_000_000L) return
            last = now
            val result: CaptureResult = physicalId?.let { total.physicalCameraTotalResults[it] } ?: total
            sink.json(JSONObject().put("event", "stats")
                .put("iso", result.get(CaptureResult.SENSOR_SENSITIVITY) ?: 0)
                .put("exposureNs", result.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 0L)
                .put("focusDistance", (result.get(CaptureResult.LENS_FOCUS_DISTANCE) ?: 0f).toDouble())
                .put("activeLens", physicalId ?: total.get(CaptureResult.LOGICAL_MULTI_CAMERA_ACTIVE_PHYSICAL_ID) ?: ""))
        }
    }

    // endregion
    // region HEVC

    private fun openEncoder(bitrate: Int, gen: Int): Surface {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, width, height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.HEVCProfileMain)
            setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
            setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_OPERATING_RATE, fps)
            setInteger(MediaFormat.KEY_PRIORITY, 0)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
            setInteger(MediaFormat.KEY_LATENCY, 1)
            setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
            setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
            setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
        }
        val c = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_HEVC)
        codec = c
        var dropping = false
        c.setCallback(object : MediaCodec.Callback() {
            override fun onInputBufferAvailable(codec: MediaCodec, index: Int) {}
            override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {}
            override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
                handler.post { if (gen == generation) fail("Encoder error: ${e.diagnosticInfo}") }
            }
            override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
                try {
                    val data = codec.getOutputBuffer(index) ?: return
                    data.position(info.offset).limit(info.offset + info.size)
                    val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                    when {
                        info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0 -> sink.codecConfig(data)
                        // USB can't keep up: skip to the next keyframe instead of building up delay.
                        !dropping && sink.backlog > MAX_BACKLOG -> { dropping = true; requestKeyframe() }
                        dropping && !(key && sink.backlog == 0) -> { if (key) requestKeyframe() }
                        else -> { dropping = false; sink.hevcFrame(info.presentationTimeUs * 1000, key, data) }
                    }
                    codec.releaseOutputBuffer(index, false)
                } catch (_: IllegalStateException) {
                    // Released while this callback was queued.
                }
            }
        }, outputHandler)
        c.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        return c.createInputSurface().also { c.start() }
    }

    private fun requestKeyframe() {
        try {
            codec?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) })
        } catch (_: IllegalStateException) {}
    }

    // endregion
    // region Raw

    private fun openRaw(): Surface {
        val r = ImageReader.newInstance(width, height, ImageFormat.YUV_420_888, 4)
        reader = r
        val message = ByteBuffer.allocateDirect(17 + width * height * 3 / 2)
        r.setOnImageAvailableListener({
            // Always take the newest image; the ones the link had no time for are dropped.
            val image = try { it.acquireLatestImage() } catch (_: IllegalStateException) { null }
            image?.use { img ->
                try { packNv12(img, message) } catch (_: IllegalStateException) { return@use }
                sink.rawFrame(message)
            }
        }, outputHandler)
        return r.surface
    }

    private fun packNv12(img: Image, out: ByteBuffer) {
        val w = img.width; val h = img.height
        out.clear()
        out.putInt(13 + w * h * 3 / 2).put(Msg.RAW_FRAME.toByte())
        out.putLong(img.timestamp).putShort(w.toShort()).putShort(h.toShort())

        fun rows(src: ByteBuffer, stride: Int, count: Int) {
            for (y in 0 until count) {
                val start = y * stride
                src.limit(minOf(start + w, src.capacity())).position(start)
                val n = src.remaining()
                out.put(src)
                for (i in n until w) out.put(-128) // U/V buffers can end one byte short
            }
        }
        val (yp, up, vp) = img.planes
        rows(yp.buffer.duplicate(), yp.rowStride, h)

        val u = up.buffer; val v = vp.buffer
        val interleavedUV = up.pixelStride == 2 && (0 until w / 2 - 1).all { u.get(2 * it + 1) == v.get(2 * it) }
        if (interleavedUV) {
            rows(u.duplicate(), up.rowStride, h / 2)
        } else {
            val row = ByteArray(w)
            for (y in 0 until h / 2) {
                for (x in 0 until w / 2) {
                    row[2 * x] = u.get(y * up.rowStride + x * up.pixelStride)
                    row[2 * x + 1] = v.get(y * vp.rowStride + x * vp.pixelStride)
                }
                out.put(row)
            }
        }
        out.flip()
    }

    // endregion

    private companion object { const val MAX_BACKLOG = 12 }
}
