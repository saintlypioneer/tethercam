package dev.tethercam.android

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.os.PowerManager

/** Keeps the camera usable while the phone's screen is off or another app is in front. */
class CameraService : Service() {
    companion object {
        @Volatile var onStatus: ((String) -> Unit)? = null
            set(value) { field = value; value?.invoke(lastStatus) }
        @Volatile private var lastStatus = "Starting…"

        fun status(text: String) {
            lastStatus = text
            onStatus?.invoke(text)
        }
    }

    private var server: StreamServer? = null
    private lateinit var wakeLock: PowerManager.WakeLock

    override fun onCreate() {
        super.onCreate()
        val channel = NotificationChannel("camera", "Camera connection", NotificationManager.IMPORTANCE_LOW)
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        startForeground(1, Notification.Builder(this, "camera")
            .setSmallIcon(android.R.drawable.ic_menu_camera)
            .setContentTitle("TetherCam is available to your Mac")
            .setContentIntent(open)
            .setOngoing(true)
            .build(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA)
        wakeLock = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "tethercam:stream")
        server = StreamServer(this, wakeLock).also { it.start() }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int) = START_NOT_STICKY
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        server?.shutdown()
        super.onDestroy()
    }
}
