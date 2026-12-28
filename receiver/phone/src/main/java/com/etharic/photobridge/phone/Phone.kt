package com.etharic.photobridge.phone

import android.Manifest.permission.*
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.net.Network
import android.net.NetworkCapabilities
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import com.etharic.photobridge.*
import org.json.JSONObject
import java.io.File
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.SecureRandom
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** This phone's pairing, record and log. */
class Phone private constructor(private val context: Context) {
    private val prefs = context.getSharedPreferences("phone", 0)
    private val logFile = File(context.filesDir, "phone.log")
    val ledger = Ledger(context)

    val paired get() = prefs.contains("key")
    val name: String get() = prefs.getString("name", "")!!
    /** Everything older than this moment is the backlog. */
    private val since get() = prefs.getLong("since", 0)
    var problem: String? get() = prefs.getString("problem", null); set(v) = prefs.edit().putString("problem", v).apply()
    var lastContact: Long get() = prefs.getLong("lastContact", 0); set(v) = prefs.edit().putLong("lastContact", v).apply()

    /**
     * Only Wi-Fi or a cable, never a metered network, which is how Android marks mobile data and hotspots. A VPN lists what it runs on.
     * Every connection is tied to this one network, so it breaks off when the Wi-Fi goes; it cannot move to mobile data.
     */
    fun allowed(n: Network?): Boolean {
        val c = context.getSystemService(ConnectivityManager::class.java).getNetworkCapabilities(n ?: return false) ?: return false
        return c.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) && !c.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) &&
            (c.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || c.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))
    }

    fun pixel(network: Network) = Pixel(line(network, prefs.getString("relay", "")!!, prefs.getString("relayKey", "")!!), bytes(prefs.getString("key", "")!!))

    private fun line(network: Network, relay: String, relayKey: String) = Line { call, length, body ->
        if (!allowed(network)) throw java.io.IOException("no Wi-Fi")
        val c = network.openConnection(URL("$relay/send")) as HttpURLConnection
        try {
            c.connectTimeout = 20_000; c.readTimeout = 200_000; c.useCaches = false; c.requestMethod = "POST"; c.doOutput = true; c.setFixedLengthStreamingMode(length)
            c.setRequestProperty("Authorization", "Bearer $relayKey"); c.setRequestProperty("X-Call", call); c.setRequestProperty("Content-Type", "application/octet-stream")
            c.outputStream.use(body)
            val code = c.responseCode
            code to ((if (code < 400) c.inputStream else c.errorStream)?.use { it.readBytes() } ?: ByteArray(0))
        } finally { c.disconnect() }
    }

    /** Uses a one-time invitation. The new key is kept first, so a lost answer can simply be tried again. Returns what went wrong, or null. */
    fun join(link: Uri, network: Network?): String? {
        val relay = link.getQueryParameter("u").orEmpty(); val relayKey = link.getQueryParameter("r").orEmpty(); val invite = link.getQueryParameter("k").orEmpty()
        if (link.host != "join" || !(relay.startsWith("https://") || BuildConfig.DEBUG && relay.startsWith("http://")) || relayKey.isEmpty() || !Regex("[0-9a-f]{64}").matches(invite)) return "This is not a Photo Bridge invitation."
        if (!allowed(network)) return "Connect to Wi-Fi first, then open the invitation again."
        val key = prefs.getString("nextKey", null) ?: ByteArray(32).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }.also { prefs.edit().putString("nextKey", it).commit() }
        val a = Pixel(line(network!!, relay, relayKey), bytes(invite)).ask("POST", "/v1/join", JSONObject().put("key", key).toString().toByteArray())
        if (a.code == 401) return "This invitation has run out or was used already. Ask for a new one."
        if (a.code != 200) return "The Pixel did not answer. Try again in a few minutes."
        prefs.edit().putString("relay", relay).putString("relayKey", relayKey).putString("key", key).remove("nextKey").putString("name", a.body.getString("name")).also { if (since == 0L) it.putLong("since", System.currentTimeMillis()) }.commit()
        problem = null; log("joined as ${a.body.getString("name")}"); return null
    }

    // MARK: Photos

    fun missingPermissions(): List<String> {
        val wanted = if (Build.VERSION.SDK_INT >= 33) listOf(READ_MEDIA_IMAGES, READ_MEDIA_VIDEO, ACCESS_MEDIA_LOCATION) else listOf(READ_EXTERNAL_STORAGE, ACCESS_MEDIA_LOCATION)
        return wanted.filter { context.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
    }

    /** Everything in the camera's folders. Screenshots, downloads and other apps' folders are elsewhere. */
    fun scan(): Int {
        var found = 0; val files = MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL)
        val columns = arrayOf("_id", "_display_name", "_size", "datetaken", "date_modified", "date_added", "media_type")
        context.contentResolver.query(files, columns, "media_type IN (1,3) AND relative_path LIKE 'DCIM/Camera/%' AND _size>0 AND is_pending=0", null, "date_added DESC")!!.use { c ->
            while (c.moveToNext()) {
                val video = c.getInt(6) == 3; val size = c.getLong(2); val added = c.getLong(5) * 1000
                val uri = ContentUris.withAppendedId(if (video) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI, c.getLong(0))
                val tooBig = if (video) size > 10_000_000_000 else size > 200_000_000
                // An edited file has a new size or time, so it is a new item; the original stays as it was sent.
                val made = ledger.add("$uri|$size|${c.getLong(4)}", uri.toString(), c.getString(1), size, c.getLong(3).takeIf { it > 0 } ?: (c.getLong(4) * 1000), added < since,
                    if (tooBig) "Google Photos does not take ${if (video) "videos above 10 GB" else "photos above 200 MB"}" else null)
                if (made) found++
            }
        }
        return found
    }

    fun original(row: Row) = object : Original {
        override val name = row.name; override val group = row.name.substringBeforeLast('.'); override val created = row.created; override val size = row.size; override val backlog = row.backlog
        /** Never a copy with the place removed: if Android will not give the original, this fails. */
        override fun open(): InputStream = context.contentResolver.openInputStream(MediaStore.setRequireOriginal(Uri.parse(row.uri))) ?: throw java.io.FileNotFoundException(row.name)
    }

    @Synchronized fun log(line: String) {
        if (logFile.length() > 300_000) logFile.writeText(logFile.readLines().takeLast(1500).joinToString("\n", postfix = "\n"))
        logFile.appendText(SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US).format(Date()) + "  $line\n")
    }
    @Synchronized fun readLog() = if (logFile.exists()) logFile.readText() else ""

    companion object {
        @Volatile private var instance: Phone? = null
        fun of(c: Context) = instance ?: synchronized(this) { instance ?: Phone(c.applicationContext).also { instance = it } }
        private fun bytes(hex: String) = hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    }
}

class Row(val key: String, val uri: String, val name: String, val size: Long, val created: Long, val backlog: Boolean, val tries: Int)

/** What this phone has found and what became of it: found, received, failed or gone. */
class Ledger(context: Context) : SQLiteOpenHelper(context, "ledger.db", null, 1) {
    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE items(key TEXT PRIMARY KEY, uri TEXT NOT NULL, name TEXT NOT NULL, size INTEGER NOT NULL, created INTEGER NOT NULL, backlog INTEGER NOT NULL, state TEXT NOT NULL, why TEXT, tries INTEGER NOT NULL DEFAULT 0)")
        db.execSQL("CREATE INDEX by_state ON items(state, backlog, created)")
    }
    override fun onUpgrade(db: SQLiteDatabase, from: Int, to: Int) = Unit

    /** True if this is new. */
    fun add(key: String, uri: String, name: String, size: Long, created: Long, backlog: Boolean, bad: String?): Boolean = writableDatabase.insertWithOnConflict("items", null, ContentValues().apply {
        put("key", key); put("uri", uri); put("name", name); put("size", size); put("created", created); put("backlog", if (backlog) 1 else 0); put("state", if (bad == null) "found" else "failed"); put("why", bad)
    }, SQLiteDatabase.CONFLICT_IGNORE) >= 0

    /** Newest first; those that had trouble wait behind the others. */
    fun next(backlog: Boolean, after: Set<String>): Row? = readableDatabase.rawQuery("SELECT key, uri, name, size, created, backlog, tries FROM items WHERE state='found' AND backlog=? ORDER BY tries, created DESC LIMIT ${after.size + 1}", arrayOf(if (backlog) "1" else "0")).use {
        while (it.moveToNext()) if (it.getString(0) !in after) return Row(it.getString(0), it.getString(1), it.getString(2), it.getLong(3), it.getLong(4), it.getInt(5) == 1, it.getInt(6))
        null
    }
    fun set(key: String, state: String, why: String? = null) { writableDatabase.update("items", ContentValues().apply { put("state", state); put("why", why) }, "key=?", arrayOf(key)) }
    fun trouble(row: Row, why: String) { writableDatabase.update("items", ContentValues().apply { put("tries", row.tries + 1); put("why", why); if (row.tries >= 4) put("state", "failed") }, "key=?", arrayOf(row.key)) }
    fun retry() { writableDatabase.execSQL("UPDATE items SET state='found', tries=0 WHERE state='failed' AND tries>0") }
    fun count(where: String) = readableDatabase.rawQuery("SELECT count(*) FROM items WHERE $where", null).use { it.moveToFirst(); it.getInt(0) }
    fun failed(): List<String> = readableDatabase.rawQuery("SELECT name, why FROM items WHERE state='failed' LIMIT 200", null).use { c -> ArrayList<String>().also { while (c.moveToNext()) it += "${c.getString(0)}: ${c.getString(1)}" } }
}
