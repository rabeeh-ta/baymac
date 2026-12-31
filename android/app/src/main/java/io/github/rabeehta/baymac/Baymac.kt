package io.github.rabeehta.baymac

import android.content.Context
import android.content.SharedPreferences
import android.os.Handler
import android.os.Looper
import android.util.Base64
import java.security.SecureRandom
import java.util.concurrent.CopyOnWriteArraySet

/** The same port Baymac for Mac uses. */
const val DEFAULT_PORT = 47823

/** A problem to tell the agent about, in words it can act on. */
class ToolError(message: String) : Exception(message)

class Settings(context: Context) {
    private val prefs: SharedPreferences = context.getSharedPreferences("baymac", Context.MODE_PRIVATE)

    val token: String
        get() = prefs.getString("token", null) ?: newToken()

    fun newToken(): String {
        val bytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
        val token = Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
        prefs.edit().putString("token", token).commit()
        return token
    }

    /** Where the MCP server listens. An existing Cloudflare route may already point at another port. */
    var port: Int
        get() = prefs.getInt("port", DEFAULT_PORT)
        set(value) = prefs.edit().putInt("port", value).apply()

    /**
     * Moves an existing setup in, so its address and tokens keep working: a setup.json placed in this
     * app's external files folder over USB. Only a fresh install takes it, and the file is deleted.
     */
    fun importOnce(context: Context) {
        val file = java.io.File(context.getExternalFilesDir(null) ?: return, "setup.json")
        if (!file.exists()) return
        try {
            if (prefs.contains("token")) return
            val setup = org.json.JSONObject(file.readText())
            prefs.edit().apply {
                setup.optString("token").let { if (it.length >= 16) putString("token", it) }
                setup.optInt("port").let { if (it in 1024..65535) putInt("port", it) }
                putString("tunnelToken", setup.optString("tunnelToken"))
                putString("hostname", cleanHostname(setup.optString("hostname")))
                putBoolean("customTunnel", setup.has("tunnelToken"))
            }.commit()
        } catch (_: Exception) {
            // Not a setup file Baymac understands. Start fresh.
        } finally {
            file.delete()
        }
    }

    var enabled by flag("enabled", false)
    var customTunnel by flag("customTunnel", false)
    var allowShell by flag("allowShell", false)
    var tunnelToken by text("tunnelToken")
    var hostname by text("hostname")

    private fun flag(key: String, default: Boolean) = object : kotlin.properties.ReadWriteProperty<Any?, Boolean> {
        override fun getValue(thisRef: Any?, property: kotlin.reflect.KProperty<*>) = prefs.getBoolean(key, default)
        override fun setValue(thisRef: Any?, property: kotlin.reflect.KProperty<*>, value: Boolean) =
            prefs.edit().putBoolean(key, value).apply()
    }

    private fun text(key: String) = object : kotlin.properties.ReadWriteProperty<Any?, String> {
        override fun getValue(thisRef: Any?, property: kotlin.reflect.KProperty<*>) = prefs.getString(key, "")!!
        override fun setValue(thisRef: Any?, property: kotlin.reflect.KProperty<*>, value: String) =
            prefs.edit().putString(key, value).apply()
    }

    companion object {
        /** People paste the whole install command from the Cloudflare dashboard; keep only the token. */
        fun cleanTunnelToken(text: String): String {
            val parts = text.trim().split(Regex("\\s+"))
            val flag = parts.indexOf("--token")
            if (flag >= 0 && flag + 1 < parts.size) return parts[flag + 1]
            return parts.lastOrNull { it.length > 40 } ?: text.trim()
        }

        fun cleanHostname(text: String) =
            text.trim().replace(Regex("^https?://", RegexOption.IGNORE_CASE), "").substringBefore("/")
    }
}

/** What the app is doing right now. The screen and the notification both watch it. */
object Live {
    enum class Link { OFF, STARTING, ONLINE, FAILED }

    @Volatile var link = Link.OFF; private set
    @Volatile var url = ""; private set
    @Volatile var problem = ""; private set
    @Volatile var since = 0L; private set
    @Volatile var lastAction = ""; private set
    @Volatile var lastActionAt = 0L; private set

    private val main = Handler(Looper.getMainLooper())
    private val watchers = CopyOnWriteArraySet<() -> Unit>()

    fun watch(watcher: () -> Unit) { watchers += watcher }
    fun unwatch(watcher: () -> Unit) { watchers -= watcher }
    fun changed() { main.post { watchers.forEach { it() } } }

    fun link(state: Link, url: String = "", problem: String = "") {
        if (state == Link.ONLINE && link != Link.ONLINE) since = System.currentTimeMillis()
        link = state
        this.url = url
        this.problem = problem
        changed()
    }

    fun acted(client: String, tool: String) {
        lastAction = "$client · ${tool.replace('_', ' ')}"
        lastActionAt = System.currentTimeMillis()
        changed()
    }
}
