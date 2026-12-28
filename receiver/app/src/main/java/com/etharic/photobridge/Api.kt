package com.etharic.photobridge

import org.json.JSONException
import org.json.JSONObject

/** The routes. Only requests sealed with a paired device's key get this far. Family devices reach their own items and nothing else. */
class Api(private val store: Store, private val log: (String) -> Unit, private val status: (Device) -> JSONObject,
          private val list: (String?) -> org.json.JSONArray, private val saveSenderLog: (Device, String) -> Unit,
          private val join: (Device, String) -> JSONObject,
          private val pace: Pace? = null,
          private val control: (String, JSONObject) -> JSONObject? = { _, _ -> null }) {
    fun handle(who: Device, r: Request): Response = try { route(who, r, r.path.substringBefore('?').trim('/').split('/')) }
        catch (e: BadRequest) { error(e.status, e.message!!) }
        catch (e: JSONException) { error(400, "bad JSON") }
        catch (e: java.io.EOFException) { throw e } // the upload broke off; there is nobody to answer
        catch (e: java.net.ProtocolException) { throw e } // the same, in Android's words: "unexpected end of stream"
        catch (e: java.net.SocketException) { throw e }
        catch (e: java.net.SocketTimeoutException) { throw e }
        catch (e: Exception) { log("${r.method} ${r.path} failed: $e"); error(500, e.toString()) }

    /** Whether an older file may come now. A yes to a new one keeps its room, so the next question already counts it. */
    fun may(who: Device, r: Request): Boolean {
        val item = r.headers["item"]?.let(::JSONObject) ?: return true
        if (pace == null || who.invited || !item.optBoolean("backlog") || '.' in item.optString("id")) return true
        val id = who.inner(item.optString("id")); if (store.has(id)) return true
        if (store.holdReason() != null || pace.now(if (store.knows(id)) 0 else item.optLong("size")) != null) return false
        return try { store.register(described(who, item)); true } catch (e: BadRequest) { e.status != 503 }
    }

    /** The answer for a part that is already here, which then need not be sent again. */
    fun have(who: Device, r: Request): Response? {
        val p = r.path.trim('/').split('/')
        if (r.method != "PUT" || p.size != 5 || who.invited || '.' in p[2] || !store.hasChunk(who.inner(p[2]), p[4].toIntOrNull() ?: return null)) return null
        return answer(who, store.finish(who.inner(p[2])))
    }

    private fun route(who: Device, r: Request, p: List<String>): Response = when {
        r.method == "POST" && p == listOf("v1", "join") -> ok(join(who, JSONObject(text(r)).optString("key")))
        who.invited -> error(403, "an invitation can only be used to join")
        p.size >= 3 && p[1] == "items" && '.' in p[2] -> error(400, "bad id")
        r.method == "GET" && p == listOf("v1", "status") -> ok(status(who))
        r.method == "POST" && p == listOf("v1", "log") -> { saveSenderLog(who, text(r)); ok(JSONObject()) }
        r.method == "GET" && p == listOf("v1", "items") -> Response(200, own(who, list(r.path.substringAfter("state=", "").ifEmpty { null })).toString())
        r.method == "POST" && p == listOf("v1", "items") -> answer(who, store.register(described(who, JSONObject(text(r)))))
        r.method == "GET" && p.size == 3 && p[1] == "items" -> answer(who, store.status(who.inner(p[2])))
        r.method == "POST" && p.size == 4 && p[1] == "items" && p[3] == "complete" -> answer(who, store.finish(who.inner(p[2])))
        r.method == "PUT" && p.size == 5 && p[1] == "items" && p[3] == "chunks" -> {
            // Each chunk carries its item's description, so a queued upload never depends on an earlier call.
            val id = who.inner(p[2]); val item = r.headers["item"]?.let(::JSONObject); val slow = pace?.takeIf { item?.optBoolean("backlog") == true && !store.has(id) }
            slow?.before(if (store.knows(id)) 0 else item!!.optLong("size"))?.let { throw BadRequest(503, it) }
            item?.let {
                if (item.optString("id") != p[2]) throw BadRequest(400, "that describes another item")
                store.register(described(who, item))
            }
            answer(who, store.putChunk(id, p[4].toIntOrNull() ?: throw BadRequest(400, "bad chunk"), r.length, r.headers["sha256"].orEmpty(), r.body)).also { slow?.after() }
        }
        r.method == "POST" && p.size == 2 && p[0] == "v1" && who.owner -> control(p[1], JSONObject(text(r)))?.let(::ok) ?: error(404, "no such address")
        else -> error(404, "no such address")
    }

    /** Notes who sent it and its album. What a sender claims about that counts only if it may speak for everyone. */
    private fun described(who: Device, item: JSONObject): JSONObject {
        if (!ID.matches(item.optString("id"))) throw BadRequest(400, "bad id")
        val person = item.optString("person").ifEmpty { who.person }
        if (person !in Devices.PEOPLE || (person != who.person && !who.any)) throw BadRequest(403, "this device cannot send for $person")
        val name = item.optString("album"); if (name.length > 100) throw BadRequest(400, "the album's name is too long")
        for (key in listOf("title", "person", "device")) item.remove(key)
        Devices.album(person, name)?.let { item.put("title", it) }
        if (item.optString("group").isNotEmpty()) item.put("group", who.inner(item.getString("group"))) // names are shared only within one phone
        return item.put("id", who.inner(item.getString("id"))).put("person", person).put("device", who.id)
    }
    private fun answer(who: Device, item: JSONObject) = ok(item.apply { if (!who.owner) put("id", getString("id").substringAfter('.')) })
    private fun own(who: Device, all: org.json.JSONArray) = org.json.JSONArray((0 until all.length()).map(all::getJSONObject)
        .filter { if (who.owner) '.' !in it.getString("id") else it.getString("id").startsWith("${who.id}.") }.onEach { it.put("id", it.getString("id").substringAfter('.')) })

    private fun text(r: Request): String {
        if (r.length > 4_000_000) throw BadRequest(413, "too large")
        return String(r.body.readBytes())
    }
    private val ID = Regex("[A-Za-z0-9-]{1,64}")
    private fun ok(o: JSONObject) = Response(200, o.toString())
    private fun error(status: Int, message: String) = Response(status, JSONObject().put("error", message).toString())
}
