package com.slok0066.musify

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors

/**
 * Minimal Android shade/lockscreen update alert backed by the system [JobScheduler]
 * (zero extra Gradle dependencies).
 */
object UpdateCheckNotifier {
    const val CHANNEL_ID = "musify_updates"
    private const val NOTIFICATION_ID = 4001
    private const val JOB_ID = 4002
    private const val PREFS = "musify_update_prefs"
    private const val KEY_ENDPOINT = "endpoint"
    private const val KEY_BUILD = "current_build"
    private const val KEY_VERSION = "current_version"
    private const val KEY_NOTIFIED_BUILD = "last_notified_build"
    private const val KEY_ASKED_PERMISSION = "asked_post_notifications"

    const val EXTRA_OPEN_UPDATE = "open_update"

    fun configure(
        activity: Activity,
        currentVersion: String,
        currentBuild: Int,
        endpoint: String,
    ) {
        val prefs = activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        prefs.edit()
            .putString(KEY_VERSION, currentVersion)
            .putInt(KEY_BUILD, currentBuild)
            .putString(KEY_ENDPOINT, endpoint)
            .apply()

        requestPermissionOnce(activity)
        schedulePeriodicCheck(activity.applicationContext)
    }

    private fun requestPermissionOnce(activity: Activity) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val granted = ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        if (granted) return

        val prefs = activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (prefs.getBoolean(KEY_ASKED_PERMISSION, false)) return
        prefs.edit().putBoolean(KEY_ASKED_PERMISSION, true).apply()
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            4003,
        )
    }

    fun schedulePeriodicCheck(context: Context) {
        val scheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler
            ?: return
        // Avoid resetting the 12h period if already scheduled.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            if (scheduler.getPendingJob(JOB_ID) != null) return
        } else {
            if (scheduler.allPendingJobs.any { it.id == JOB_ID }) return
        }

        val info = JobInfo.Builder(JOB_ID, ComponentName(context, UpdateCheckJobService::class.java))
            .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
            .setPeriodic(12L * 60L * 60L * 1000L)
            .build()
        scheduler.schedule(info)
    }

    fun showIfNew(
        context: Context,
        version: String,
        build: Int,
        force: Boolean = false,
    ) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (!force && prefs.getInt(KEY_NOTIFIED_BUILD, -1) == build) return
        if (!canPostNotifications(context)) return

        ensureChannel(context)
        val launchIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_OPEN_UPDATE, true)
        }
        val pendingIntent = PendingIntent.getActivity(
            context,
            NOTIFICATION_ID,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val cleanVersion = version.removePrefix("v")
        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Musify $cleanVersion is available")
            .setContentText("Tap to update")
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setAutoCancel(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(pendingIntent)
            .build()

        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        manager.notify(NOTIFICATION_ID, notification)
        prefs.edit().putInt(KEY_NOTIFIED_BUILD, build).apply()
    }

    private fun canPostNotifications(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
        return ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "App updates",
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = "Quiet alert when a new version of Musify is ready"
            lockscreenVisibility = NotificationCompat.VISIBILITY_PUBLIC
        }
        manager.createNotificationChannel(channel)
    }

    fun checkEndpointInBackground(context: Context) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val endpoint = prefs.getString(KEY_ENDPOINT, null)
            ?: "https://raw.githubusercontent.com/slok0066/Musify/main/version.json"
        val currentBuild = prefs.getInt(KEY_BUILD, -1)
        val currentVersion = prefs.getString(KEY_VERSION, null) ?: return
        if (currentBuild <= 0) return

        val sep = if (endpoint.contains('?')) '&' else '?'
        val url = URL("$endpoint${sep}t=${System.currentTimeMillis()}")
        val conn = (url.openConnection() as? HttpURLConnection) ?: return
        try {
            conn.connectTimeout = 8000
            conn.readTimeout = 8000
            conn.setRequestProperty("Cache-Control", "no-cache")
            if (conn.responseCode !in 200..299) return
            val body = conn.inputStream.bufferedReader().use { it.readText() }
            val json = JSONObject(body)
            val remoteVersion = json.optString("version", json.optString("tag_name", "")).trim()
            if (remoteVersion.isEmpty()) return
            val remoteBuild = when {
                json.has("build") -> json.optInt("build", currentBuild)
                json.has("build_number") -> json.optInt("build_number", currentBuild)
                else -> currentBuild + 1
            }
            val newer = remoteBuild > currentBuild || compareVersions(remoteVersion, currentVersion) > 0
            if (newer) {
                showIfNew(context, remoteVersion, remoteBuild, force = false)
            }
        } catch (_: Throwable) {
            // Silent degradation when offline.
        } finally {
            conn.disconnect()
        }
    }

    private fun compareVersions(v1: String, v2: String): Int {
        val p1 = v1.removePrefix("v").split('.').mapNotNull { it.toIntOrNull() }
        val p2 = v2.removePrefix("v").split('.').mapNotNull { it.toIntOrNull() }
        val len = maxOf(p1.size, p2.size)
        for (i in 0 until len) {
            val a = if (i < p1.size) p1[i] else 0
            val b = if (i < p2.size) p2[i] else 0
            if (a != b) return a.compareTo(b)
        }
        return 0
    }
}

@SuppressLint("SpecifyJobSchedulerIdRange")
class UpdateCheckJobService : JobService() {
    private val executor = Executors.newSingleThreadExecutor()

    override fun onStartJob(params: JobParameters?): Boolean {
        if (executor.isShutdown) return false
        executor.execute {
            try {
                UpdateCheckNotifier.checkEndpointInBackground(applicationContext)
            } finally {
                jobFinished(params, false)
            }
        }
        return true
    }

    override fun onStopJob(params: JobParameters?): Boolean {
        executor.shutdownNow()
        return true
    }

    override fun onDestroy() {
        executor.shutdownNow()
        super.onDestroy()
    }
}
