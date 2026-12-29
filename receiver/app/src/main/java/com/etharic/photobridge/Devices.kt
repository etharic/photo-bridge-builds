package com.etharic.photobridge

import org.json.JSONArray
import org.json.JSONObject
import java.security.GeneralSecurityException
import java.security.SecureRandom

/** One sender. [any]: it may send for every person, like the laptop; otherwise only for its own. */
class Device(val id: String, val name: String, val person: String, val key: ByteArray, val any: Boolean = false, val invited: Boolean = false) {
    val owner get() = id == OWNER
    /** Keeps each sender's items apart. A dot cannot occur in an id that a sender chooses. */
    fun inner(id: String) = if (owner) id else "${this.id}.$id"
    companion object { const val OWNER = "owner" }
}

/**
 * Who may talk to the Pixel. Every sender has its own key, so one can be removed without touching the others. Which key
 * opens a request says who sent it. The owner's key is the one from before there were several senders.
 */
class Devices(ownerKey: ByteArray, private val load: () -> String?, private val save: (String) -> Unit, private val now: () -> Long = System::currentTimeMillis) {
    private val owner = Device(Device.OWNER, "Owner", "P1", ownerKey, any = true)
    private val all = ArrayList<JSONObject>().also { l -> JSONArray(load() ?: "[]").let { a -> for (i in 0 until a.length()) l += a.getJSONObject(i) } }

    /** The sender whose key opens this, and what it says; null for a stranger. */
    @Synchronized fun open(sealed: ByteArray): Pair<Device, ByteArray>? {
        for (d in listOf(owner) + all.flatMap(::keys)) try { return d to Seal(d.key).open(sealed) } catch (e: GeneralSecurityException) { }
        return null
    }

    private fun keys(o: JSONObject): List<Device> {
        fun device(key: String, invited: Boolean) = Device(o.getString("id"), o.getString("name"), o.getString("person"), bytes(key), o.optBoolean("any"), invited)
        return listOfNotNull(o.optString("key").ifEmpty { null }?.let { device(it, false) },
            o.optString("invite").ifEmpty { null }?.takeIf { now() < o.getLong("until") }?.let { device(it, true) })
    }

    /** A key that can do one thing, once: let a device join. It is sent to the family, so it runs out soon. */
    @Synchronized fun invite(name: String, person: String, any: Boolean, minutes: Int): JSONObject {
        if (person !in PEOPLE || name.isBlank() || name.length > 40) throw BadRequest(400, "needs a name and one of $PEOPLE")
        if (minutes !in 5..1440) throw BadRequest(400, "5 minutes to a day")
        val key = random(32)
        val o = JSONObject().put("id", "d" + random(4)).put("name", name.trim()).put("person", person).put("any", any).put("invite", key).put("until", now() + minutes * 60_000L)
        all += o; store()
        return JSONObject().put("id", o.getString("id")).put("invite", key).put("until", o.getLong("until"))
    }

    /** The device brings the key it made itself. Asking again with the same key is fine, as the first answer may get lost. */
    @Synchronized fun join(who: Device, key: String): JSONObject {
        if (!who.invited || !Regex("[0-9a-f]{64}").matches(key)) throw BadRequest(400, "not an invitation")
        val o = all.first { it.getString("id") == who.id }
        if (o.has("key") && o.getString("key") != key) throw BadRequest(409, "this invitation has been used")
        o.put("key", key); store()
        return JSONObject().put("name", who.name).put("person", who.person).put("any", who.any)
    }

    /** Its key stops working at once. What it sent stays recorded. */
    @Synchronized fun remove(id: String) { if (!all.removeAll { it.getString("id") == id }) throw BadRequest(404, "no such device"); store() }

    /** Remembers the last contact, but writes it down only every ten minutes. The first contact ends the invitation. */
    @Synchronized fun seen(who: Device) {
        val o = all.firstOrNull { it.getString("id") == who.id } ?: return
        val ended = !who.invited && o.has("invite")
        if (ended) { o.remove("invite"); o.remove("until") }
        if (ended || now() - o.optLong("seen") > 600_000) { o.put("seen", now()); store() }
    }

    /** What a device says about itself: how much it still has to send, what it gave up on, and what is wrong. */
    @Synchronized fun health(who: Device, o: JSONObject) {
        val d = all.firstOrNull { it.getString("id") == who.id } ?: return; val problem = o.optString("problem").take(200)
        d.put("waiting", o.optInt("waiting")).put("failed", o.optInt("failed"))
        if (problem.isEmpty()) { d.remove("problem"); d.remove("since") } else { if (!d.has("since")) d.put("since", now()); d.put("problem", problem) }
        store()
    }

    /** What the owner should know, not the person using it: a phone that has gone quiet, or one that has had the same trouble for a day. A laptop may rest for a month. */
    @Synchronized fun trouble(): String? = all.filter { it.has("key") }.firstNotNullOfOrNull { d ->
        val quiet = (now() - d.optLong("seen")) / DAY; val name = d.getString("name")
        if (d.optLong("seen") > 0 && quiet >= (if (d.optBoolean("any")) 30 else 4)) "$name has not been in touch for $quiet days."
        else if (d.has("problem") && now() - d.getLong("since") >= DAY) "$name: ${d.getString("problem")}" else null
    }

    /** For the owner's overview: never any key. */
    @Synchronized fun list(): JSONArray = JSONArray(all.map { o ->
        JSONObject().put("id", o.getString("id")).put("name", o.getString("name")).put("person", o.getString("person")).put("any", o.optBoolean("any"))
            .put("joined", o.has("key")).put("seen", o.optLong("seen"))
            .put("waiting", o.optInt("waiting")).put("failed", o.optInt("failed")).put("problem", o.optString("problem"))
    })

    private fun store() = save(JSONArray(all).toString())
    private fun random(n: Int) = ByteArray(n).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }

    companion object {
        private const val DAY = 24 * 3600_000L
        val PEOPLE = listOf("P1", "P2", "P3")
        fun bytes(hex: String) = hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

        /** "P2, Trip 2015" for a named album, "P2" for the phones of the others, none for the owner's own photos. */
        fun album(person: String, name: String?): String? {
            val clean = name?.trim()?.replace(Regex("\\s+"), " ").orEmpty()
            return if (clean.isNotEmpty()) "$person, $clean" else person.takeIf { it != "P1" }
        }
    }
}
