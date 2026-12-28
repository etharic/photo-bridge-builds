package com.etharic.photobridge

import org.json.JSONObject
import java.io.DataInputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.GeneralSecurityException
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.concurrent.thread

class Request(val method: String, val path: String, val headers: Map<String, String>, val length: Long, val body: InputStream)
class Response(val status: Int, val body: String)

/**
 * Asks the relay for work over ordinary outgoing HTTPS, so it runs on Wi-Fi that keeps its devices apart, and nothing
 * listens on the Pixel. Several questions stay open, and work is done apart from asking, so an upload that takes long or
 * has to wait never keeps the Pixel from answering.
 */
class RelayClient(private val url: String, private val key: String, private val devices: Devices, private val log: (String) -> Unit,
                  /** Whether this file may be sent now. Asked without its content; until then the relay keeps it in line. */
                  private val may: (Device, Request) -> Boolean = { _, _ -> true },
                  /** The answer for a part that is already here, or null. */
                  private val have: (Device, Request) -> Response? = { _, _ -> null }, private val handle: (Device, Request) -> Response) {
    private val session = java.util.UUID.randomUUID().toString()
    @Volatile private var running = true
    @Volatile var lastContact = 0L; private set
    private val open = java.util.Collections.synchronizedSet(HashSet<HttpURLConnection>())

    fun start() = repeat(3) {
        thread(isDaemon = true, name = "relay-$it") {
            var wait = 1000L
            while (running) try { once(); wait = 1000 } catch (e: Exception) {
                if (!running) break
                if (wait >= 32_000) log("no connection to the relay: ${e.message}") // short gaps are normal
                Thread.sleep(wait); wait = minOf(wait * 2, 60_000)
            }
        }
    }
    fun stop() { running = false; synchronized(open) { open.toList() }.forEach { runCatching { it.disconnect() } } }

    private fun once() {
        val pull = connect("/pull", 80_000)
        var handed = false
        try {
            when (val code = pull.responseCode) {
                204 -> { lastContact = System.currentTimeMillis(); return }
                200 -> lastContact = System.currentTimeMillis()
                else -> throw IOException("the relay answered $code")
            }
            handed = true
            thread(isDaemon = true, name = "work") { try { work(pull) } catch (e: Exception) { if (running) log("a request was lost: $e") } }
        } finally { if (!handed) { open -= pull; pull.disconnect() } }
    }

    private fun work(pull: HttpURLConnection) {
        try {
            val id = pull.getHeaderField("X-Id")
            if (pull.getHeaderField("X-Ask") != null) { // a call that cannot be read may come: it is refused below, like any other
                val asked = try { call(pull, ByteArray(0).inputStream()) } catch (e: Exception) { null }
                val here = asked?.let { (who, request) -> have(who, request) }
                if (here != null) post("/have/$id", sealed(asked.first, here)) else post(if (asked == null || may(asked.first, asked.second)) "/go/$id" else "/wait/$id", ByteArray(0))
                return
            }
            post("/ack/$id", ByteArray(0))
            val answer = try {
                val (who, request) = call(pull, pull.inputStream); devices.seen(who)
                sealed(who, handle(who, request))
            } catch (e: IOException) { log("an upload broke off: ${e.message ?: e.javaClass.simpleName}"); post("/broke/$id", ByteArray(0)); return }
            catch (e: Exception) { log("refused a request that was not from a paired device"); "refused".toByteArray() }
            for (n in 1..4) try { post("/answer/$id", answer); break } catch (e: IOException) { Thread.sleep(n * 1000L) }
        } finally { open -= pull; pull.disconnect() }
    }

    private fun sealed(who: Device, r: Response): ByteArray = Base64.getEncoder().encode(Seal(who.key).close(JSONObject().put("code", r.status).put("body", r.body).toString().toByteArray()))
    private fun call(pull: HttpURLConnection, body: InputStream): Pair<Device, Request> {
        val (who, text) = devices.open(Base64.getDecoder().decode(pull.getHeaderField("X-Call").orEmpty())) ?: throw GeneralSecurityException("a stranger")
        val call = JSONObject(String(text))
        val headers = call.optJSONObject("h")?.let { h -> h.keys().asSequence().associateWith { h.getString(it) } }.orEmpty()
        val length = call.optLong("n")
        return who to Request(call.getString("m"), call.getString("p"), headers, length, Seal(who.key).stream(body, length))
    }

    private fun post(path: String, body: ByteArray) {
        val c = connect(path, 20_000)
        try { c.requestMethod = "POST"; c.doOutput = true; c.setFixedLengthStreamingMode(body.size); c.outputStream.use { it.write(body) }; c.responseCode }
        finally { open -= c; c.disconnect() }
    }
    private fun connect(path: String, readMs: Int) = (URL(url + path).openConnection() as HttpURLConnection).apply {
        connectTimeout = 15_000; readTimeout = readMs; useCaches = false
        setRequestProperty("Authorization", "Bearer $key"); setRequestProperty("Accept-Encoding", "identity"); setRequestProperty("X-Session", session); setRequestProperty("X-Older", "1")
        open += this
    }
}
