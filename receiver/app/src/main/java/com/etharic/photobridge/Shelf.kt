package com.etharic.photobridge

import org.json.JSONArray
import org.json.JSONObject

/** One album: its name in Google Photos and its folder in Pictures. [on]: Google Photos backs the folder up. [made]: the album exists. */
class Album(val title: String, val folder: String, var on: Boolean = false, var made: Boolean = false)

/**
 * The albums ever asked for. Each has a folder of its own, because Google Photos can show one folder and add all of it
 * to an album. Folders inside DCIM would not do: Google Photos counts them all as "Camera".
 */
class Shelf(load: () -> String?, private val save: (String) -> Unit) {
    private val all = JSONArray(load() ?: "[]").let { a -> (0 until a.length()).map(a::getJSONObject) }
        .map { Album(it.getString("title"), it.getString("folder"), it.optBoolean("on"), it.optBoolean("made")) }.toMutableList()

    /** Capital letters make no difference: the first spelling stays. */
    @Synchronized fun album(title: String): Album = all.firstOrNull { it.title.equals(title, ignoreCase = true) } ?: Album(title, folder(title)).also { all += it; keep() }
    @Synchronized fun note(change: () -> Unit) { change(); keep() }

    private fun folder(title: String): String {
        val plain = title.map { if (it in "/\\:*?\"<>|" || it < ' ') '_' else it }.joinToString("").trimEnd('.', ' ').trimStart('.').ifEmpty { "Album" }
        return generateSequence(1) { it + 1 }.map { if (it == 1) plain else "$plain $it" }.first { f -> all.none { it.folder.equals(f, ignoreCase = true) } }
    }
    private fun keep() = save(JSONArray(all.map { JSONObject().put("title", it.title).put("folder", it.folder).put("on", it.on).put("made", it.made) }).toString())
}
