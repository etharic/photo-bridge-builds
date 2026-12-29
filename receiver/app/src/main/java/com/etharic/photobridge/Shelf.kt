package com.etharic.photobridge

import org.json.JSONArray
import org.json.JSONObject

/**
 * One album: its name in Google Photos and its folder in Pictures. [on]: Google Photos backs the folder up. [made]: the album exists.
 * [base]: the name that was asked for; a full album goes on as "P2 2". [count]: how many files it was given. [tries]: how often its folder
 * could not be switched on; [lost]: given up, its photos go to the camera folder. [proven]: Google Photos freed something from it.
 */
class Album(val title: String, val folder: String, var on: Boolean = false, var made: Boolean = false, val base: String = title,
            var count: Int = 0, var tries: Int = 0, var lost: Boolean = false, var proven: Boolean = false)

/**
 * The albums ever asked for. Each has a folder of its own, because Google Photos can show one folder and add all of it
 * to an album. Folders inside DCIM would not do: Google Photos counts them all as "Camera".
 */
class Shelf(load: () -> String?, private val limit: Int = 19_500, private val save: (String) -> Unit) {
    private val all = JSONArray(load() ?: "[]").let { a -> (0 until a.length()).map(a::getJSONObject) }
        .map { Album(it.getString("title"), it.getString("folder"), it.optBoolean("on"), it.optBoolean("made"), it.optString("base").ifEmpty { it.getString("title") }, it.optInt("count"), it.optInt("tries"), it.optBoolean("lost"), it.optBoolean("proven")) }.toMutableList()

    /** Capital letters make no difference: the first spelling stays. */
    @Synchronized fun album(title: String): Album = all.firstOrNull { it.title.equals(title, ignoreCase = true) } ?: Album(title, folder(title)).also { all += it; keep() }
    /** Where the next photo for this name goes. Google Photos takes 20,000 per album, so a full one gets a successor. */
    @Synchronized fun place(name: String): Album {
        val parts = all.filter { it.base.equals(name, ignoreCase = true) }
        val now = parts.lastOrNull()?.takeIf { it.count < limit } ?: if (parts.isEmpty()) album(name) else {
            val title = generateSequence(parts.size + 1) { it + 1 }.map { "${parts[0].title} $it" }.first { t -> all.none { it.title.equals(t, ignoreCase = true) } }
            Album(title, folder(title), base = parts[0].base).also { all += it }
        }
        now.count++; keep(); return now
    }
    @Synchronized fun base(title: String) = all.firstOrNull { it.title.equals(title, ignoreCase = true) }?.base ?: title
    @Synchronized fun albums() = all.toList()
    @Synchronized fun note(change: () -> Unit) { change(); keep() }

    private fun folder(title: String): String {
        val plain = title.map { if (it in "/\\:*?\"<>|" || it < ' ') '_' else it }.joinToString("").trimEnd('.', ' ').trimStart('.').ifEmpty { "Album" }
        return generateSequence(1) { it + 1 }.map { if (it == 1) plain else "$plain $it" }.first { f -> all.none { it.folder.equals(f, ignoreCase = true) } }
    }
    private fun keep() = save(JSONArray(all.map { JSONObject().put("title", it.title).put("folder", it.folder).put("on", it.on).put("made", it.made)
        .put("base", it.base).put("count", it.count).put("tries", it.tries).put("lost", it.lost).put("proven", it.proven) }).toString())
}
