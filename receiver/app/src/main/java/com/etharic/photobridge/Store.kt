package com.etharic.photobridge

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.InputStream
import java.io.RandomAccessFile
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.security.MessageDigest

/** The permanent record of every item ever received. It outlives the files; that is what prevents repeats. */
interface Records {
    fun get(id: String): JSONObject?
    fun put(item: JSONObject)
    fun inState(state: String): List<JSONObject>
    fun withContent(sha256: String): List<JSONObject>
    /** Every item as {id, state}, for the Sender to compare with its ledger. */
    fun summary(state: String?): JSONArray
    fun groupBase(group: String): String?
}

/**
 * Receives items. Chunks are written at their own offset into one hidden file, so no second copy is ever needed; an
 * empty marker c<n> means chunk n is checked and synced. States: receiving > publishing > received > cleared.
 * `cleared` means Google Photos' own Free up space removed the file; a file that went any other way is `missing`.
 */
class Store(
    private val staging: File,
    private val camera: File,
    private val records: Records,
    private val log: (String) -> Unit,
    private val free: () -> Long,
    private val minFree: () -> Long,
    private val paused: () -> String?,
    /** How much may wait here for Google Photos before older photos have to wait. New photos never do. */
    private val batch: () -> Long = { Long.MAX_VALUE },
    /** How much older material may wait on this phone for its turn. */
    private val queue: Long = 10_000_000_000,
    /** Where the files of an album go, and its exact name. */
    private val shelf: Shelf = Shelf({ null }) { },
    private val pictures: File = File(camera.parentFile, "Pictures"),
    private val published: (File) -> Unit,
) {
    private val finishing = HashMap<String, Thread>()

    init { staging.mkdirs(); camera.mkdirs() }

    /** Why new items are refused right now, or null. */
    fun holdReason(size: Long = 0): String? = paused() ?: if (free() - reserved() - size < minFree()) {
        if (size == 0L) "The Pixel is low on space" else "The Pixel has no room for this item yet"
    } else null

    /** Older photos come in batches that fit: the next one waits until the last is backed up and off the phone. */
    fun batchHold(size: Long = 0): String? {
        val here = waiting(); val sum = here.sumOf { it.getLong("size") }
        // A large file would never find the phone empty enough while small ones keep coming, so half empty will do.
        val room = sum + size <= batch() || sum <= batch() / 2
        return if (here.isNotEmpty() && size > 0 && (!room || here.size >= MOST)) "Google Photos is backing up the last batch first" else null
    }

    /**
     * Older photos are taken in at once and wait here, checked and out of Google Photos' sight, for a place in a batch. Receiving hardly
     * warms the phone, Google Photos does; and an iPhone that is told to wait needs its app opened to go on.
     */
    fun queueHold(size: Long = 0, device: String = Device.OWNER): String? {
        val all = records.inState(HELD) + records.inState(RECEIVING); val sum = all.sumOf { it.getLong("size") }
        // One family device may take three tenths, so that nobody's old holiday videos keep the others out.
        val mine = if (device == Device.OWNER) 0 else all.filter { from(it) == device }.sumOf { it.getLong("size") }
        return if (sum > 0 && sum + size > queue || mine > 0 && mine + size > queue / 10 * 3) "The Pixel is still working through the older photos it has" else null
    }
    private fun from(item: JSONObject) = item.optString("device").ifEmpty { Device.OWNER }

    /** Hands Google Photos the next waiting older photos, one from each device in turn, up to these limits and what the batch has room for. Returns their sizes. */
    @Synchronized fun release(files: Int = Int.MAX_VALUE, bytes: Long = Long.MAX_VALUE): List<Long> {
        val out = ArrayList<Long>()
        val turns = records.inState(HELD).sortedBy { it.optLong("heldAt") }.groupBy(::from).values.flatMap { it.withIndex() }.sortedWith(compareBy({ it.index }, { it.value.optLong("heldAt") }))
        for ((_, item) in turns) {
            val size = item.getLong("size")
            if (out.size >= files || out.isNotEmpty() && out.sum() + size > bytes) break
            if (batchHold(size) != null) { full = true; break }
            publish(item); out += size
        }
        return out
    }
    fun held() = records.inState(HELD)

    /** An older photo has to wait because the batch is full, so it is time to free space, however little is here. */
    @Volatile var full = false

    private fun home(item: JSONObject) = item.optString("title").ifEmpty { null }?.let { File(pictures, shelf.album(it).folder) } ?: camera
    private fun at(item: JSONObject) = File(home(item), item.getString("file"))

    /** Albums with photos that are here and not yet in them, and how many files their folder holds. */
    fun unsorted(): Map<Album, List<JSONObject>> = onPhone().filter { it.optString("title").isNotEmpty() && !it.optBoolean("sorted") }.groupBy { shelf.album(it.getString("title")) }
    fun inFolder(album: Album) = File(pictures, album.folder).listFiles().orEmpty().count { it.isFile && !it.name.startsWith(".") }
    @Synchronized fun sorted(items: List<JSONObject>) = items.forEach { records.get(it.getString("id"))?.let { now -> records.put(now.put("sorted", true)) } }

    /**
     * The folder of this album could not be made to back up. Backing up never waits for an album, so its photos move to the camera folder,
     * where that is sure. "wanted" remembers the album. Returns how many moved.
     */
    @Synchronized fun giveUp(album: Album): Int {
        shelf.note { album.lost = true }
        return onPhone().filter { it.optString("title").equals(album.title, ignoreCase = true) && !it.has("same") }.onEach { item ->
            val old = at(item); plain(item); val target = chooseTarget(item)
            if (target.exists()) old.delete() else Files.move(old.toPath(), target.toPath(), ATOMIC_MOVE)
            records.put(item.put("file", target.name)); published(target)
        }.size
    }
    private fun plain(item: JSONObject) = item.apply { put("wanted", getString("title")); remove("title") }
    /** Albums from which Google Photos has now freed something, which proves that their folder is backed up. */
    @Synchronized fun prove(): List<Album> {
        val open = shelf.albums().filter { it.on && !it.proven }; if (open.isEmpty()) return open
        val gone = records.inState(CLEARED).mapTo(HashSet()) { it.optString("title").lowercase() }
        return open.filter { it.title.lowercase() in gone }.onEach { shelf.note { it.proven = true } }
    }
    /** Albums whose photos Google Photos has left alone for an hour or more, although it freed the others. */
    fun doubtful(): List<Album> { val kept = onPhone().filter { it.optBoolean("kept") && it.optLong("receivedAt") < System.currentTimeMillis() - 3600_000L }.mapTo(HashSet()) { it.optString("title").lowercase() }
        return shelf.albums().filter { it.on && !it.proven && it.title.lowercase() in kept } }

    /** Received items whose file is still on the phone and that Google Photos may yet free. */
    fun waiting() = onPhone().filter { !it.optBoolean("kept") && !it.has("same") }
    private fun onPhone() = records.inState(RECEIVED).filter { at(it).exists() }

    /**
     * Google Photos has freed all it wants to. It keeps some files for reasons of its own; those no longer count
     * towards a batch. Files that came within the last ten minutes may simply be too new for it to have noticed. */
    @Synchronized fun keepRest(age: Long = 10 * 60_000): Int = waiting().filter { it.optLong("receivedAt") <= System.currentTimeMillis() - age }.onEach { records.put(it.put("kept", true)) }.size

    /** The owner checked that these went through Free up space after all. */
    @Synchronized fun wereFreed(from: Long, to: Long): Int = records.inState(MISSING).filter { it.optLong("goneAt") in from..to }.onEach { records.put(it.put("state", CLEARED)) }.size

    /** Looks which received files are gone. Only right after Google Photos freed space does that mean [CLEARED]. Returns how many are new. */
    @Synchronized fun sweep(gone: String): Int {
        records.inState(MISSING).filter { at(it).length() == it.getLong("size") }.forEach { records.put(it.put("state", RECEIVED)) }
        val lost = records.inState(RECEIVED).filter { !at(it).exists() }
        lost.forEach { records.put(it.put("state", gone).put("goneAt", System.currentTimeMillis())); if (gone == MISSING) log("${it.getString("file")} is gone, but not through Free up space") }
        return lost.size
    }

    /** Space that unfinished items will still need. */
    private fun reserved() = records.inState(RECEIVING).sumOf { item ->
        maxOf(0, item.getLong("size") - (0 until chunks(item)).count { marker(item, it).exists() } * item.getLong("chunkSize"))
    }

    fun knows(id: String) = records.get(id) != null
    /** Nothing more is needed for this one. */
    fun has(id: String) = records.get(id)?.getString("state") in DONE

    /** Registering twice is harmless; registering different content under the same ID is refused. */
    @Synchronized fun register(item: JSONObject): JSONObject {
        val id = item.optString("id")
        if (!ID.matches(id)) throw BadRequest(400, "bad id")
        records.get(id)?.let { known ->
            if (listOf("size", "chunkSize", "sha256").any { known.get(it).toString() != item.opt(it).toString() }) throw BadRequest(409, "different content under a known id")
            return status(id)
        }
        val size = item.optLong("size", -1); val chunk = item.optLong("chunkSize", 0)
        if (size <= 0 || chunk !in 1..MAX_CHUNK || !SHA.matches(item.optString("sha256")) || safeName(item.optString("name")) == null) throw BadRequest(400, "bad item")
        val wish = item.optString("title")
        // The very same file came before: send nothing. For another album it comes again, as only a file here can be added to one; Google Photos keeps one copy.
        records.withContent(item.getString("sha256").lowercase()).firstOrNull { it.getLong("size") == size && arrived(it) && (wish.isEmpty() || shelf.base(it.optString("title").ifEmpty { it.optString("wanted") }).equals(shelf.base(wish), ignoreCase = true)) }?.let { twin ->
            for (key in listOf("title", "wanted")) if (twin.has(key)) item.put(key, twin.getString(key)) else item.remove(key)
            records.put(described(item).put("state", twin.getString("state")).put("file", twin.getString("file")).put("same", twin.optString("same").ifEmpty { twin.getString("id") }).put("receivedAt", System.currentTimeMillis()))
            log("${item.getString("name")}: already here as ${twin.getString("file")}"); return status(id)
        }
        (holdReason(size) ?: if (item.optBoolean("backlog")) queueHold(size, from(item)) else null)?.let { throw BadRequest(503, it) }
        if (wish.isNotEmpty()) item.put("title", shelf.place(wish).title)
        val saved = described(item)
        folder(saved).deleteRecursively()
        folder(saved).mkdirs()
        records.put(saved.put("state", RECEIVING))
        return status(id)
    }

    private fun described(item: JSONObject) = JSONObject().also { saved ->
        for (key in listOf("id", "name", "size", "chunkSize", "sha256", "created", "group", "backlog", "person", "device", "title", "wanted")) if (item.has(key)) saved.put(key, item.get(key))
    }
    /** Gone counts only when Google Photos had backed it up. */
    private fun arrived(item: JSONObject) = item.getString("state") == CLEARED || (item.getString("state") == RECEIVED && at(item).exists())

    fun status(id: String): JSONObject {
        val item = records.get(id) ?: throw BadRequest(404, "unknown item")
        val missing = JSONArray()
        if (item.getString("state") == RECEIVING) for (n in 0 until chunks(item)) if (!marker(item, n).exists()) missing.put(n)
        return item.put("missing", missing)
    }

    /** Stores one chunk; a repeat of a finished chunk is read and ignored. */
    fun putChunk(id: String, n: Int, length: Long, sha256: String, body: InputStream): JSONObject {
        val item = records.get(id) ?: throw BadRequest(404, "unknown item")
        if (n !in 0 until chunks(item)) throw BadRequest(400, "no such chunk")
        val chunk = item.getLong("chunkSize"); val offset = n * chunk
        if (length != minOf(chunk, item.getLong("size") - offset)) throw BadRequest(400, "wrong chunk length")
        val buffer = ByteArray(1 shl 18)
        if (item.getString("state") != RECEIVING || marker(item, n).exists()) {
            while (body.read(buffer) >= 0) { /* already have it */ }
            return finish(id)
        }
        paused()?.let { throw BadRequest(503, it) }
        val digest = MessageDigest.getInstance("SHA-256")
        folder(item).mkdirs()
        RandomAccessFile(data(item), "rw").use { file ->
            file.seek(offset)
            while (true) {
                val read = body.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
                file.write(buffer, 0, read)
            }
            if (hex(digest) != sha256.lowercase()) { log("${item.getString("name")}: chunk $n was damaged on the way, asking again"); throw BadRequest(422, "chunk checksum does not match") }
            file.fd.sync()
        }
        marker(item, n).createNewFile()
        return finish(id)
    }

    /**
     * Finishes the item once every chunk is here, without waiting to be asked. The answer to the last chunk waits for
     * the check, so the Sender normally learns "received" straight away.
     */
    fun finish(id: String, waitMs: Long = 90_000): JSONObject {
        val worker = synchronized(finishing) {
            val now = status(id)
            if (now.getString("state") in DONE || now.getJSONArray("missing").length() > 0) return now
            finishing.getOrPut(id) {
                Thread {
                    try { verifyAndPublish(id) } catch (e: Exception) { log("${now.optString("name")}: could not be finished: $e") }
                    finally { synchronized(finishing) { finishing.remove(id) } }
                }.apply { start() }
            }
        }
        worker.join(waitMs)
        return status(id)
    }

    /** After a restart: finish whatever was complete or half-published. */
    fun resume() = (records.inState(PUBLISHING) + records.inState(RECEIVING)).forEach { finish(it.getString("id"), 1) }

    private fun verifyAndPublish(id: String) {
        val item = records.get(id)!!
        if (item.getString("state") == RECEIVING) {
            if (data(item).length() != item.getLong("size") || sha(data(item)) != item.getString("sha256").lowercase()) {
                log("${item.getString("name")}: whole-file checksum is wrong, asking for it again")
                for (n in 0 until chunks(item)) marker(item, n).delete()
                return
            }
            if (item.optBoolean("backlog")) {
                records.put(item.put("state", HELD).put("heldAt", System.currentTimeMillis())); log("${item.getString("name")} is here and waits for its batch"); return
            }
        }
        publish(item)
    }

    private fun publish(item: JSONObject) {
        synchronized(this) {
            // The target is recorded before the move. The move is atomic, so a missing staged file means it happened.
            if (item.getString("state") != PUBLISHING || data(item).exists()) {
                if (item.optString("title").isNotEmpty() && shelf.album(item.getString("title")).lost) plain(item)
                val target = chooseTarget(item)
                records.put(item.put("state", PUBLISHING).put("file", target.name))
                if (target.exists()) data(item).delete() // the very same file is already there
                else {
                    data(item).setLastModified(item.optLong("created", System.currentTimeMillis()))
                    Files.move(data(item).toPath(), target.toPath(), ATOMIC_MOVE)
                }
            }
            val file = at(item)
            records.put(item.put("state", RECEIVED).put("receivedAt", System.currentTimeMillis()))
            folder(item).deleteRecursively()
            log("${file.name} received")
            published(file)
        }
    }

    /** Keeps the original name. Files of one photo (still and Live video, RAW and JPEG) always share their base name. */
    private fun chooseTarget(item: JSONObject): File {
        val name = safeName(item.getString("name"))!!
        val base = name.substringBeforeLast('.'); val ext = name.substringAfterLast('.', "").let { if (it.isEmpty()) "" else ".$it" }
        val group = item.optString("group")
        val camera = home(item).apply { mkdirs() }
        val taken = camera.list().orEmpty().map { it.substringBeforeLast('.').lowercase() }.toSet()
        fun usable(f: File) = !f.exists() || (f.length() == item.getLong("size") && sha(f) == item.getString("sha256").lowercase())
        if (group.isNotEmpty()) records.groupBase(group)?.let { File(camera, it + ext).let { f -> if (usable(f)) return f } }
        for (n in 1..9999) {
            val candidate = if (n == 1) base else "${base}_$n"
            val file = File(camera, candidate + ext)
            if (file.exists()) { if (usable(file)) return file }
            else if (candidate.lowercase() !in taken) return file
        }
        return File(camera, "${base}_${item.getString("id").take(8)}$ext")
    }

    private fun chunks(item: JSONObject) = ((item.getLong("size") + item.getLong("chunkSize") - 1) / item.getLong("chunkSize")).toInt()
    private fun folder(item: JSONObject) = File(staging, item.getString("id"))
    private fun data(item: JSONObject) = File(folder(item), "data")
    private fun marker(item: JSONObject, n: Int) = File(folder(item), "c$n")

    companion object {
        const val RECEIVING = "receiving"; const val PUBLISHING = "publishing"; const val RECEIVED = "received"
        const val HELD = "held"; const val CLEARED = "cleared"; const val MISSING = "missing"
        val DONE = setOf(HELD, RECEIVED, CLEARED, MISSING)
        /** The number of files heats the phone more than their size: about 60 stayed below 37 C, about 100 reached 39 C. */
        const val MOST = 80
        private const val MAX_CHUNK = 1L shl 30
        private val ID = Regex("(d[0-9a-f]{8}\\.)?[A-Za-z0-9-]{1,64}"); private val SHA = Regex("[0-9a-fA-F]{64}")
        private fun safeName(name: String) = name.takeIf { it.length in 1..200 && !it.startsWith(".") && it.none { c -> c == '/' || c == '\\' || c < ' ' || c in ":*?\"<>|" } }
        private fun hex(d: MessageDigest) = d.digest().joinToString("") { "%02x".format(it) }
        private fun sha(file: File): String {
            val digest = MessageDigest.getInstance("SHA-256"); val buffer = ByteArray(1 shl 18)
            file.inputStream().use { while (true) { val n = it.read(buffer); if (n < 0) break; digest.update(buffer, 0, n) } }
            return hex(digest)
        }
    }
}

/** Pauses at the hot limit and stays paused until the cool one, so it does not flicker around a single value. */
class HeatGuard {
    private var hot = false
    @Synchronized fun paused(celsius: Double, stopAt: Double, resumeAt: Double): Boolean {
        if (celsius >= stopAt) hot = true else if (celsius <= resumeAt) hot = false
        return hot
    }
}

/**
 * Notices when the phone's own charge limit (about 50%) or its cooling has failed. Ask it once a minute.
 * The level counts only once the battery has been down at its limit, so the first drain after a full charge is no alarm.
 */
class BatteryWatch(private var settled: Boolean, private val saveSettled: () -> Unit) {
    private var highSince: Long? = null
    private var hotSince: Long? = null

    /** What is wrong, or null. [now] is in milliseconds, from a clock that never jumps. */
    @Synchronized fun check(level: Int, celsius: Double, hotAt: Double, now: Long): String? {
        if (!settled && level in 1..55) { settled = true; saveSettled() }
        highSince = if (settled && level > 60) highSince ?: now else null
        hotSince = if (celsius >= hotAt || (hotSince != null && celsius > hotAt - 1)) hotSince ?: now else null
        fun lasting(since: Long?) = since != null && now - since >= 10 * 60_000
        return when {
            lasting(hotSince) -> "The Pixel has been too hot for 10 minutes. Unplug it and move it somewhere cooler."
            lasting(highSince) -> "The Pixel's battery is above 60%. Its charge limit may have stopped working."
            else -> null
        }
    }
}

/**
 * Slows older photos to what the phone can take. Most of the heat is Google Photos working through what arrives, so the
 * answer to each part waits longer the warmer the phone is. The iPhone just sees a slow upload and needs no waking.
 */
class Pace(private val celsius: () -> Double, private val hold: (Long, String) -> String?, private val sleep: (Long) -> Unit = Thread::sleep) {
    private val places = java.util.concurrent.Semaphore(6) // uploads the iPhone has given up on may still be waiting here
    /** Waits a little for room and coolness; Cloudflare ends an upload that nobody reads for 30 seconds. Returns why not, or null. */
    fun before(size: Long, device: String = Device.OWNER): String? {
        // A started file may finish when it is a little too warm for a new one.
        now(size, device) ?: return null
        if (!places.tryAcquire()) return now(size, device)
        try { repeat(4) { now(size, device) ?: return null; sleep(5000) } } finally { places.release() }
        return now(size, device)
    }
    /** Why this one has to wait at this moment, or null. */
    private fun now(size: Long, device: String) = hold(size, device) ?: if (celsius() > (if (size > 0) 38.0 else 38.5)) "The Pixel is cooling down" else null
    fun after() = sleep(when (val c = celsius()) { in 0.0..35.0 -> 1000L; else -> if (c < 36) 5000 else if (c < 37) 15_000 else if (c < 38) 45_000 else 100_000 })
}
