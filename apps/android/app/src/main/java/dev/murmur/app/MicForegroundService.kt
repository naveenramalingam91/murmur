package dev.murmur.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Android 14+ Foreground Microphone Service ensuring uninterrupted on-device capture
 * when dictating via the Floating Bubble over any other app.
 */
class MicForegroundService : Service() {
    companion object {
        const val CHANNEL_ID = "murmur_mic_channel"
        const val NOTIFICATION_ID = 4201
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannel()
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("Murmur is listening offline")
            .setContentText("Audio stays on-device")
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setOngoing(true)
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        return START_NOT_STICKY
    }

    private fun ensureChannel() {
        val mgr = getSystemService(NotificationManager::class.java)
        if (mgr.getNotificationChannel(CHANNEL_ID) == null) {
            mgr.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Murmur Dictation", NotificationManager.IMPORTANCE_LOW),
            )
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
