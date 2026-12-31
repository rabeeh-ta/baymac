package io.github.rabeehta.baymac

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.ClipboardManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import android.view.Display
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import java.io.ByteArrayOutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/** One thing on the screen. [bounds] is in the pixels agents see (see [PhoneService.scale]). */
class Element(val id: String, val node: AccessibilityNodeInfo, val label: String, val kind: String,
              val flags: String, val bounds: Rect) {
    val row get() = "$id\t$kind\t$label\t${bounds.left},${bounds.top},${bounds.right},${bounds.bottom}\t$flags"
}

class ScreenState(val header: String, val elements: List<Element>)

/** Baymac's eyes and hands: reads every window and acts on it, through Android's accessibility API. */
class PhoneService : AccessibilityService() {
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var lastChange = 0L
    private val ids = object : LinkedHashMap<AccessibilityNodeInfo, String>(512, .75f, true) {
        override fun removeEldestEntry(eldest: Map.Entry<AccessibilityNodeInfo, String>) = size > 4000
    }
    private val labels = object : LinkedHashMap<String, String>() {
        override fun removeEldestEntry(eldest: Map.Entry<String, String>) = size > 4000
    }
    private var nextId = 1

    fun labelOf(id: String): String? = synchronized(ids) { labels[id] }

    override fun onServiceConnected() { instance = this }
    override fun onInterrupt() = Unit
    override fun onAccessibilityEvent(event: AccessibilityEvent) { lastChange = SystemClock.uptimeMillis() }
    override fun onDestroy() { if (instance === this) instance = null }

    // Looking

    private val screen: Rect get() = getSystemService(WindowManager::class.java).maximumWindowMetrics.bounds

    /** Agents work in screenshot pixels: the screen, shrunk so its long side is at most 1280. */
    val scale: Float get() = screen.let { minOf(1f, 1280f / maxOf(it.width(), it.height())) }

    fun look(): ScreenState {
        val scale = scale
        val screen = screen
        val found = ArrayList<Element>()
        var front = ""
        for (window in windows.sortedByDescending { it.layer }) {
            val root = window.root ?: continue
            if (window.type == AccessibilityWindowInfo.TYPE_APPLICATION && front.isEmpty()) front = root.packageName?.toString().orEmpty()
            walk(root, screen, scale, found, 0)
        }
        val header = "app: ${front.ifEmpty { "none" }}  screen: ${(screen.width() * scale).toInt()}x${(screen.height() * scale).toInt()}"
        return ScreenState(header, found)
    }

    private fun walk(node: AccessibilityNodeInfo, screen: Rect, scale: Float, out: MutableList<Element>, depth: Int) {
        if (depth > 60 || out.size >= 600 || !node.isVisibleToUser) return
        val rect = Rect().also(node::getBoundsInScreen)
        if (!rect.intersect(screen) || rect.isEmpty) return
        val acts = node.isClickable || node.isLongClickable || node.isCheckable || node.isEditable
        val own = ownLabel(node)
        var merged = false
        if (acts || own.isNotEmpty() || node.isScrollable) {
            val label = own.ifEmpty { if (acts && !node.isScrollable) childLabels(node).also { merged = it.isNotEmpty() } else "" }
            val flags = buildList {
                if (node.isClickable) add("click")
                if (node.isLongClickable) add("long")
                if (node.isEditable) add("edit")
                if (node.isPassword) add("password")
                if (node.isScrollable) add("scroll")
                if (node.isCheckable) add(if (node.isChecked) "on" else "off")
                if (node.isSelected) add("selected")
                if (node.isFocused) add("focused")
                if (!node.isEnabled) add("disabled")
            }.joinToString(",")
            val bounds = Rect((rect.left * scale).toInt(), (rect.top * scale).toInt(), (rect.right * scale).toInt(), (rect.bottom * scale).toInt())
            val id = synchronized(ids) { ids.getOrPut(node) { "n${nextId++}" }.also { labels[it] = label } }
            out += Element(id, node, label, node.className?.toString()?.substringAfterLast('.') ?: "View", flags, bounds)
        }
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            // A button's label already holds its plain text children.
            if (merged && isPlainText(child)) continue
            walk(child, screen, scale, out, depth + 1)
        }
    }

    private fun isPlainText(node: AccessibilityNodeInfo) =
        node.childCount == 0 && !node.isClickable && !node.isLongClickable && !node.isCheckable && !node.isEditable && !node.isScrollable

    private fun ownLabel(node: AccessibilityNodeInfo): String {
        if (node.isPassword) return "(password)"
        val text = node.text?.toString().orEmpty()
        val description = node.contentDescription?.toString().orEmpty()
        val label = when {
            text.isEmpty() -> description.ifEmpty { node.hintText?.toString().orEmpty() }
            description.isEmpty() || description == text -> text
            else -> "$text ($description)"
        }
        return clean(label)
    }

    private fun childLabels(node: AccessibilityNodeInfo): String {
        val parts = LinkedHashSet<String>()
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            if (child.isVisibleToUser && isPlainText(child)) ownLabel(child).let { if (it.isNotEmpty()) parts += it }
        }
        return clean(parts.joinToString(" · "))
    }

    private fun clean(text: String) = text.replace(Regex("\\s+"), " ").trim().let { if (it.length > 160) it.take(159) + "…" else it }

    fun element(id: String): AccessibilityNodeInfo {
        val node = synchronized(ids) { ids.entries.firstOrNull { it.value == id }?.key }
            ?: throw ToolError("There's no element $id. Call get_ui_state for current ids.")
        if (!node.refresh()) throw ToolError("$id is no longer on the screen. Call get_ui_state to look again.")
        return node
    }

    /** Waits until nothing has changed for [quiet] ms. */
    fun settle(quiet: Long = 350, limit: Long = 4000) {
        val start = SystemClock.uptimeMillis()
        Thread.sleep(120)
        while (true) {
            val now = SystemClock.uptimeMillis()
            if (now - maxOf(lastChange, start) >= quiet || now - start >= limit) return
            Thread.sleep(40)
        }
    }

    fun screenshot(marks: List<Element> = emptyList()): String {
        var shot = capture()
        if (shot.second == ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT) { Thread.sleep(400); shot = capture() }
        val full = shot.first ?: throw ToolError("Android wouldn't take a screenshot (error ${shot.second}). The app may block screenshots; get_ui_state can still work.")
        val scale = scale
        val small = Bitmap.createScaledBitmap(full, (full.width * scale).toInt(), (full.height * scale).toInt(), true)
        val picture = if (marks.isEmpty()) small else small.copy(Bitmap.Config.ARGB_8888, true).also { mark(it, marks) }
        val out = ByteArrayOutputStream()
        picture.compress(Bitmap.CompressFormat.JPEG, 75, out)
        return Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
    }

    private fun capture(): Pair<Bitmap?, Int> {
        val result = AtomicReference<Pair<Bitmap?, Int>>(null to -1)
        val done = CountDownLatch(1)
        takeScreenshot(Display.DEFAULT_DISPLAY, { it.run() }, object : TakeScreenshotCallback {
            override fun onSuccess(shot: ScreenshotResult) {
                shot.hardwareBuffer.use { buffer ->
                    val hardware = Bitmap.wrapHardwareBuffer(buffer, shot.colorSpace)
                    result.set(hardware?.copy(Bitmap.Config.ARGB_8888, false) to 0)
                }
                done.countDown()
            }
            override fun onFailure(code: Int) { result.set(null to code); done.countDown() }
        })
        done.await(6, TimeUnit.SECONDS)
        return result.get()
    }

    private fun mark(picture: Bitmap, elements: List<Element>) {
        val canvas = Canvas(picture)
        val box = Paint().apply { style = Paint.Style.STROKE; strokeWidth = 1.5f; color = Color.rgb(20, 90, 255) }
        val tag = Paint().apply { color = Color.rgb(20, 90, 255) }
        val text = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE; textSize = 13f; isFakeBoldText = true }
        for (element in elements.filter { "click" in it.flags || "edit" in it.flags }) {
            canvas.drawRect(element.bounds, box)
            val x = element.bounds.left.toFloat()
            val y = element.bounds.top.toFloat()
            canvas.drawRect(x, y, x + text.measureText(element.id) + 6, y + 16, tag)
            canvas.drawText(element.id, x + 3, y + 13, text)
        }
    }

    // Acting

    fun press(node: AccessibilityNodeInfo, long: Boolean) {
        val action = if (long) AccessibilityNodeInfo.ACTION_LONG_CLICK else AccessibilityNodeInfo.ACTION_CLICK
        var target: AccessibilityNodeInfo? = node
        for (step in 0..4) {
            val current = target ?: break
            if ((if (long) current.isLongClickable else current.isClickable) && current.isEnabled) {
                if (current.performAction(action)) return
                break
            }
            target = current.parent
        }
        val rect = Rect().also(node::getBoundsInScreen)
        if (rect.isEmpty) throw ToolError("That element has no place on the screen. Scroll to it first.")
        stroke(listOf(rect.exactCenterX() to rect.exactCenterY()), if (long) 700 else 60)
    }

    fun tap(x: Float, y: Float, milliseconds: Long, times: Int = 1) {
        val point = listOf(x / scale to y / scale)
        repeat(times) { if (it > 0) Thread.sleep(80); stroke(point, milliseconds) }
    }

    /** Draws one path per finger, all at once. Points are in screenshot pixels. */
    fun gesture(fingers: List<List<Pair<Float, Float>>>, milliseconds: Long) {
        val scale = scale
        strokes(fingers.map { finger -> finger.map { it.first / scale to it.second / scale } }, milliseconds)
    }

    private fun stroke(points: List<Pair<Float, Float>>, milliseconds: Long) = strokes(listOf(points), milliseconds)

    private fun strokes(fingers: List<List<Pair<Float, Float>>>, milliseconds: Long) {
        val screen = screen
        val builder = GestureDescription.Builder()
        for (points in fingers) {
            val path = Path()
            points.forEachIndexed { index, (x, y) ->
                if (x < 0 || y < 0 || x > screen.width() || y > screen.height()) throw ToolError("A point is off the screen. Coordinates are pixels of the latest screenshot.")
                if (index == 0) path.moveTo(x, y) else path.lineTo(x, y)
            }
            builder.addStroke(GestureDescription.StrokeDescription(path, 0, milliseconds.coerceIn(1, 20_000)))
        }
        val done = CountDownLatch(1)
        var completed = false
        val sent = dispatchGesture(builder.build(), object : GestureResultCallback() {
            override fun onCompleted(gesture: GestureDescription) { completed = true; done.countDown() }
            override fun onCancelled(gesture: GestureDescription) { done.countDown() }
        }, main)
        if (!sent) throw ToolError("Android refused the gesture.")
        done.await(milliseconds + 3000, TimeUnit.MILLISECONDS)
        if (!completed) throw ToolError("The gesture was interrupted, perhaps by someone touching the screen. Look again and retry.")
    }

    fun type(target: AccessibilityNodeInfo?, text: String, replace: Boolean) {
        if (target != null && !target.isFocused) {
            if (!target.performAction(AccessibilityNodeInfo.ACTION_FOCUS)) press(target, false)
            Thread.sleep(150)
            target.refresh()
        }
        val field = target?.takeIf { it.isEditable } ?: focusedField()
            ?: throw ToolError("No text field is focused. Click one first, or pass node_id.")
        if (Build.VERSION.SDK_INT >= 33) {
            val keyboard = inputMethod?.currentInputConnection
            if (keyboard != null) {
                if (replace && !field.isShowingHintText) keyboard.setSelection(0, field.text?.length ?: 0)
                keyboard.commitText(text, 1, null)
                return
            }
        }
        val old = if (replace || field.isShowingHintText) "" else field.text?.toString().orEmpty()
        val from = field.textSelectionStart.let { if (it in 0..old.length) it else old.length }
        val to = field.textSelectionEnd.let { if (it in from..old.length) it else from }
        val value = old.substring(0, from) + text + old.substring(to)
        val set = Bundle().apply { putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, value) }
        if (!field.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, set)) throw ToolError("This field didn't accept the text.")
        val caret = Bundle().apply {
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, from + text.length)
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, from + text.length)
        }
        field.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, caret)
    }

    private fun focusedField(): AccessibilityNodeInfo? =
        look().elements.firstOrNull { it.node.isEditable && it.node.isFocused }?.node
            ?: findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.takeIf { it.isEditable }

    fun enter() {
        val field = focusedField() ?: throw ToolError("No text field is focused.")
        if (!field.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)) throw ToolError("This field has no enter action. Click its send or search button instead.")
    }

    /** Android shows the clipboard only to the app in focus, so take focus for a moment with a 1-pixel window. */
    fun readClipboard(): String {
        val result = AtomicReference("")
        val done = CountDownLatch(1)
        main.post {
            val manager = getSystemService(WindowManager::class.java)
            val view = object : View(this) {
                private var read = false
                override fun onWindowFocusChanged(focused: Boolean) {
                    if (!focused || read) return
                    read = true
                    val clip = getSystemService(ClipboardManager::class.java).primaryClip
                    if (clip != null && clip.itemCount > 0) result.set(clip.getItemAt(0).coerceToText(context).toString())
                    done.countDown()
                }
            }
            val layout = WindowManager.LayoutParams(1, 1, WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL, PixelFormat.TRANSLUCENT)
            manager.addView(view, layout)
            main.postDelayed({ manager.removeView(view); done.countDown() }, 700)
        }
        done.await(2, TimeUnit.SECONDS)
        return result.get()
    }

    companion object {
        @Volatile var instance: PhoneService? = null; private set
        fun need() = instance ?: throw ToolError("Baymac can't control this phone yet. The owner needs to turn on Baymac in Settings › Accessibility.")
    }
}
