package com.etharic.photobridge

import org.json.JSONArray
import org.json.JSONObject

/** Stands in for SQLite on a computer. */
class MapRecords : Records {
    private val all = LinkedHashMap<String, String>()
    @Synchronized override fun get(id: String) = all[id]?.let { JSONObject(it) }
    @Synchronized override fun put(item: JSONObject) { item.remove("missing"); all[item.getString("id")] = item.toString() }
    @Synchronized override fun inState(state: String) = all.values.map { JSONObject(it) }.filter { it.getString("state") == state }
    @Synchronized override fun summary(state: String?) = JSONArray().also { a ->
        all.values.map { JSONObject(it) }.filter { state == null || it.getString("state") == state }.forEach { a.put(JSONObject().put("id", it.getString("id")).put("state", it.getString("state"))) }
    }
    @Synchronized override fun withContent(sha256: String) = all.values.map { JSONObject(it) }.filter { it.getString("sha256").lowercase() == sha256 }
    @Synchronized override fun groupBase(group: String) = all.values.map { JSONObject(it) }.firstOrNull { it.optString("group") == group && it.optString("file") != "" }?.getString("file")?.substringBeforeLast('.')
}
