package io.github.rabeehta.baymac

import android.app.Notification
import android.app.RemoteInput
import android.content.Intent
import android.os.Bundle
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification

/** Reads notifications and acts on them, once the owner allows it. */
class NotificationService : NotificationListenerService() {
    override fun onListenerConnected() { instance = this }
    override fun onListenerDisconnected() { instance = null }

    private fun find(key: String): StatusBarNotification = activeNotifications.firstOrNull { it.key == key }
        ?: throw ToolError("That notification is gone. Call list_notifications again.")

    fun list(): String {
        val shown = activeNotifications.filter { it.packageName != packageName && it.notification.flags and Notification.FLAG_GROUP_SUMMARY == 0 }
        if (shown.isEmpty()) return "No notifications."
        return shown.joinToString("\n\n") { item ->
            val extras = item.notification.extras
            val text = extras.getCharSequence(Notification.EXTRA_BIG_TEXT) ?: extras.getCharSequence(Notification.EXTRA_TEXT) ?: ""
            val actions = item.notification.actions.orEmpty().joinToString(", ") { if (it.remoteInputs.isNullOrEmpty()) "${it.title}" else "${it.title} (takes text)" }
            "key: ${item.key}\napp: ${item.packageName}\n${extras.getCharSequence(Notification.EXTRA_TITLE) ?: ""}: $text" +
                if (actions.isEmpty()) "" else "\nactions: $actions"
        }
    }

    fun act(key: String, action: String, text: String?): String {
        val item = find(key)
        when (action) {
            "open" -> (item.notification.contentIntent ?: throw ToolError("This notification opens nothing.")).send()
            "dismiss" -> { if (!item.isClearable) throw ToolError("This notification can't be dismissed."); cancelNotification(key) }
            else -> {
                val button = item.notification.actions.orEmpty().firstOrNull { it.title.toString().equals(action, true) }
                    ?: throw ToolError("No action \"$action\" on this notification.")
                val inputs = button.remoteInputs
                if (inputs.isNullOrEmpty()) button.actionIntent.send()
                else {
                    val reply = text ?: throw ToolError("\"$action\" needs text.")
                    val fill = Intent()
                    RemoteInput.addResultsToIntent(inputs, fill, Bundle().apply { inputs.forEach { putCharSequence(it.resultKey, reply) } })
                    button.actionIntent.send(this, 0, fill)
                }
            }
        }
        return "Done."
    }

    companion object {
        @Volatile var instance: NotificationService? = null; private set
        fun need() = instance ?: throw ToolError("Baymac can't read notifications yet. The owner needs to allow Notifications in Baymac's settings.")
    }
}
