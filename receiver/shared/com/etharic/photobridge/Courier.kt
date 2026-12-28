package com.etharic.photobridge

import org.json.JSONException
import org.json.JSONObject
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.util.Base64

/** One HTTPS request to the relay. The app decides which network carries it. Returns the relay's status and answer. */
fun interface Line { fun send(call: String, length: Long, body: (OutputStream) -> Unit): Pair<Int, ByteArray> }

/** Code 0: the Pixel did not answer. 401: this device is no longer paired. */
class Answer(val code: Int, val body: JSONObject)

/** Speaks to the Pixel through the relay, sealed with this device's key. */
class Pixel(private val line: Line, key: ByteArray) {
    private val seal = Seal(key)
    fun ask(method: String, path: String, headers: Map<String, String> = emptyMap(), length: Long = 0, body: InputStream? = null): Answer {
        val call = Base64.getEncoder().encodeToString(seal.close(JSONObject().put("m", method).put("p", path).put("h", JSONObject(headers)).put("n", length).toString().toByteArray()))
        val pieces = (length + Seal.SEGMENT - 1) / Seal.SEGMENT
        val (code, answer) = try {
            line.send(call, length + 28 * pieces) { out ->
                var left = length; val buffer = ByteArray(Seal.SEGMENT)
                while (left > 0) {
                    val want = minOf(left, buffer.size.toLong()).toInt(); var got = 0
                    while (got < want) { val n = body!!.read(buffer, got, want - got); if (n < 0) throw IOException("the file ended early"); got += n }
                    out.write(seal.close(buffer.copyOf(want))); left -= want
                }
            }
        } catch (e: IOException) { return Answer(0, JSONObject()) }
        if (code == 401 || (code == 200 && String(answer) == "refused")) return Answer(401, JSONObject())
        if (code != 200) return Answer(0, JSONObject())
        return try { JSONObject(String(seal.open(Base64.getDecoder().decode(answer)))).let { Answer(it.getInt("code"), JSONObject(it.getString("body"))) } }
            catch (e: GeneralSecurityException) { Answer(0, JSONObject()) } catch (e: IllegalArgumentException) { Answer(0, JSONObject()) } catch (e: JSONException) { Answer(0, JSONObject()) }
    }
    fun ask(method: String, path: String, body: ByteArray) = ask(method, path, emptyMap(), body.size.toLong(), body.inputStream())
}

/** An untouched original on the sending device. */
interface Original {
    val name: String; val group: String; val created: Long; val size: Long; val backlog: Boolean
    fun open(): InputStream
}

/**
 * Brings one original to the Pixel. It asks before sending anything, so a file that is already there costs nothing, and
 * sends only the parts that are missing, so nothing has to be remembered between runs.
 */
class Courier(private val pixel: Pixel, private val part: Int = 16 shl 20, private val stopped: () -> Boolean = { false }) {
    sealed class Result {
        object Done : Result()
        /** Nothing is wrong with the file: try again later. */
        class Later(val why: String) : Result()
        class Refused(val why: String) : Result()
        object Unpaired : Result()
    }

    fun bring(o: Original): Result {
        val sha = sha(o.open(), Long.MAX_VALUE); val id = sha.take(40) // the content is the name: a renamed or copied file is no new one
        val about = JSONObject().put("id", id).put("name", o.name).put("group", o.group).put("size", o.size).put("created", o.created).put("chunkSize", part).put("sha256", sha)
        if (o.backlog) about.put("backlog", true)
        var now = pixel.ask("POST", "/v1/items", about.toString().toByteArray()); var damaged = 0
        while (true) {
            verdict(now)?.let { return it }
            val missing = now.body.optJSONArray("missing")
            if (missing == null || missing.length() == 0) { // all there; the Pixel is still checking a large file
                if (stopped()) return Result.Later("stopped")
                now = pixel.ask("POST", "/v1/items/$id/complete", ByteArray(0))
                if (now.code == 200 && now.body.optString("state") !in ARRIVED && (now.body.optJSONArray("missing")?.length() ?: 0) == 0) return Result.Later("the Pixel is still checking it")
                if (now.code == 200 && now.body.optString("state") !in ARRIVED && ++damaged > 2) return Result.Refused("it changed while it was being sent")
                continue
            }
            for (k in 0 until missing.length()) {
                if (stopped()) return Result.Later("stopped")
                val n = missing.getInt(k); val at = n.toLong() * part; val length = minOf(part.toLong(), o.size - at)
                val sum = open(o, at).let { sha(it, length) }
                now = open(o, at).use { pixel.ask("PUT", "/v1/items/$id/chunks/$n", mapOf("item" to about.toString(), "sha256" to sum), length, it) }
                if (now.code == 422 && ++damaged <= 3) { now = pixel.ask("GET", "/v1/items/$id"); break } // damaged on the way
                verdict(now)?.let { return it }
            }
        }
    }

    private fun verdict(a: Answer): Result? = when (a.code) {
        200 -> if (a.body.optString("state") in ARRIVED) Result.Done else null
        0 -> Result.Later("the Pixel did not answer")
        401 -> Result.Unpaired
        503 -> Result.Later(a.body.optString("error"))
        else -> Result.Refused(a.body.optString("error").ifEmpty { "answer ${a.code}" })
    }

    private fun open(o: Original, at: Long) = o.open().also { s ->
        var left = at
        while (left > 0) { val n = s.skip(left); if (n > 0) left -= n else if (s.read() >= 0) left-- else { s.close(); throw IOException("the file got shorter") } }
    }
    private fun sha(from: InputStream, length: Long): String = from.use { s ->
        val d = MessageDigest.getInstance("SHA-256"); val b = ByteArray(1 shl 18); var left = length
        while (left > 0) { val n = s.read(b, 0, minOf(left, b.size.toLong()).toInt()); if (n < 0) break; d.update(b, 0, n); left -= n }
        d.digest().joinToString("") { "%02x".format(it) }
    }

    companion object { val ARRIVED = setOf("received", "cleared", "missing") }
}
