package com.etharic.photobridge.phone

import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Uri
import android.os.*
import android.provider.Settings
import android.text.format.DateUtils
import android.view.View
import android.widget.*

/** One page: what is going on, and the one thing that still needs doing. */
class MainActivity : Activity() {
    private val handler = Handler(Looper.getMainLooper())
    private val phone by lazy { Phone.of(this) }
    private lateinit var title: TextView
    private lateinit var facts: TextView
    private lateinit var fix: Button
    private lateinit var now: Button
    private lateinit var failed: Button
    private var asked = false
    /** How opening the invitation went. It stays on the page until it works. */
    private var joining: String? = null

    override fun onCreate(saved: Bundle?) {
        super.onCreate(saved)
        val column = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(64, 96, 64, 64) }
        title = TextView(this).apply { textSize = 28f }
        facts = TextView(this).apply { textSize = 18f; setPadding(0, 32, 0, 48) }
        fix = button("") { step()?.second?.invoke() }
        now = button("Back up now") { BackupJob.now(this); Toast.makeText(this, "Starting", Toast.LENGTH_SHORT).show() }
        failed = button("Files that could not be sent") {
            AlertDialog.Builder(this).setTitle("Could not be sent").setMessage(phone.ledger.failed().joinToString("\n\n")).setPositiveButton("Try again") { _, _ -> phone.ledger.retry(); BackupJob.now(this) }.setNegativeButton("Close", null).show()
        }
        listOf(title, facts, fix, now, failed).forEach(column::addView)
        setContentView(ScrollView(this).apply { addView(column) })
        if (saved == null) invited(intent)
    }
    override fun onNewIntent(i: Intent) { super.onNewIntent(i); invited(i) }
    override fun onResume() { super.onResume(); handler.post(refresh) }
    override fun onPause() { super.onPause(); handler.removeCallbacks(refresh) }

    private fun invited(i: Intent) {
        val link = i.data ?: return
        joining = "Connecting"; draw()
        Thread {
            val wrong = phone.join(link, getSystemService(ConnectivityManager::class.java).activeNetwork)
            handler.post { joining = wrong; draw() }
        }.start()
    }

    /** The first thing that is not right yet, and what its button does. */
    private fun step(): Pair<String, () -> Unit>? = when {
        !phone.paired -> null
        phone.missingPermissions().isNotEmpty() -> "Allow all photos and videos" to {
            // After a "no", Android shows no question any more, so the second try opens the settings page.
            if (!asked) { asked = true; requestPermissions(phone.missingPermissions().toTypedArray(), 1) } else open(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
        }
        !BackupJob.unrestricted(this) -> "Allow backing up in the background" to { open(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS) }
        else -> null
    }
    private fun open(action: String) = startActivity(Intent(action, Uri.parse("package:$packageName")))

    private val refresh = object : Runnable { override fun run() { draw(); handler.postDelayed(this, 2000) } }

    private fun draw() {
        val step = step(); val ready = phone.paired && step == null
        if (ready) BackupJob.schedule(this)
        fix.visibility = if (step != null) View.VISIBLE else View.GONE; fix.text = step?.first
        now.visibility = if (ready) View.VISIBLE else View.GONE
        val bad = phone.ledger.count("state='failed'"); failed.visibility = if (bad > 0) View.VISIBLE else View.GONE
        title.text = when {
            !phone.paired -> "Open your invitation"
            step != null -> "One thing to do"
            phone.problem != null -> phone.problem
            phone.lastContact == 0L -> "Ready"
            else -> "All done"
        }
        facts.text = when {
            !phone.paired -> joining ?: "Tap the Photo Bridge link you were sent."
            step != null -> "Tap the button below and choose Allow."
            else -> listOfNotNull("Photos are sent by themselves while this phone charges on Wi-Fi.",
                "Sent to the Pixel: ${phone.ledger.count("state='received'")}", "New ones waiting: ${phone.ledger.count("state='found' AND backlog=0")}", "Older ones waiting: ${phone.ledger.count("state='found' AND backlog=1")}",
                phone.lastContact.takeIf { it > 0 }?.let { "Last connection: ${DateUtils.getRelativeTimeSpanString(it)}" }).joinToString("\n")
        }
    }
    private fun button(label: String, tap: () -> Unit) = Button(this).apply { text = label; isAllCaps = false; textSize = 18f; setOnClickListener { tap() } }
}
