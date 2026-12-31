package io.github.rabeehta.baymac

import android.accessibilityservice.AccessibilityService
import android.app.KeyguardManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.PowerManager
import android.util.Base64
import android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/** Everything an agent can do. Tools that touch the screen run one at a time. */
class Tools(private val context: Context, private val settings: Settings) {
    private class Tool(val name: String, val description: String, val schema: JSONObject, val screen: Boolean,
                       val readOnly: Boolean, val run: (JSONObject) -> JSONArray)

    private val turn = ReentrantLock(true)
    private val tools = LinkedHashMap<String, Tool>()

    fun has(name: String) = name in tools && (name != "run_shell" || settings.allowShell)

    fun definitions() = JSONArray(tools.values.filter { has(it.name) }.map {
        JSONObject().put("name", it.name).put("description", it.description).put("inputSchema", it.schema)
            .put("annotations", JSONObject().put("readOnlyHint", it.readOnly))
    })

    fun call(name: String, arguments: JSONObject): JSONObject = try {
        JSONObject().put("content", run(name, arguments)).put("isError", false)
    } catch (error: Exception) {
        val text = if (error is ToolError) error.message else "$name failed: ${error.message ?: error.javaClass.simpleName}"
        JSONObject().put("content", text(text.orEmpty())).put("isError", true)
    }

    private fun run(name: String, arguments: JSONObject): JSONArray {
        val tool = tools.getValue(name)
        return if (tool.screen) turn.withLock { tool.run(arguments) } else tool.run(arguments)
    }

    private fun text(value: String) = JSONArray().put(JSONObject().put("type", "text").put("text", value))
    private fun image(data: String, type: String = "image/jpeg") = JSONObject().put("type", "image").put("data", data).put("mimeType", type)

    // Defining tools: "name:type! description" per parameter, ! when it's required.

    private fun add(name: String, description: String, vararg params: String, screen: Boolean = true, readOnly: Boolean = false,
                    run: (JSONObject) -> JSONArray) {
        val properties = JSONObject()
        val required = JSONArray()
        for (param in params) {
            val key = param.substringBefore(':')
            val type = param.substringAfter(':').substringBefore(' ')
            val about = param.substringAfter(' ')
            properties.put(key, when (type.trimEnd('!')) {
                "point" -> JSONObject().put("type", "array").put("items", JSONObject().put("type", "number"))
                "points" -> JSONObject().put("type", "array").put("items", JSONObject().put("type", "array")
                    .put("items", JSONObject().put("type", "array").put("items", JSONObject().put("type", "number"))))
                "steps" -> JSONObject().put("type", "array").put("items", JSONObject().put("type", "object"))
                "object" -> JSONObject().put("type", "object")
                else -> JSONObject().put("type", type.trimEnd('!'))
            }.put("description", about))
            if (type.endsWith("!")) required.put(key)
        }
        val schema = JSONObject().put("type", "object").put("properties", properties)
        if (required.length() > 0) schema.put("required", required)
        tools[name] = Tool(name, description, schema, screen, readOnly, run)
    }

    private fun JSONObject.need(key: String) = optString(key).ifEmpty { throw ToolError("Pass $key.") }
    private fun JSONObject.point(key: String): Pair<Float, Float>? {
        val array = optJSONArray(key) ?: return null
        if (array.length() != 2) throw ToolError("$key must be [x, y].")
        return array.getDouble(0).toFloat() to array.getDouble(1).toFloat()
    }

    private val phone get() = PhoneService.need()

    /** Acts, waits for the screen to settle, then says what changed. */
    private fun acting(arguments: JSONObject, action: () -> Unit): JSONArray {
        val phone = phone
        if (arguments.optString("then") == "nothing") { action(); return text("Done.") }
        val before = phone.look()
        action()
        phone.settle()
        var after = phone.look()
        // Between two apps there's a moment with neither on screen.
        for (attempt in 1..8) {
            if (!after.header.startsWith("app: none")) break
            Thread.sleep(250)
            phone.settle()
            after = phone.look()
        }
        val was = before.elements.map { it.kind + it.label + it.flags }.toHashSet()
        val now = after.elements.map { it.kind + it.label + it.flags }.toHashSet()
        val fresh = after.elements.filter { it.label.isNotEmpty() && it.kind + it.label + it.flags !in was }
        val gone = before.elements.filter { it.label.isNotEmpty() && it.kind + it.label + it.flags !in now }
        val out = StringBuilder("Done. ${after.header}")
        if (fresh.isEmpty() && gone.isEmpty()) out.append("\nNothing visible changed.")
        if (fresh.isNotEmpty()) out.append("\nAppeared or changed:\n").append(fresh.take(50).joinToString("\n") { it.row })
        if (fresh.size > 50) out.append("\n…and ${fresh.size - 50} more. Call get_ui_state for all.")
        if (gone.isNotEmpty()) out.append("\nWent away: ").append(gone.take(12).joinToString("; ") { it.label.take(40) }).append(if (gone.size > 12) "; …" else "")
        return text(out.toString()).also { if (arguments.optString("then") == "screenshot") it.put(image(phone.screenshot())) }
    }

    private fun matching(query: String, elements: List<Element>): List<Element> {
        val exact = elements.filter { it.label.equals(query, true) }
        return exact.ifEmpty { elements.filter { it.label.contains(query, true) } }
    }

    private fun byName(name: String): Element {
        val all = matching(name, phone.look().elements)
        val usable = all.filter { "click" in it.flags || "edit" in it.flags || it.flags == "on" || it.flags == "off" }.ifEmpty { all }
        if (usable.isEmpty()) throw ToolError("Nothing on screen is called \"$name\". Call get_ui_state, or scroll first.")
        if (usable.size > 1) throw ToolError("${usable.size} things match \"$name\", so nothing was clicked. Use a node_id:\n" + usable.take(15).joinToString("\n") { it.row })
        return usable[0]
    }

    private fun file(path: String): File {
        if (!Environment.isExternalStorageManager()) throw ToolError("Baymac can't use files yet. The owner needs to allow Files in Baymac's settings.")
        val root = Environment.getExternalStorageDirectory()
        val file = (if (path.startsWith("/")) File(path) else File(root, path)).canonicalFile
        if (!file.path.startsWith(root.canonicalPath)) throw ToolError("Files live under ${root.path}.")
        return file
    }

    private fun launch(intent: Intent) {
        // Android lets a connected accessibility service open apps from the background.
        val from: Context = PhoneService.instance ?: context
        try { from.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
        catch (_: android.content.ActivityNotFoundException) { throw ToolError("No app on this phone can open that.") }
        catch (_: SecurityException) { throw ToolError("Android doesn't let Baymac open that directly.") }
    }

    private fun apps() = context.packageManager.queryIntentActivities(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0)
        .map { it.loadLabel(context.packageManager).toString() to it.activityInfo.packageName }.distinct().sortedBy { it.first.lowercase() }

    private val then = "then:string What to return after: changes (default), screenshot, or nothing (returns at once)."

    init {
        // See
        add("get_ui_state", "See the screen as a list: id, kind, label, bounds, flags. The main way to look.",
            "include_screenshot:boolean Add a picture with the ids drawn on it.", readOnly = true) { args ->
            val state = phone.look()
            text(state.header + "\nid\tkind\tlabel\tbounds\tflags\n" + state.elements.joinToString("\n") { it.row })
                .also { if (args.optBoolean("include_screenshot")) it.put(image(phone.screenshot(state.elements))) }
        }
        add("find_elements", "Find things on screen by text.", "query:string! Text to look for, case ignored.", readOnly = true) { args ->
            val found = matching(args.need("query"), phone.look().elements)
            text(if (found.isEmpty()) "Nothing matches. It may be off screen: scroll and try again." else found.take(60).joinToString("\n") { it.row })
        }
        add("screenshot", "Take a picture of the screen.", readOnly = true) { JSONArray().put(image(phone.screenshot())) }
        add("wait_for", "Wait until text appears, text goes away, or the screen stops changing.",
            "text:string Text to wait for.", "gone:string Text to wait to disappear.", "timeout:number Seconds, up to 25. Default 10.", readOnly = true, screen = false) { args ->
            val wanted = args.optString("text")
            val gone = args.optString("gone")
            val end = System.currentTimeMillis() + (args.optDouble("timeout", 10.0).coerceIn(0.5, 25.0) * 1000).toLong()
            if (wanted.isEmpty() && gone.isEmpty()) { phone.settle(700, end - System.currentTimeMillis()); return@add text("The screen has settled.") }
            while (true) {
                val elements = phone.look().elements
                val hit = if (wanted.isEmpty()) emptyList() else matching(wanted, elements)
                if ((wanted.isEmpty() || hit.isNotEmpty()) && (gone.isEmpty() || matching(gone, elements).isEmpty())) {
                    return@add text("It happened.\n" + hit.take(10).joinToString("\n") { it.row })
                }
                if (System.currentTimeMillis() > end) throw ToolError("Timed out. It hasn't happened yet.")
                Thread.sleep(250)
            }
            @Suppress("UNREACHABLE_CODE") text("")
        }

        // Act
        add("click", "Tap something by name, node_id or coordinate.", "name:string The label on it.", "node_id:string An id such as n12.",
            "coordinate:point [x, y] in screenshot pixels.", "long:boolean Press and hold.", "double:boolean Double tap.", then) { args ->
            val point = args.point("coordinate")
            val long = args.optBoolean("long")
            val double = args.optBoolean("double")
            val node = when {
                args.has("node_id") -> phone.element(args.need("node_id"))
                args.has("name") -> byName(args.need("name")).node
                point != null -> null
                else -> throw ToolError("Pass name, node_id or coordinate.")
            }
            acting(args) {
                if (node != null && !double) phone.press(node, long)
                else {
                    val spot = point ?: android.graphics.Rect().also { node!!.getBoundsInScreen(it) }.let { it.exactCenterX() * phone.scale to it.exactCenterY() * phone.scale }
                    phone.tap(spot.first, spot.second, if (long) 700 else 60, if (double) 2 else 1)
                }
            }
        }
        add("type_text", "Type into a text field, at the cursor.", "text:string! What to type.", "node_id:string The field. Default: the focused one.",
            "replace:boolean Replace what's there.", "enter:boolean Press enter or search after.", then) { args ->
            val field = if (args.has("node_id")) phone.element(args.need("node_id")) else null
            acting(args) { phone.type(field, args.optString("text"), args.optBoolean("replace")); if (args.optBoolean("enter")) phone.enter() }
        }
        add("press_key", "Press a system key: back, home, recents, enter, notifications, quick_settings, lock, power_menu, split_screen or dismiss_shade.",
            "key:string! The key.", then) { args ->
            val key = args.need("key").lowercase()
            val action = when (key) {
                "back" -> AccessibilityService.GLOBAL_ACTION_BACK
                "home" -> AccessibilityService.GLOBAL_ACTION_HOME
                "recents" -> AccessibilityService.GLOBAL_ACTION_RECENTS
                "notifications" -> AccessibilityService.GLOBAL_ACTION_NOTIFICATIONS
                "quick_settings" -> AccessibilityService.GLOBAL_ACTION_QUICK_SETTINGS
                "lock" -> AccessibilityService.GLOBAL_ACTION_LOCK_SCREEN
                "power_menu" -> AccessibilityService.GLOBAL_ACTION_POWER_DIALOG
                "split_screen" -> AccessibilityService.GLOBAL_ACTION_TOGGLE_SPLIT_SCREEN
                "dismiss_shade" -> if (Build.VERSION.SDK_INT >= 31) AccessibilityService.GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE else AccessibilityService.GLOBAL_ACTION_BACK
                "enter" -> -1
                else -> throw ToolError("Unknown key \"$key\".")
            }
            acting(args) { if (action == -1) phone.enter() else if (!phone.performGlobalAction(action)) throw ToolError("Android refused $key.") }
        }
        add("scroll", "Scroll the page or one list.", "direction:string! Where to look next: down, up, left or right.", "node_id:string A list with the scroll flag. Default: the whole screen.",
            "amount:number Part of the area to move, 0.1 to 0.9. Default 0.6.", then) { args ->
            val area = if (args.has("node_id")) android.graphics.Rect().also { phone.element(args.need("node_id")).getBoundsInScreen(it) }
                .let { floatArrayOf(it.left * phone.scale, it.top * phone.scale, it.right * phone.scale, it.bottom * phone.scale) }
            else context.resources.displayMetrics.let { floatArrayOf(0f, it.heightPixels * .1f * phone.scale, it.widthPixels * phone.scale, it.heightPixels * .9f * phone.scale) }
            val x = (area[0] + area[2]) / 2
            val y = (area[1] + area[3]) / 2
            val half = args.optDouble("amount", .6).coerceIn(.1, .9).toFloat() / 2
            val dx = (area[2] - area[0]) * half
            val dy = (area[3] - area[1]) * half
            val path = when (args.need("direction").lowercase()) {
                "down" -> listOf(x to y + dy, x to y - dy)
                "up" -> listOf(x to y - dy, x to y + dy)
                "right" -> listOf(x + dx to y, x - dx to y)
                "left" -> listOf(x - dx to y, x + dx to y)
                else -> throw ToolError("direction is down, up, left or right.")
            }
            acting(args) { phone.gesture(listOf(path), 350) }
        }
        add("drag", "Swipe or drag from one point to another.", "from:point! [x, y]", "to:point! [x, y]", "duration:integer Milliseconds. Default 300. Use 1000 or more to drag slowly.", then) { args ->
            val from = args.point("from") ?: throw ToolError("Pass from.")
            val to = args.point("to") ?: throw ToolError("Pass to.")
            acting(args) { phone.gesture(listOf(listOf(from, to)), args.optLong("duration", 300)) }
        }
        add("gesture", "Draw any gesture with one or more fingers at once: pinch, rotate, signature, pattern.",
            "fingers:points! One path per finger, each a list of [x, y] points.", "duration:integer Milliseconds. Default 500.", then) { args ->
            val fingers = args.optJSONArray("fingers") ?: throw ToolError("Pass fingers.")
            val paths = (0 until fingers.length()).map { f -> fingers.getJSONArray(f).let { path -> (0 until path.length()).map { p -> path.getJSONArray(p).let { it.getDouble(0).toFloat() to it.getDouble(1).toFloat() } } } }
            if (paths.isEmpty() || paths.any { it.isEmpty() } || paths.size > 10) throw ToolError("Pass 1 to 10 paths, each with at least one point.")
            acting(args) { phone.gesture(paths, args.optLong("duration", 500)) }
        }
        add("perform_action", "Use an element's own actions, such as expand, dismiss or an app's custom ones. Without action, lists them.",
            "node_id:string! The element.", "action:string The action's name.", then) { args ->
            val node = phone.element(args.need("node_id"))
            fun name(action: AccessibilityAction) = action.label?.toString() ?: action.toString().substringAfter("ACTION_").substringBefore(' ').lowercase()
            if (!args.has("action")) return@add text(node.actionList.joinToString("\n") { name(it) })
            val action = node.actionList.firstOrNull { name(it).equals(args.need("action"), true) } ?: throw ToolError("It can do: " + node.actionList.joinToString { name(it) })
            acting(args) { if (!node.performAction(action.id)) throw ToolError("The app refused that action.") }
        }
        add("wake_screen", "Turn the screen on, and swipe away a lock screen that has no PIN.") {
            @Suppress("DEPRECATION")
            context.getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP, "baymac:wake").acquire(10_000)
            Thread.sleep(600)
            val guard = context.getSystemService(KeyguardManager::class.java)
            if (guard.isDeviceLocked) throw ToolError("The screen is on, but the phone needs its PIN. The owner has to unlock it.")
            if (guard.isKeyguardLocked) {
                val size = context.resources.displayMetrics
                val x = size.widthPixels * phone.scale / 2
                phone.gesture(listOf(listOf(x to size.heightPixels * phone.scale * .8f, x to size.heightPixels * phone.scale * .2f)), 200)
                phone.settle()
            }
            text("The screen is on. " + phone.look().header)
        }

        // Apps
        add("list_apps", "List the apps on this phone.", screen = false, readOnly = true) { text(apps().joinToString("\n") { "${it.first}\t${it.second}" }) }
        add("open_app", "Open an app by name or package.", "app:string! Such as WhatsApp or com.whatsapp.", then) { args ->
            val wanted = args.need("app")
            val apps = apps()
            val app = apps.firstOrNull { it.second == wanted } ?: apps.firstOrNull { it.first.equals(wanted, true) }
                ?: apps.filter { it.first.contains(wanted, true) }.let { if (it.size > 1) throw ToolError("Several match: " + it.joinToString { a -> "${a.first} (${a.second})" }) else it.firstOrNull() }
                ?: throw ToolError("There's no app called \"$wanted\". Call list_apps.")
            val intent = context.packageManager.getLaunchIntentForPackage(app.second) ?: throw ToolError("${app.first} can't be opened.")
            acting(args) { launch(intent) }
        }
        add("open_url", "Open a web page or an app link.", "url:string! Such as https://… or geo:, tel:, mailto:.", then) { args ->
            acting(args) { launch(Intent(Intent.ACTION_VIEW, Uri.parse(args.need("url")))) }
        }
        add("send_intent", "Open an Android screen directly, such as android.settings.WIFI_SETTINGS.", "action:string! The intent action.",
            "data:string A URI.", "package:string Limit to one app.", "type:string A MIME type.", "extras:object Text, number or true/false extras.", then) { args ->
            val intent = Intent(args.need("action"))
            val data = args.optString("data").ifEmpty { null }?.let(Uri::parse)
            intent.setDataAndType(data, args.optString("type").ifEmpty { null })
            if (args.has("package")) intent.setPackage(args.need("package"))
            args.optJSONObject("extras")?.let { extras ->
                for (key in extras.keys()) when (val value = extras.get(key)) {
                    is Boolean -> intent.putExtra(key, value)
                    is Int -> intent.putExtra(key, value)
                    is Long -> intent.putExtra(key, value)
                    is Double -> intent.putExtra(key, value)
                    else -> intent.putExtra(key, value.toString())
                }
            }
            acting(args) { launch(intent) }
        }

        // Notifications and clipboard
        add("list_notifications", "Read the phone's notifications.", screen = false, readOnly = true) { text(NotificationService.need().list()) }
        add("act_on_notification", "Open, dismiss, press a button on, or reply to a notification.", "key:string! From list_notifications.",
            "action:string! open, dismiss, or the button's name.", "text:string The reply, for a button that takes text.", screen = false) { args ->
            text(NotificationService.need().act(args.need("key"), args.need("action"), args.optString("text").ifEmpty { null }))
        }
        add("read_clipboard", "Read the clipboard.", readOnly = true) { text(phone.readClipboard().ifEmpty { "The clipboard is empty." }) }
        add("write_clipboard", "Put text on the clipboard.", "text:string! The text.", screen = false) { args ->
            context.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Baymac", args.optString("text")))
            text("Copied.")
        }

        // Files and system
        add("list_files", "List a folder in the phone's storage.", "path:string Such as Download or DCIM/Camera. Default: the top folder.", screen = false, readOnly = true) { args ->
            val folder = file(args.optString("path"))
            val files = folder.listFiles() ?: throw ToolError("${folder.path} isn't a folder Baymac can read.")
            text(files.sortedByDescending { it.lastModified() }.take(200).joinToString("\n") { "${if (it.isDirectory) "folder" else "${it.length()} bytes"}\t${it.path}" }.ifEmpty { "Empty." })
        }
        add("read_file", "Read a text file or see a picture.", "path:string! The file.", screen = false, readOnly = true) { args ->
            val file = file(args.need("path"))
            if (!file.isFile) throw ToolError("There's no file at ${file.path}.")
            val type = mapOf("jpg" to "image/jpeg", "jpeg" to "image/jpeg", "png" to "image/png", "webp" to "image/webp", "gif" to "image/gif")[file.extension.lowercase()]
            if (file.length() > (if (type == null) 1_000_000 else 5_000_000)) throw ToolError("That file is too big to send (${file.length()} bytes).")
            if (type != null) JSONArray().put(image(Base64.encodeToString(file.readBytes(), Base64.NO_WRAP), type)) else text(file.readText())
        }
        add("write_file", "Write a file. Fails if it exists, unless overwrite is true.", "path:string! The file.", "text:string Its text.", "base64:string Its bytes, instead of text.",
            "overwrite:boolean Replace an existing file.", screen = false) { args ->
            val file = file(args.need("path"))
            if (file.exists() && !args.optBoolean("overwrite")) throw ToolError("${file.path} already exists.")
            file.parentFile?.mkdirs()
            file.writeBytes(if (args.has("base64")) Base64.decode(args.optString("base64"), Base64.DEFAULT) else args.optString("text").toByteArray())
            text("Wrote ${file.length()} bytes to ${file.path}.")
        }
        add("delete_file", "Delete one file. It can't be undone.", "path:string! The file.", screen = false) { args ->
            val file = file(args.need("path"))
            if (!file.isFile) throw ToolError("There's no file at ${file.path}.")
            if (!file.delete()) throw ToolError("Android wouldn't delete it.")
            text("Deleted ${file.path}.")
        }
        add("phone_status", "Battery, screen and lock state, model and Android version.", screen = false, readOnly = true) {
            val battery = context.getSystemService(BatteryManager::class.java)
            val guard = context.getSystemService(KeyguardManager::class.java)
            text("model: ${Build.MANUFACTURER} ${Build.MODEL}, Android ${Build.VERSION.RELEASE}\n" +
                "battery: ${battery.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)}%${if (battery.isCharging) ", charging" else ""}\n" +
                "screen: ${if (context.getSystemService(PowerManager::class.java).isInteractive) "on" else "off"}, ${if (guard.isDeviceLocked) "locked with a PIN" else if (guard.isKeyguardLocked) "on the lock screen" else "unlocked"}")
        }
        add("run_shell", "Run a shell command as the Baymac app (not root).", "command:string! The command.", "timeout:integer Seconds, up to 60. Default 20.", screen = false) { args ->
            val output = File.createTempFile("shell", ".txt", context.cacheDir)
            try {
                val process = ProcessBuilder("/system/bin/sh", "-c", args.need("command")).redirectErrorStream(true).redirectOutput(output).start()
                val finished = process.waitFor(args.optLong("timeout", 20).coerceIn(1, 60), TimeUnit.SECONDS)
                if (!finished) process.destroyForcibly()
                val shown = output.inputStream().use { String(it.readNBytes(60_000)) }
                text(shown + if (finished) "\n(exit ${process.exitValue()})" else "\n(stopped: it ran too long)")
            } finally { output.delete() }
        }
        add("batch", "Run several tools in order. Stops at the first error.", "steps:steps! Each is {\"tool\": \"click\", \"arguments\": {…}}.") { args ->
            val steps = args.optJSONArray("steps") ?: throw ToolError("Pass steps.")
            val out = JSONArray()
            for (index in 0 until steps.length()) {
                val step = steps.getJSONObject(index)
                val name = step.optString("tool")
                if (!has(name) || name == "batch") throw ToolError("Step ${index + 1}: unknown tool \"$name\".")
                val result = call(name, step.optJSONObject("arguments") ?: JSONObject())
                out.put(JSONObject().put("type", "text").put("text", "Step ${index + 1}, $name:"))
                result.getJSONArray("content").let { content -> for (i in 0 until content.length()) out.put(content.get(i)) }
                if (result.getBoolean("isError")) { out.put(JSONObject().put("type", "text").put("text", "Stopped here.")); break }
            }
            out
        }
    }
}
