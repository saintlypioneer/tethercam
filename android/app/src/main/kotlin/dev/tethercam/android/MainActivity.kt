package dev.tethercam.android

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.os.Bundle
import android.view.Gravity
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView

/** Status screen. All the controls live on the Mac; this only has to be visible to start the service. */
class MainActivity : Activity() {
    private lateinit var status: TextView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val pad = (24 * resources.displayMetrics.density).toInt()
        status = TextView(this).apply {
            textSize = 18f
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
        }
        val stop = Button(this).apply {
            text = "Stop"
            setOnClickListener {
                stopService(Intent(this@MainActivity, CameraService::class.java))
                finishAndRemoveTask()
            }
        }
        setContentView(LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.BLACK)
            setPadding(pad, pad, pad, pad)
            addView(status)
            addView(stop, LinearLayout.LayoutParams(-2, -2).apply { topMargin = pad })
        })
    }

    override fun onResume() {
        super.onResume()
        CameraService.onStatus = { text -> runOnUiThread { status.text = text } }
        if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            startForegroundService(Intent(this, CameraService::class.java))
        } else {
            status.text = "TetherCam needs camera access to send video to your Mac."
            requestPermissions(arrayOf(Manifest.permission.CAMERA, Manifest.permission.POST_NOTIFICATIONS), 1)
        }
    }

    override fun onPause() {
        CameraService.onStatus = null
        super.onPause()
    }
}
