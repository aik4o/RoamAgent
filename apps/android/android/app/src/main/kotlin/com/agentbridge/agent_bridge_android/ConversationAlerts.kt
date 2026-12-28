package com.agentbridge.agent_bridge_android

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import java.security.MessageDigest

private const val ALERTS = "conversation_events"
private const val CONNECTION = "desktop_connection"
private const val TARGET = "conversation_target"

private fun launcher(context: Context) =
    Intent.makeMainActivity(ComponentName(context, MainActivity::class.java)).addFlags(
        Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)

object ConversationAlerts {
    @Suppress("DEPRECATION")
    fun builder(context: Context, channel: String): Notification.Builder =
        if (Build.VERSION.SDK_INT >= 26) Notification.Builder(context, channel)
        else Notification.Builder(context)

    fun allowed(context: Context): Boolean {
        if (!context.getSystemService(NotificationManager::class.java).areNotificationsEnabled()) return false
        return Build.VERSION.SDK_INT < 26 || context.getSystemService(NotificationManager::class.java)
            .getNotificationChannel(ALERTS)?.importance != NotificationManager.IMPORTANCE_NONE
    }

    fun post(context: Context, target: String, title: String, agent: String) {
        if (!allowed(context)) return
        val manager = context.getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(
                ALERTS, "对话提醒", NotificationManager.IMPORTANCE_HIGH
            ))
        }
        val key = MessageDigest.getInstance("SHA-256").digest(target.toByteArray())
            .joinToString("") { "%02x".format(it) }
        // Reusing a task rooted at the previous tap can merely bring it to the
        // front without delivering the next target. Keep this entry transient.
        val open = Intent(context, ConversationEntry::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_MULTIPLE_TASK)
            .setAction("conversation.$key").putExtra(TARGET, target)
        val tap = PendingIntent.getActivity(context, 0, open,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        @Suppress("DEPRECATION")
        val alert = builder(context, ALERTS)
            .setSmallIcon(R.drawable.ic_conversation)
            .setContentTitle(title)
            .setContentText("$agent · 点击查看对话")
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setPriority(Notification.PRIORITY_HIGH)
            .setDefaults(Notification.DEFAULT_ALL)
            .setAutoCancel(true)
            .setContentIntent(tap).build()
        manager.notify(key, 1, alert)
    }

    fun background(context: Context, enable: Boolean): Boolean {
        val service = Intent(context, ConnectionService::class.java)
        if (!enable) {
            context.stopService(service)
            return true
        }
        if (!allowed(context)) return false
        return try {
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(service) != null
            else context.startService(service) != null
        } catch (_: RuntimeException) {
            false
        }
    }
}

// Only the private activity reached by our immutable PendingIntent accepts a target.
// The exported launcher and the QR pairing scheme cannot supply one.
class ConversationEntry : Activity() {
    companion object {
        private var pending: String? = null
        fun take(): String? = pending.also { pending = null }
        fun hasPending(): Boolean = pending != null
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        if (state == null) {
            pending = intent.getStringExtra(TARGET)
            startActivity(launcher(this))
        }
        finish()
    }
}

class ConnectionService : Service() {
    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CONNECTION, "后台持续连接", NotificationManager.IMPORTANCE_LOW))
        }
        val open = PendingIntent.getActivity(this, 0, launcher(this), PendingIntent.FLAG_IMMUTABLE)
        val notification = ConversationAlerts.builder(this, CONNECTION)
            .setSmallIcon(R.drawable.ic_conversation)
            .setContentTitle("后台持续连接已开启")
            .setContentText("正在监听电脑上的对话，可在设置中关闭")
            .setContentIntent(open)
            .setOngoing(true)
            .build()
        startForeground(2, notification)
        return START_NOT_STICKY
    }
}
