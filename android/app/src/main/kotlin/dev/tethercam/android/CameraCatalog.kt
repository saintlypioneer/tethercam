package dev.tethercam.android

import android.content.Context
import android.graphics.ImageFormat
import android.hardware.camera2.CameraCharacteristics as CC
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
import android.media.CamcorderProfile
import android.media.MediaCodec
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.hypot
import kotlin.math.roundToInt

/** Describes every camera and individual lens on this phone to the Mac. */
class CameraCatalog(context: Context) {
    private val manager = context.getSystemService(CameraManager::class.java)

    fun describe(): JSONObject {
        val cameras = JSONArray()
        val ids = manager.cameraIdList
        // Some phones also list a lens on its own that is already part of the combined back camera.
        val members = ids.flatMap { manager.getCameraCharacteristics(it).physicalCameraIds }.toSet()
        val widestFront = ids.map(manager::getCameraCharacteristics).filter(::isFront).minOfOrNull(::equivalentFocal)
        for (id in ids.filter { it !in members }) {
            val chars = manager.getCameraCharacteristics(id)
            val physical = chars.physicalCameraIds
            cameras.put(entry(id, null, chars, widestFront))
            if (physical.size > 1) {
                val main = equivalentFocal(chars)
                physical.map { it to manager.getCameraCharacteristics(it) }
                    .sortedBy { equivalentFocal(it.second) }
                    .forEach { (pid, pc) -> cameras.put(entry(id, pid, pc, main)) }
            }
        }
        return JSONObject()
            .put("event", "hello")
            .put("model", "${Build.MANUFACTURER} ${Build.MODEL}")
            .put("cameras", cameras)
    }

    private fun entry(id: String, physicalId: String?, c: CC, referenceFocal: Double?): JSONObject {
        val front = isFront(c)
        val focal = equivalentFocal(c)
        val name = when {
            front -> if (focal > referenceFocal!! * 1.1) "Front, narrow" else "Front"
            physicalId == null -> if (c.physicalCameraIds.size > 1) "Back, automatic lens" else "Back"
            focal < referenceFocal!! * 0.8 -> "Back, ultra wide"
            focal > referenceFocal * 1.5 -> "Back, telephoto"
            else -> "Back, main"
        }
        val zoom = c.get(CC.CONTROL_ZOOM_RATIO_RANGE)
        val ev = c.get(CC.CONTROL_AE_COMPENSATION_RANGE)
        val evStep = c.get(CC.CONTROL_AE_COMPENSATION_STEP)
        val iso = c.get(CC.SENSOR_INFO_SENSITIVITY_RANGE)
        val exposure = c.get(CC.SENSOR_INFO_EXPOSURE_TIME_RANGE)
        val json = JSONObject()
            .put("id", id)
            .put("name", name)
            .put("focal", focal.roundToInt())
            .put("front", front)
            .put("sensorOrientation", c.get(CC.SENSOR_ORIENTATION) ?: 90)
            .put("zoomMin", (zoom?.lower ?: 1f).toDouble())
            .put("zoomMax", (zoom?.upper ?: 1f).toDouble())
            .put("evMin", (ev?.lower ?: 0) * (evStep?.toDouble() ?: 0.0))
            .put("evMax", (ev?.upper ?: 0) * (evStep?.toDouble() ?: 0.0))
            .put("minFocusDistance", (c.get(CC.LENS_INFO_MINIMUM_FOCUS_DISTANCE) ?: 0f).toDouble())
            .put("torch", c.get(CC.FLASH_INFO_AVAILABLE) ?: false)
            .put("formats", formats(id, c))
        physicalId?.let { json.put("physicalId", it) }
        if (iso != null && exposure != null) {
            json.put("isoMin", iso.lower).put("isoMax", iso.upper)
                .put("exposureMinNs", exposure.lower).put("exposureMaxNs", exposure.upper)
        }
        if (Build.VERSION.SDK_INT >= 36) {
            val modes = c.get(CC.COLOR_CORRECTION_AVAILABLE_MODES)
            val range = c.get(CC.COLOR_CORRECTION_COLOR_TEMPERATURE_RANGE)
            if (range != null && modes?.contains(CameraMetadata.COLOR_CORRECTION_MODE_CCT) == true) {
                json.put("kelvinMin", range.lower).put("kelvinMax", range.upper)
            }
        }
        return json
    }

    private fun formats(id: String, c: CC): JSONArray {
        val map = c.get(CC.SCALER_STREAM_CONFIGURATION_MAP)!!
        val fpsRanges = c.get(CC.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)!!
        val rates = fpsRanges.filter { it.lower == it.upper }.map { it.upper }.filter { it in 24..60 }.distinct()
        val out = JSONArray()
        map.getOutputSizes(MediaCodec::class.java)
            .filter { it.height >= 720 && it.width <= 4096 }
            .filter { it.width * 9 == it.height * 16 || it.width * 3 == it.height * 4 }
            .sortedByDescending { it.width.toLong() * it.height }
            .forEach { size ->
                val minDuration = map.getOutputMinFrameDuration(ImageFormat.PRIVATE, size)
                val fps = rates.filter { minDuration == 0L || 1_000_000_000L / it >= minDuration - 100_000 }.sorted()
                if (fps.isNotEmpty()) out.put(JSONObject()
                    .put("width", size.width).put("height", size.height).put("fps", JSONArray(fps))
                    .apply { recorderBitrate(id, size.width, size.height)?.let { put("recorderBitrate", it) } })
            }
        return out
    }

    /** The bitrate Android's own recorder profile uses at this size, as a quality reference. */
    private fun recorderBitrate(id: String, width: Int, height: Int): Int? {
        val quality = when (width to height) {
            3840 to 2160 -> CamcorderProfile.QUALITY_2160P
            1920 to 1080 -> CamcorderProfile.QUALITY_1080P
            1280 to 720 -> CamcorderProfile.QUALITY_720P
            else -> return null
        }
        if (Build.VERSION.SDK_INT < 31) return null
        return CamcorderProfile.getAll(id, quality)?.videoProfiles?.firstOrNull()?.bitrate
    }

    private fun isFront(c: CC) = c.get(CC.LENS_FACING) == CameraMetadata.LENS_FACING_FRONT

    private fun equivalentFocal(c: CC): Double {
        val f = c.get(CC.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)?.firstOrNull() ?: return 0.0
        val s = c.get(CC.SENSOR_INFO_PHYSICAL_SIZE) ?: return 0.0
        return f * 43.27 / hypot(s.width.toDouble(), s.height.toDouble())
    }
}
