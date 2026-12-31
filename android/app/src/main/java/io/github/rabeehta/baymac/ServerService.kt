package io.github.rabeehta.baymac

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.PowerManager

/** Keeps the MCP server and the tunnel alive while Baymac is on. */
class ServerService : Service() {
    private var server: HttpServer? = null
    private var tunnel: Tunnel? = null
    private var awake: PowerManager.WakeLock? = null
    private val refresh: () -> Unit = {
        if (server != null) getSystemService(NotificationManager::class.java).notify(1, notification())
    }

    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(1, notification())
        val settings = Settings(this)
        if (intent?.action == STOP || !settings.enabled) {
            settings.enabled = false
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
            return START_NOT_STICKY
        }
        if (server == null) {
            try {
                server = HttpServer(settings.port, McpServer(this, settings)::handle).also { it.start() }
            } catch (_: java.io.IOException) {
                server = null
                Live.link(Live.Link.FAILED, problem = "Port ${settings.port} is in use by another app.")
                return START_STICKY
            }
            awake = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "baymac:server").also { it.acquire() }
            Live.watch(refresh)
        } else {
            tunnel?.stop()
        }
        tunnel = Tunnel(this, settings).also { it.start() }
        return START_STICKY
    }

    override fun onDestroy() {
        Live.unwatch(refresh)
        tunnel?.stop()
        server?.stop()
        server = null
        awake?.release()
        Live.link(Live.Link.OFF)
    }

    private fun notification(): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel("server", "Baymac is on", NotificationManager.IMPORTANCE_LOW))
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(this, 1, Intent(this, ServerService::class.java).setAction(STOP), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, "server")
            .setSmallIcon(R.drawable.ic_robot)
            .setContentTitle(when (Live.link) {
                Live.Link.ONLINE -> "Baymac is on"
                Live.Link.FAILED -> "Baymac is reconnecting"
                else -> "Baymac is waking up"
            })
            .setContentText(Live.lastAction.ifEmpty { "Your agents can use this phone." })
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .addAction(Notification.Action.Builder(null, "Turn off", stop).build())
            .build()
    }

    companion object {
        private const val STOP = "stop"

        fun turnOn(context: Context) {
            Settings(context).enabled = true
            context.startForegroundService(Intent(context, ServerService::class.java))
        }

        fun turnOff(context: Context) {
            Settings(context).enabled = false
            context.stopService(Intent(context, ServerService::class.java))
        }
    }
}

/** Comes back after a restart or an update if Baymac was on. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (Settings(context).enabled) ServerService.turnOn(context)
    }
}
