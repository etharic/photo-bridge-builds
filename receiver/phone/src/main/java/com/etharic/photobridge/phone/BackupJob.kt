package com.etharic.photobridge.phone

import android.app.job.*
import android.content.ComponentName
import android.content.Context
import android.os.PowerManager
import com.etharic.photobridge.Courier
import java.io.FileNotFoundException
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Android runs this by itself about every 15 minutes while the phone charges on Wi-Fi, also after a restart, and stops it
 * when either ends. Everything it needs is in the ledger, so being stopped at any moment is harmless.
 */
class BackupJob : JobService() {
    @Volatile private var stop: AtomicBoolean? = null

    override fun onStartJob(p: JobParameters): Boolean {
        val phone = Phone.of(this); val stopped = AtomicBoolean(); stop = stopped
        if (!phone.paired || !busy.compareAndSet(false, true)) return false
        Thread {
            try { run(phone, p, stopped) } catch (e: Exception) { phone.log("stopped: $e") }
            finally { busy.set(false); if (!stopped.get()) jobFinished(p, false) }
        }.start()
        return true
    }

    override fun onStopJob(p: JobParameters): Boolean { stop?.set(true); return true } // carry on as soon as it charges on Wi-Fi again

    private fun run(phone: Phone, p: JobParameters, stopped: AtomicBoolean) {
        val network = p.network
        if (!phone.allowed(network)) { phone.log("no Wi-Fi that may be used"); return }
        val pixel = phone.pixel(network!!)
        val hello = pixel.ask("GET", "/v1/status") // also tells the Pixel that this phone is well when there is nothing to send
        if (hello.code == 401) { phone.problem = "This phone is no longer paired."; phone.log("refused: not paired"); return }
        if (hello.code != 200) { phone.log("the Pixel did not answer"); return }
        phone.problem = null; phone.lastContact = System.currentTimeMillis()
        val missing = phone.missingPermissions()
        if (missing.isNotEmpty()) { phone.problem = "Photo Bridge may not see all photos."; phone.log("missing: $missing") }
        else {
            val found = phone.scan(); if (found > 0) phone.log("$found new files")
            val older = hello.body.optString("backlog") == "on"; val courier = Courier(pixel, stopped = stopped::get); val skip = HashSet<String>(); var sent = 0
            while (!stopped.get()) {
                val row = phone.ledger.next(false, skip) ?: (if (older) phone.ledger.next(true, skip) else null) ?: break
                val result = try { courier.bring(phone.original(row)) }
                    catch (e: FileNotFoundException) { phone.ledger.set(row.key, "gone"); phone.log("${row.name}: no longer on this phone"); continue }
                    catch (e: Exception) { Courier.Result.Refused(e.message ?: e.javaClass.simpleName) }
                when (result) {
                    Courier.Result.Done -> { phone.ledger.set(row.key, "received"); phone.lastContact = System.currentTimeMillis(); sent++ }
                    is Courier.Result.Later -> { phone.log("${row.name} waits: ${result.why}"); break }
                    is Courier.Result.Refused -> { phone.ledger.trouble(row, result.why); phone.log("${row.name}: ${result.why}"); skip += row.key }
                    Courier.Result.Unpaired -> { phone.problem = "This phone is no longer paired."; break }
                }
            }
            phone.log("sent $sent, ${phone.ledger.count("state='found' AND backlog=0")} new and ${phone.ledger.count("state='found' AND backlog=1")} older ones left" + if (stopped.get()) ", stopped by Android" else "")
        }
        if (!stopped.get()) pixel.ask("POST", "/v1/health", org.json.JSONObject().put("waiting", phone.ledger.count("state='found'")).put("failed", phone.ledger.count("state='failed'")).put("problem", phone.problem ?: "").toString().toByteArray())
        if (!stopped.get()) pixel.ask("POST", "/v1/log", ("${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL}, Android ${android.os.Build.VERSION.RELEASE}, problem: ${phone.problem}\n" + phone.ledger.failed().joinToString("\n") + "\n" + phone.readLog()).takeLast(200_000).toByteArray())
    }

    companion object {
        private val busy = AtomicBoolean()
        fun schedule(c: Context) {
            val jobs = c.getSystemService(JobScheduler::class.java)
            if (jobs.getPendingJob(1) == null) jobs.schedule(job(c, 1).setPeriodic(15 * 60_000L).setPersisted(true).setRequiresCharging(true).build())
        }
        /** Asked for by hand: Wi-Fi is still required, the charger is not. */
        fun now(c: Context) { c.getSystemService(JobScheduler::class.java).schedule(job(c, 2).build()) }
        private fun job(c: Context, id: Int) = JobInfo.Builder(id, ComponentName(c, BackupJob::class.java)).setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED)
        fun unrestricted(c: Context) = c.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(c.packageName)
    }
}
