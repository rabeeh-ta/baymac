package io.github.rabeehta.baymac

import java.io.BufferedInputStream
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore

class Request(val method: String, val path: String, val headers: Map<String, String>, val body: ByteArray)

class Response(val status: Int, val body: String = "", val headers: Map<String, String> = emptyMap())

/** A small HTTP/1.1 server on loopback only. The tunnel is the only way in from outside. */
class HttpServer(private val port: Int, private val handle: (Request) -> Response) {
    private var socket: ServerSocket? = null
    private val workers = Executors.newCachedThreadPool()
    private val slots = Semaphore(32)

    fun start() {
        val server = ServerSocket(port, 50, InetAddress.getByName("127.0.0.1"))
        socket = server
        Thread({
            while (!server.isClosed) {
                val client = try { server.accept() } catch (_: Exception) { break }
                if (!slots.tryAcquire()) { client.close(); continue }
                workers.execute { try { serve(client) } catch (_: Exception) { } finally { client.close(); slots.release() } }
            }
        }, "baymac-http").start()
    }

    fun stop() {
        socket?.close()
        workers.shutdown()
    }

    private fun serve(client: Socket) {
        client.soTimeout = 30_000
        val input = BufferedInputStream(client.getInputStream())
        val start = (line(input) ?: return).split(" ")
        if (start.size < 2) return
        val headers = HashMap<String, String>()
        while (true) {
            val line = line(input) ?: return
            if (line.isEmpty()) break
            if (headers.size > 100) return
            headers[line.substringBefore(':').trim().lowercase()] = line.substringAfter(':', "").trim()
        }
        val response = try {
            val body = body(input, headers)
            if (body == null) Response(413, "{\"error\":\"Request too large.\"}")
            else handle(Request(start[0], start[1].substringBefore('?'), headers, body))
        } catch (error: Exception) {
            Response(500, "{\"error\":\"Baymac hit an internal error.\"}")
        }
        val bytes = response.body.toByteArray()
        val head = StringBuilder("HTTP/1.1 ${response.status} ${REASONS[response.status] ?: "Status"}\r\n")
        head.append("Content-Type: application/json\r\nContent-Length: ${bytes.size}\r\nCache-Control: no-store\r\nConnection: close\r\n")
        response.headers.forEach { (name, value) -> head.append("$name: $value\r\n") }
        client.getOutputStream().run {
            write(head.append("\r\n").toString().toByteArray())
            write(bytes)
            flush()
        }
    }

    private fun body(input: InputStream, headers: Map<String, String>): ByteArray? {
        if (headers["transfer-encoding"]?.contains("chunked", true) == true) {
            val out = java.io.ByteArrayOutputStream()
            while (true) {
                val size = (line(input) ?: return null).substringBefore(';').trim().toInt(16)
                if (size == 0) { while (!line(input).isNullOrEmpty()) Unit; return out.toByteArray() }
                if (size < 0 || out.size() + size > MAX_BODY) return null
                out.write(exactly(input, size))
                line(input)
            }
        }
        val length = headers["content-length"]?.toLongOrNull() ?: 0
        if (length < 0 || length > MAX_BODY) return null
        return exactly(input, length.toInt())
    }

    private fun exactly(input: InputStream, count: Int): ByteArray {
        val bytes = ByteArray(count)
        var read = 0
        while (read < count) {
            val n = input.read(bytes, read, count - read)
            if (n < 0) throw java.io.EOFException()
            read += n
        }
        return bytes
    }

    private fun line(input: InputStream): String? {
        val out = StringBuilder()
        while (true) {
            val c = input.read()
            if (c < 0) return null
            if (c == '\n'.code) return out.toString().trimEnd('\r')
            if (out.length > 16_384) return null
            out.append(c.toChar())
        }
    }

    private companion object {
        const val MAX_BODY = 24 * 1024 * 1024
        val REASONS = mapOf(200 to "OK", 202 to "Accepted", 204 to "No Content", 400 to "Bad Request",
            401 to "Unauthorized", 404 to "Not Found", 405 to "Method Not Allowed", 413 to "Content Too Large",
            500 to "Internal Server Error")
    }
}
