package io.github.rabeehta.baymac

import android.content.Context
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * Runs cloudflared so the phone has a public address: a free quick tunnel, or the owner's own
 * tunnel and hostname. Starts it again, more slowly each time, if it stops.
 */
class Tunnel(private val context: Context, private val settings: Settings) {
    @Volatile private var stopped = false
    @Volatile private var process: Process? = null
    private val worker = Thread(::run, "baymac-tunnel")

    fun start() = worker.start()

    fun stop() {
        stopped = true
        process?.destroy()
        worker.interrupt()
    }

    private fun run() {
        var wait = 2L
        while (!stopped) {
            Live.link(Live.Link.STARTING)
            val started = System.nanoTime()
            val problem = try { runOnce() } catch (_: InterruptedException) { return } catch (e: Exception) { e.message ?: "cloudflared didn't start." }
            if (stopped) return
            Live.link(Live.Link.FAILED, problem = problem)
            wait = if (TimeUnit.NANOSECONDS.toMinutes(System.nanoTime() - started) >= 2) 2 else minOf(wait * 2, 60)
            try { Thread.sleep(wait * 1000) } catch (_: InterruptedException) { return }
        }
    }

    /** Returns why cloudflared ended. */
    private fun runOnce(): String {
        val custom = settings.customTunnel
        val arguments = mutableListOf("${context.applicationInfo.nativeLibraryDir}/libcloudflared.so", "tunnel", "--no-autoupdate")
        if (custom) arguments += "run" else arguments += listOf("--url", "http://127.0.0.1:${settings.port}")
        val builder = ProcessBuilder(arguments).redirectErrorStream(true)
        builder.environment().apply {
            put("HOME", File(context.filesDir, "cloudflared").apply { mkdirs() }.path)
            put("TMPDIR", context.cacheDir.path)
            // In the environment, not the arguments, so it never shows up in a process list.
            if (custom) put("TUNNEL_TOKEN", settings.tunnelToken)
        }
        val running = builder.start()
        process = running
        if (stopped) running.destroy()
        var address = if (custom) "https://${settings.hostname}" else ""
        var problem = "The tunnel stopped."
        try {
            running.inputStream.bufferedReader().forEachLine { line ->
                if (!custom && address.isEmpty()) QUICK.find(line)?.let { address = it.value }
                if ("Registered tunnel connection" in line && !stopped) Live.link(Live.Link.ONLINE, address)
                if (" ERR " in line) problem = line.substringAfter(" ERR ").take(160)
            }
        } catch (_: java.io.IOException) {
            // The pipe closes when the process is stopped.
        }
        running.waitFor()
        return problem
    }

    private companion object {
        val QUICK = Regex("https://(?!api\\.)[a-z0-9-]+\\.trycloudflare\\.com")
    }
}
