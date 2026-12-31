package io.github.rabeehta.baymac

import android.content.Context
import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors

/** One thing an agent did. [detail] never holds typed text, only its length. */
class Entry(val time: Long, val agent: String, val tool: String, val detail: String, val ok: Boolean)

/** An agent heard from lately. HTTP keeps no lasting connection, so "connected" means in the last two minutes. */
class Agent(val key: String, var name: String, var lastSeen: Long, var actions: Int)

/** Who used this phone and what they did, kept on the phone only. */
object History {
    private const val KEEP = 500
    private val entries = ArrayDeque<Entry>()
    private val agents = LinkedHashMap<String, Agent>()
    private val writer = Executors.newSingleThreadExecutor()
    private var file: File? = null
    private var lastRefusal = 0L

    @Synchronized fun open(context: Context) {
        if (file != null) return
        file = File(context.filesDir, "history.jsonl").also { file ->
            if (file.exists()) file.readLines().takeLast(KEEP).forEach { line ->
                try { JSONObject(line).run { entries.addLast(Entry(getLong("t"), getString("a"), getString("n"), getString("d"), getBoolean("ok"))) } }
                catch (_: org.json.JSONException) { /* A line cut short when the phone turned off. */ }
            }
        }
    }

    @Synchronized fun seen(key: String, name: String?, fallback: String): Agent {
        val now = System.currentTimeMillis()
        agents.values.removeAll { now - it.lastSeen > 3_600_000 }
        return agents.getOrPut(key) { Agent(key, name ?: fallback, now, 0) }.also { if (name != null) it.name = name; it.lastSeen = now }
    }

    @Synchronized fun connected(): List<Agent> =
        agents.values.filter { System.currentTimeMillis() - it.lastSeen < 120_000 }.sortedByDescending { it.lastSeen }

    @Synchronized fun recent(count: Int): List<Entry> = entries.takeLast(count).reversed()

    @Synchronized fun add(entry: Entry) {
        entries.addLast(entry)
        val trim = entries.size > KEEP + 100
        if (trim) while (entries.size > KEEP) entries.removeFirst()
        val target = file ?: return
        val all = if (trim) entries.toList() else null
        writer.execute { if (all != null) target.writeText(all.joinToString("") { line(it) }) else target.appendText(line(entry)) }
    }

    /** Someone had the address but not the token. At most one line a minute. */
    fun refused(from: String) {
        synchronized(this) {
            val now = System.currentTimeMillis()
            if (now - lastRefusal < 60_000) return
            lastRefusal = now
        }
        add(Entry(System.currentTimeMillis(), from, "turned away", "wrong or missing token", false))
        Live.changed()
    }

    @Synchronized fun clear() {
        entries.clear()
        file?.let { target -> writer.execute { target.delete() } }
    }

    private fun line(entry: Entry) = JSONObject().put("t", entry.time).put("a", entry.agent).put("n", entry.tool)
        .put("d", entry.detail).put("ok", entry.ok).toString() + "\n"

    fun friendly(name: String): String = when (name.lowercase()) {
        "claude-code" -> "Claude Code"
        "claude-ai", "claude-user", "claudeai" -> "Claude"
        "codex-mcp-client", "codex_cli_rs", "codex" -> "Codex"
        "openai-mcp", "chatgpt" -> "ChatGPT"
        "cursor-vscode", "cursor" -> "Cursor"
        else -> name.replace(Regex("[\\p{Cntrl}]"), "").take(32).ifEmpty { "Agent" }
    }

    /** What a call was about, short enough for one line. */
    fun describe(arguments: JSONObject): String {
        val parts = ArrayList<String>()
        for (key in listOf("name", "node_id", "app", "url", "key", "direction", "query", "action", "path")) {
            val value = arguments.optString(key).ifEmpty { null } ?: continue
            parts += when (key) {
                "node_id" -> PhoneService.instance?.labelOf(value)?.ifEmpty { null } ?: value
                "url" -> value.substringBefore('?')
                else -> value
            }.take(48)
        }
        arguments.optJSONArray("coordinate")?.let { parts += "at ${it.join(", ")}" }
        if (arguments.has("text")) parts += "${arguments.optString("text").length} characters"
        if (arguments.has("command")) parts += "a command"
        arguments.optJSONArray("steps")?.let { steps -> parts += (0 until steps.length()).joinToString(", ") { steps.optJSONObject(it)?.optString("tool").orEmpty().replace('_', ' ') }.take(90) }
        return parts.joinToString(" · ")
    }
}
