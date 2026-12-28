package com.etharic.photobridge

import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/** The Receiver's real relay client and store on a computer, for the end-to-end test. args: folder, relay address, relay key, secret. */
fun main(args: Array<String>) {
    val root = File(args[0]); val db = File(root, "records.json")
    val memory = MapRecords()
    if (db.exists()) JSONArray(db.readText()).let { a -> for (i in 0 until a.length()) memory.put(a.getJSONObject(i)) }
    val records = object : Records by memory {
        override fun put(item: JSONObject) = synchronized(memory) {
            memory.put(item)
            db.writeText(JSONArray(listOf("receiving", "publishing", "received").flatMap { memory.inState(it) }).toString())
        }
    }
    fun log(s: String) { println("${java.time.LocalTime.now()} $s"); System.out.flush() }
    val store = Store(File(root, "staging"), File(root, "Camera"), records, ::log, { root.usableSpace }, { 1_000_000_000 }, { null }) { f -> System.getenv("BACKLOG")?.let { log("older: ${f.name}") } }
    val devices = Devices(Devices.bytes(args[3]), { null }, { })
    val status = { _: Device -> JSONObject().put("accepting", true).put("reason", JSONObject.NULL).put("free", root.usableSpace).put("battery", 90).put("celsius", 30.5).put("warning", "Test warning")
        .put("backlog", System.getenv("BACKLOG") ?: "off").put("split", 0) }
    val api = Api(store, ::log, status, records::summary, { _, it -> File(root, "sender.log").writeText(it) }, devices::join,
        Pace({ 30.0 }, { if (File(root, "hold").exists()) "held by the test" else null }))
    RelayClient(args[1], args[2], devices, ::log, { who, r -> api.may(who, r).also { if (!it) log("WAIT ${r.path}") } }, { who, r -> api.have(who, r)?.also { log("HAVE ${r.path}") } }) { who, r ->
        if (r.method == "PUT") log("PUT ${r.path} ${r.length}")
        api.handle(who, r)
    }.start()
    // For the Android test: an invitation such as "P3", written where the test can read it.
    System.getenv("INVITE")?.let { File(root, "invite").writeText(devices.invite("Test phone", it, false, 60).getString("invite")) }
    store.resume()
    log("ready")
    Thread.currentThread().join()
}
