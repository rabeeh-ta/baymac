package io.github.rabeehta.baymac

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.os.SystemClock
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin
import kotlin.random.Random

const val YELLOW = 0xFFFFD071.toInt()
const val INK = 0xFF0B0B0B.toInt()
const val ROOM = 0xFF1B1B1B.toInt()
const val TILE = 0xFF2A2A2A.toInt()

/** The phone's own accent colour, from its wallpaper (Android 12 and later). Baymac blue before that. */
class Accent(context: Context) {
    private val system = android.os.Build.VERSION.SDK_INT >= 31
    val main = if (system) context.getColor(android.R.color.system_accent1_200) else 0xFFAFC6FF.toInt()
    val dark = if (system) context.getColor(android.R.color.system_accent1_400) else 0xFF6E8FEA.toInt()
    /** Text on [main]. */
    val on = if (system) context.getColor(android.R.color.system_accent1_900) else 0xFF0A1B45.toInt()
}

/** A value that chases its target like a spring. */
private class Spring(var value: Float, private val stiffness: Float, private val damping: Float) {
    var target = value
    private var speed = 0f
    fun step(dt: Float) { speed += ((target - value) * stiffness - speed * damping) * dt; value += speed * dt }
    fun kick(by: Float) { speed += by }
    fun jump() { value = target; speed = 0f }
}

/** Baymac in his room: slumped asleep when off, up and waving when on. */
class FaceView(context: Context) : View(context) {
    private val accent = Accent(context)
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val line = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND }
    private val box = RectF()
    private val path = Path()
    private val moving = ValueAnimator.areAnimatorsEnabled()

    private val stand = Spring(0f, 90f, 9f)
    private val lookX = Spring(0f, 120f, 14f)
    private val lookY = Spring(0f, 120f, 14f)
    private val squash = Spring(0f, 260f, 10f)
    private val antenna = Spring(0f, 120f, 4.5f)
    private val poke = Spring(0f, 220f, 13f)
    private val raise = Spring(0f, 130f, 14f)
    private val top = Spring(0f, 120f, 19f)
    private val bottom = Spring(0f, 120f, 19f)
    private val springs = arrayOf(stand, lookX, lookY, squash, antenna, poke, raise, top, bottom)
    private var placed = false
    private var last = 0L
    private var clock = 0f
    private var nextBlink = 2f
    private var blinkAt = -1f
    private var nextGlance = 3f
    private var busyUntil = 0f
    private var waveUntil = 0f
    private var pokeSide = 1

    var awake = false
        set(value) {
            if (field == value) return
            field = value
            stand.target = if (value) 1f else 0f
            squash.kick(if (value) -7f else 3f)
            antenna.kick(if (value) 12f else -4f)
            if (value) waveUntil = clock + 2.6f else { lookX.target = 0f; lookY.target = 0f; waveUntil = 0f }
            if (!moving) stand.jump()
            invalidate()
        }

    /** The space between the headline and the buttons. */
    fun room(from: Float, to: Float) {
        top.target = from; bottom.target = to
        if (!placed || !moving) { top.jump(); bottom.jump(); placed = true }
        invalidate()
    }

    /** An agent just did something: look over and reach out. */
    fun glance() {
        busyUntil = clock + 1.4f
        pokeSide = if (Random.nextBoolean()) 1 else -1
        lookX.target = pokeSide * .9f; lookY.target = .3f
        poke.value = 1f; poke.target = 0f
        antenna.kick(7f)
        invalidate()
    }

    private val size get() = minOf(width * .7f, (bottom.value - top.value) / 1.36f)
    private fun floor() = bottom.value - size * .1f - (bottom.value - top.value - size * 1.36f).coerceAtLeast(0f) * .3f

    @android.annotation.SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(event: MotionEvent): Boolean {
        val x = event.x - width / 2f
        val y = event.y - (floor() - size * .7f)
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                if (hypot(x, y) > size * .75f) return false
                performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
                squash.kick(7f); antenna.kick(9f)
                if (awake) waveUntil = clock + 1.6f
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> { lookX.target = 0f; lookY.target = 0f; nextGlance = clock + 2f; invalidate(); return true }
        }
        if (awake) { busyUntil = clock + 1f; lookX.target = (x / size).coerceIn(-1f, 1f); lookY.target = (y / size).coerceIn(-1f, 1f) }
        invalidate()
        return true
    }

    private fun advance() {
        val now = SystemClock.uptimeMillis()
        val elapsed = if (last == 0L) .016f else ((now - last) / 1000f).coerceAtMost(.05f)
        last = now
        clock += elapsed
        repeat(4) { springs.forEach { it.step(elapsed / 4) } }
        if (!moving) return
        if (clock > nextBlink) { blinkAt = clock; nextBlink = clock + 1.8f + Random.nextFloat() * 3.4f }
        if (awake && clock > nextGlance && clock > busyUntil) {
            val rest = lookX.target != 0f
            lookX.target = if (rest) 0f else Random.nextFloat() * 1.8f - .9f
            lookY.target = if (rest) 0f else Random.nextFloat() * 1.1f - .7f
            nextGlance = clock + if (rest) 2f + Random.nextFloat() * 2.5f else 1.1f
        }
    }

    override fun onDraw(canvas: Canvas) {
        advance()
        val s = size
        if (s <= 0) return
        val on = stand.value.coerceIn(0f, 1f)
        val lift = stand.value
        val breath = if (moving) sin(clock * 2 * PI.toFloat() / if (awake) 2.8f else 4.8f) else 0f
        val floor = floor()
        drawRoom(canvas, floor)

        val skin = mix(0xFF565656.toInt(), accent.main, on)
        val shade = mix(0xFF424242.toInt(), accent.dark, on)
        val warm = mix(0xFF6E6E6E.toInt(), YELLOW, on)
        val middle = width / 2f
        val thick = s * .022f

        // A flat shadow on the floor.
        paint.color = 0xFF101010.toInt()
        box.set(middle - s * .5f, floor - s * .045f, middle + s * .5f, floor + s * .05f)
        canvas.drawOval(box, paint)

        canvas.save()
        canvas.translate(middle, floor)
        canvas.scale(1 + squash.value * .05f, 1 - squash.value * .07f)

        // Wheels, with treads that roll when he moves.
        val roll = (lookX.value * .5f + poke.value * .4f)
        for (side in SIDES) {
            box.set(side * s * .27f - s * .1f, -s * .33f, side * s * .27f + s * .1f, 0f)
            block(canvas, mix(0xFF333333.toInt(), 0xFF6B4A2B.toInt(), on), s * .075f, thick)
            canvas.save(); canvas.clipRect(box)
            line.color = INK; line.strokeWidth = thick * .8f
            for (i in -1..6) {
                val y = -s * .33f + ((i + (roll * side + 10f) % 1f) * s * .062f)
                canvas.drawLine(box.left + s * .02f, y, box.right - s * .02f, y, line)
            }
            canvas.restore()
        }

        // Body: a sturdy box with a lid, a front plate and a light.
        val hip = -s * .1f
        val chest = hip - s * .43f + breath * s * .004f
        box.set(-s * .27f, chest, s * .27f, hip); block(canvas, shade, s * .07f, thick)
        box.set(-s * .27f, chest, s * .27f, chest + s * .13f); block(canvas, skin, s * .06f, thick)
        box.set(-s * .225f, chest + s * .165f, s * .225f, hip - s * .035f); block(canvas, skin, s * .04f, thick)
        paint.color = INK
        for (i in 0..2) { box.set(s * (.05f + i * .06f), chest + s * .045f, s * (.085f + i * .06f), chest + s * .085f); canvas.drawRoundRect(box, s * .012f, s * .012f, paint) }
        canvas.drawCircle(-s * .185f, chest + s * .2f, s * .013f, paint)
        canvas.drawCircle(s * .185f, chest + s * .2f, s * .013f, paint)
        canvas.drawCircle(-s * .185f, hip - s * .07f, s * .013f, paint)
        disc(canvas, -s * .18f, chest + s * .065f, s * .026f, if (on > .5f && (sin(clock * 5) > -.4f || !moving)) YELLOW else 0xFF3A3A3A.toInt(), thick * .7f)
        // A heart on the plate.
        val hy = hip - s * .115f
        path.reset()
        path.moveTo(s * .13f, hy + s * .042f)
        path.cubicTo(s * .055f, hy - s * .005f, s * .09f, hy - s * .06f, s * .13f, hy - s * .022f)
        path.cubicTo(s * .17f, hy - s * .06f, s * .205f, hy - s * .005f, s * .13f, hy + s * .042f)
        paint.color = warm; canvas.drawPath(path, paint)
        line.color = INK; line.strokeWidth = thick * .7f; canvas.drawPath(path, line)

        // Spring neck: squashed asleep, stretched awake.
        val neck = s * (.045f + .1f * lift.coerceIn(-.2f, 1.4f)) - squash.value * s * .02f
        val coils = 4
        for (i in 0 until coils) {
            val y = chest - neck * (i + .5f) / coils
            box.set(-s * .075f, y - s * .024f, s * .075f, y + s * .024f)
            line.color = INK; line.strokeWidth = thick * 2.1f; canvas.drawOval(box, line)
            line.color = mix(0xFF707070.toInt(), 0xFFB98A5A.toInt(), on); line.strokeWidth = thick * .9f; canvas.drawOval(box, line)
        }

        // Arms. The one with the flower goes in front of his head when he waves it.
        raise.target = if (awake && clock < waveUntil && moving) 1f else 0f
        val up = raise.value.coerceIn(0f, 1.15f)
        fun arm(side: Int) {
            val reach = if (side == pokeSide) poke.value.coerceIn(-.2f, 1.1f) else 0f
            val lifted = if (side == 1) up else 0f
            // Straight down is 0; positive lifts the arm outwards.
            val angle = .3f + on * (if (side == 1) .75f else .3f) + reach * .9f + lifted * .75f + sin(clock * 11) * .16f * lifted + breath * .04f
            val length = s * (.23f + reach * .08f + lifted * .06f)
            val sx = side * s * .29f
            val sy = chest + s * .16f
            val hx = sx + side * sin(angle) * length
            val handY = sy + cos(angle) * length
            if (side == 1 && on > .05f) flower(canvas, hx, handY, s * on, warm, sin(clock * 11 - .6f) * 9f * lifted + breath * 3f + 7f, thick)
            line.color = INK; line.strokeWidth = s * .085f + thick * 2; canvas.drawLine(sx, sy, hx, handY, line)
            line.color = shade; line.strokeWidth = s * .085f; canvas.drawLine(sx, sy, hx, handY, line)
            disc(canvas, sx, sy, s * .058f, skin, thick)
            // Gripper: a palm and two fingers.
            canvas.save()
            canvas.translate(hx, handY)
            canvas.rotate(-side * Math.toDegrees(angle.toDouble()).toFloat())
            for (finger in SIDES) { box.set(finger * s * .04f - s * .026f, s * .01f, finger * s * .04f + s * .026f, s * .1f); block(canvas, skin, s * .026f, thick) }
            disc(canvas, 0f, 0f, s * .058f, skin, thick)
            canvas.restore()
        }
        arm(-1)
        if (up < .3f) arm(1)

        // Head: nods forward asleep, lifts on its spring awake.
        canvas.save()
        canvas.translate(0f, chest - neck + breath * s * .008f)
        canvas.rotate((1 - lift) * 8f + lookX.value * 5f)
        canvas.translate(0f, -s * .2f)
        head(canvas, s, on, skin, shade, warm, thick)
        canvas.restore()
        if (up >= .3f) arm(1)
        canvas.restore()

        if (!awake && moving && on < .15f) {
            paint.typeface = Look.weight(context, 900)
            for (i in 0..2) {
                val t = (clock * .24f + i / 3f) % 1f
                paint.color = 0xFF777777.toInt(); paint.alpha = (sin(t * PI.toFloat()) * 255).toInt()
                paint.textSize = s * (.07f + t * .11f)
                canvas.drawText("z", middle + s * (.4f + t * .22f + sin(t * 9) * .025f), chest + floor - s * (.45f + t * .42f), paint)
            }
            paint.alpha = 255
        }
        if (moving || springs.any { abs(it.target - it.value) > .003f }) postInvalidateOnAnimation()
    }

    /** Fills [box] and gives it an ink outline. */
    private fun block(canvas: Canvas, color: Int, corner: Float, thick: Float) {
        paint.color = color; canvas.drawRoundRect(box, corner, corner, paint)
        line.color = INK; line.strokeWidth = thick; canvas.drawRoundRect(box, corner, corner, line)
    }

    private fun disc(canvas: Canvas, x: Float, y: Float, radius: Float, color: Int, thick: Float) {
        paint.color = color; canvas.drawCircle(x, y, radius, paint)
        line.color = INK; line.strokeWidth = thick; canvas.drawCircle(x, y, radius, line)
    }

    private fun flower(canvas: Canvas, x: Float, y: Float, s: Float, petals: Int, lean: Float, thick: Float) {
        canvas.save()
        canvas.translate(x, y)
        canvas.rotate(lean)
        line.color = INK; line.strokeWidth = thick * 2.2f; canvas.drawLine(0f, s * .1f, 0f, -s * .24f, line)
        line.color = 0xFF7FB069.toInt(); line.strokeWidth = thick; canvas.drawLine(0f, s * .1f, 0f, -s * .24f, line)
        for (side in SIDES) {
            canvas.save()
            canvas.translate(0f, -s * .1f); canvas.rotate(side * 55f)
            box.set(-s * .02f, -s * .085f, s * .02f, 0f)
            paint.color = 0xFF7FB069.toInt(); canvas.drawOval(box, paint)
            line.color = INK; line.strokeWidth = thick * .8f; canvas.drawOval(box, line)
            canvas.restore()
        }
        for (i in 0 until 6) {
            val turn = i * PI.toFloat() / 3
            disc(canvas, sin(turn) * s * .062f, -s * .27f + cos(turn) * s * .062f, s * .036f, petals, thick * .8f)
        }
        disc(canvas, 0f, -s * .27f, s * .034f, 0xFFF2954A.toInt(), thick * .8f)
        canvas.restore()
    }

    private fun head(canvas: Canvas, s: Float, on: Float, skin: Int, shade: Int, warm: Int, thick: Float) {
        val turn = lookX.value * s * .02f
        for (side in SIDES) {
            box.set(side * s * .43f - s * .06f - turn, -s * .11f, side * s * .43f + s * .06f - turn, s * .11f)
            block(canvas, shade, s * .055f, thick)
        }
        // Antenna.
        canvas.save()
        canvas.rotate(antenna.value * 9f + (1 - on) * 30f, 0f, -s * .19f)
        line.color = INK; line.strokeWidth = thick * 1.7f
        canvas.drawLine(0f, -s * .19f, 0f, -s * .34f, line)
        disc(canvas, 0f, -s * .365f, s * .042f, warm, thick)
        canvas.restore()
        box.set(-s * .42f, -s * .21f, s * .42f, s * .2f)
        block(canvas, skin, s * .17f, thick)

        // Lens eyes: a warm ring, deep glass and two glints. The lids do the blinking.
        val since = clock - blinkAt
        val blink = if (blinkAt > 0 && since < .2f) 1 - sin(since / .2f * PI.toFloat()) else 1f
        val open = stand.value.coerceIn(0f, 1f) * blink
        for (side in SIDES) {
            val x = side * s * .172f + turn
            val y = -s * .015f
            disc(canvas, x, y, s * .158f, warm, thick)
            val glass = s * .115f
            path.reset(); path.addCircle(x, y, glass, Path.Direction.CW)
            canvas.save()
            canvas.clipPath(path)
            paint.color = mix(0xFF2A2A2A.toInt(), 0xFF173A86.toInt(), on); canvas.drawCircle(x, y, glass, paint)
            val px = x + lookX.value * s * .038f
            val py = y + lookY.value * s * .034f
            paint.color = 0xFF07142F.toInt(); canvas.drawCircle(px, py, s * .072f, paint)
            paint.color = Color.WHITE
            canvas.drawCircle(px - s * .034f, py - s * .038f, s * .026f, paint)
            canvas.drawCircle(px + s * .03f, py + s * .03f, s * .012f, paint)
            // Lid, sliding down from the top.
            val edge = y - glass + glass * 2 * (1 - open)
            if (open < .98f) {
                paint.color = shade
                canvas.drawRect(x - glass, y - glass, x + glass, edge, paint)
                line.color = INK; line.strokeWidth = thick
                canvas.drawLine(x - glass, minOf(edge, y + glass * .45f), x + glass, minOf(edge, y + glass * .45f), line)
            }
            canvas.restore()
            line.color = INK; line.strokeWidth = thick * .9f; canvas.drawCircle(x, y, glass, line)
        }
    }

    /** A tiled wall and a floor running towards you. */
    private fun drawRoom(canvas: Canvas, floor: Float) {
        canvas.drawColor(ROOM)
        val back = floor - size * .3f
        val step = width / 5f
        line.strokeWidth = resources.displayMetrics.density * 1.1f
        line.color = 0xFF2B2B2B.toInt()
        for (i in 0..5) canvas.drawLine((i + .5f) * step, 0f, (i + .5f) * step, back, line)
        var y = back
        while (y > 0) { canvas.drawLine(0f, y, width.toFloat(), y, line); y -= step }
        for (i in -6..11) {
            val x = (i + .5f) * step
            canvas.drawLine(x, back, width / 2f + (x - width / 2f) * 1.9f, height.toFloat(), line)
        }
        var gap = step * .5f
        y = back + gap
        while (y < height) { canvas.drawLine(0f, y, width.toFloat(), y, line); gap *= 1.3f; y += gap }
    }

    companion object {
        private val SIDES = intArrayOf(-1, 1)
        fun mix(from: Int, to: Int, amount: Float): Int {
            fun part(shift: Int) = ((from shr shift and 255) + ((to shr shift and 255) - (from shr shift and 255)) * amount).toInt().coerceIn(0, 255)
            return Color.rgb(part(16), part(8), part(0))
        }
    }
}
