package com.slok0066.musify

import android.Manifest
import android.app.Activity
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.util.concurrent.Executors

/**
 * Native Android ringtone engine:
 * - Losslessly trims AAC/M4A clips via [MediaExtractor] + [MediaMuxer] in tens of milliseconds
 * - Writes to Android Ringtones [MediaStore] and assigns default ringtone via [RingtoneManager]
 */
class RingtoneHandler(private val activity: Activity) {
    private val worker = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    fun canWriteSettings(): Boolean {
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.System.canWrite(activity)
    }

    fun openWriteSettings() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        if (activity.isFinishing || activity.isDestroyed) return
        val intent = Intent(
            Settings.ACTION_MANAGE_WRITE_SETTINGS,
            Uri.parse("package:${activity.packageName}"),
        ).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        activity.startActivity(intent)
    }

    private fun needsLegacyStoragePermission(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) return false
        return ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.WRITE_EXTERNAL_STORAGE,
        ) != PackageManager.PERMISSION_GRANTED
    }

    private fun requestLegacyStoragePermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) return
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
            REQ_WRITE_STORAGE,
        )
    }

    fun probeDurationMs(path: String, callback: (Long) -> Unit) {
        if (worker.isShutdown) {
            callback(0L)
            return
        }
        worker.execute {
            var extractor: MediaExtractor? = null
            var durationMs = 0L
            try {
                extractor = MediaExtractor()
                extractor.setDataSource(path)
                for (i in 0 until extractor.trackCount) {
                    val fmt = extractor.getTrackFormat(i)
                    val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                    if (mime.startsWith("audio/")) {
                        if (fmt.containsKey(MediaFormat.KEY_DURATION)) {
                            durationMs = fmt.getLong(MediaFormat.KEY_DURATION) / 1000L
                        }
                        break
                    }
                }
            } catch (_: Throwable) {
                durationMs = 0L
            } finally {
                try { extractor?.release() } catch (_: Throwable) {}
            }
            mainHandler.post { callback(durationMs) }
        }
    }

    fun trimAndSetRingtone(
        inputPath: String,
        startMs: Long,
        durationMs: Long,
        title: String,
        artist: String,
        callback: (Map<String, Any?>) -> Unit,
    ) {
        if (!canWriteSettings()) {
            openWriteSettings()
            callback(mapOf("ok" to false, "needsPermission" to true))
            return
        }
        if (needsLegacyStoragePermission()) {
            requestLegacyStoragePermission()
            callback(
                mapOf(
                    "ok" to false,
                    "needsStoragePermission" to true,
                    "error" to "Allow storage permission and tap Set Ringtone again",
                ),
            )
            return
        }

        if (worker.isShutdown) {
            callback(mapOf("ok" to false, "error" to "Ringtone worker shutting down"))
            return
        }
        worker.execute {
            val startedAt = System.currentTimeMillis()
            val trimmedDir = File(activity.cacheDir, "ringtones").apply { mkdirs() }
            val trimmedFile = File(trimmedDir, "tmp_${System.currentTimeMillis()}.m4a")
            val result = try {
                val trimResult = trimAudioToM4a(
                    inputPath = inputPath,
                    outputPath = trimmedFile.absolutePath,
                    startUs = maxOf(0L, startMs) * 1000L,
                    durationUs = durationMs.coerceIn(3000L, 60000L) * 1000L,
                )
                if (!trimResult.ok) {
                    mapOf("ok" to false, "error" to (trimResult.error ?: "Could not trim audio"))
                } else {
                    val ringtoneUri = publishRingtone(
                        context = activity,
                        sourceFile = trimmedFile,
                        title = title,
                        artist = artist,
                        startSec = (maxOf(0L, startMs) / 1000L).toInt(),
                        durationMs = trimResult.writtenDurationMs,
                    )
                    if (ringtoneUri == null) {
                        mapOf("ok" to false, "error" to "Failed to save ringtone to MediaStore")
                    } else {
                        RingtoneManager.setActualDefaultRingtoneUri(
                            activity,
                            RingtoneManager.TYPE_RINGTONE,
                            ringtoneUri,
                        )
                        val elapsedMs = System.currentTimeMillis() - startedAt
                        mapOf(
                            "ok" to true,
                            "title" to title,
                            "elapsedMs" to elapsedMs,
                        )
                    }
                }
            } catch (_: SecurityException) {
                mainHandler.post { openWriteSettings() }
                mapOf("ok" to false, "needsPermission" to true)
            } catch (t: Throwable) {
                mapOf("ok" to false, "error" to (t.message ?: "Failed to set ringtone"))
            } finally {
                try {
                    if (trimmedFile.exists()) trimmedFile.delete()
                } catch (_: Throwable) {}
            }
            mainHandler.post { callback(result) }
        }
    }

    fun release() {
        worker.shutdownNow()
    }

    private data class TrimOutcome(
        val ok: Boolean,
        val writtenDurationMs: Long = 0L,
        val error: String? = null,
    )

    private fun trimAudioToM4a(
        inputPath: String,
        outputPath: String,
        startUs: Long,
        durationUs: Long,
    ): TrimOutcome {
        val outFile = File(outputPath)
        val tmpFile = File("$outputPath.part")
        var extractor: MediaExtractor? = null
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        var writtenFrames = 0

        try {
            extractor = MediaExtractor()
            extractor.setDataSource(inputPath)

            var audioTrack = -1
            var format: MediaFormat? = null
            var mime = ""
            for (i in 0 until extractor.trackCount) {
                val candidate = extractor.getTrackFormat(i)
                val m = candidate.getString(MediaFormat.KEY_MIME) ?: continue
                if (m.startsWith("audio/")) {
                    audioTrack = i
                    format = candidate
                    mime = m
                    break
                }
            }
            if (audioTrack < 0 || format == null) {
                return TrimOutcome(ok = false, error = "No audio track found in source")
            }
            if (!mime.contains("mp4a", ignoreCase = true) &&
                !mime.contains("aac", ignoreCase = true)
            ) {
                return TrimOutcome(ok = false, error = "Unsupported audio format ($mime)")
            }

            val totalUs = if (format.containsKey(MediaFormat.KEY_DURATION)) {
                format.getLong(MediaFormat.KEY_DURATION)
            } else {
                Long.MAX_VALUE
            }
            val safeStartUs = if (totalUs > durationUs) {
                minOf(startUs, totalUs - 2_000_000L)
            } else {
                0L
            }.coerceAtLeast(0L)
            val endUs = safeStartUs + durationUs

            extractor.selectTrack(audioTrack)
            extractor.seekTo(safeStartUs, MediaExtractor.SEEK_TO_CLOSEST_SYNC)

            outFile.parentFile?.mkdirs()
            if (tmpFile.exists()) tmpFile.delete()

            muxer = MediaMuxer(tmpFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            val dstTrack = muxer.addTrack(format)
            muxer.start()
            muxerStarted = true

            val initialCap = if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                maxOf(format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE), 256 * 1024)
            } else {
                256 * 1024
            }
            var buffer = ByteBuffer.allocate(initialCap)
            val info = MediaCodec.BufferInfo()
            var firstPtsUs = -1L
            var lastPtsUs = 0L

            while (true) {
                val rawPts = extractor.sampleTime
                if (rawPts < 0) break
                if (rawPts > endUs && writtenFrames > 0) break

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    val needed = extractor.sampleSize
                    if (needed > buffer.capacity() && needed <= 2 * 1024 * 1024) {
                        buffer = ByteBuffer.allocate(needed.toInt())
                    }
                }

                var sampleSize: Int
                try {
                    sampleSize = extractor.readSampleData(buffer, 0)
                } catch (_: IllegalArgumentException) {
                    if (buffer.capacity() >= 2 * 1024 * 1024) break
                    buffer = ByteBuffer.allocate(minOf(buffer.capacity() * 2, 2 * 1024 * 1024))
                    sampleSize = extractor.readSampleData(buffer, 0)
                }
                if (sampleSize < 0) break

                if (firstPtsUs < 0L) firstPtsUs = rawPts
                val pts = maxOf(0L, rawPts - firstPtsUs)
                lastPtsUs = pts

                info.offset = 0
                info.size = sampleSize
                info.presentationTimeUs = pts
                info.flags = if ((extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0) {
                    MediaCodec.BUFFER_FLAG_KEY_FRAME
                } else {
                    0
                }
                muxer.writeSampleData(dstTrack, buffer, info)
                writtenFrames++

                if (!extractor.advance()) break
            }

            if (writtenFrames < 5) {
                return TrimOutcome(ok = false, error = "Selected range produced no audio frames")
            }

            muxer.stop()
            muxerStarted = false
            muxer.release()
            muxer = null

            if (outFile.exists()) outFile.delete()
            if (!tmpFile.renameTo(outFile)) {
                return TrimOutcome(ok = false, error = "Could not finalize trimmed ringtone")
            }
            return TrimOutcome(
                ok = true,
                writtenDurationMs = maxOf(1000L, lastPtsUs / 1000L),
            )
        } finally {
            try { extractor?.release() } catch (_: Throwable) {}
            if (muxer != null) {
                if (muxerStarted && writtenFrames > 0) {
                    try { muxer.stop() } catch (_: Throwable) {}
                }
                try { muxer.release() } catch (_: Throwable) {}
            }
            if (tmpFile.exists()) {
                try { tmpFile.delete() } catch (_: Throwable) {}
            }
        }
    }

    private fun publishRingtone(
        context: Context,
        sourceFile: File,
        title: String,
        artist: String,
        startSec: Int,
        durationMs: Long,
    ): Uri? {
        val cleanTitle = title.trim().ifEmpty { "Musify Ringtone" }
        val cleanArtist = artist.trim().ifEmpty { "Musify" }
        val slug = cleanTitle.replace(Regex("[^A-Za-z0-9]+"), "_").trim('_').take(36)
            .ifEmpty { "ringtone" }
        val displayName = "Musify_${slug}_${startSec}s.m4a"
        val resolver = context.contentResolver

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val collection = MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            try {
                resolver.delete(
                    collection,
                    "${MediaStore.Audio.Media.DISPLAY_NAME} = ?",
                    arrayOf(displayName),
                )
            } catch (_: Throwable) {}

            val values = ContentValues().apply {
                put(MediaStore.Audio.Media.DISPLAY_NAME, displayName)
                put(MediaStore.Audio.Media.TITLE, "$cleanTitle (${startSec}s)")
                put(MediaStore.Audio.Media.ARTIST, cleanArtist)
                put(MediaStore.Audio.Media.MIME_TYPE, "audio/mp4")
                put(MediaStore.Audio.Media.DURATION, durationMs)
                put(MediaStore.Audio.Media.RELATIVE_PATH, "${Environment.DIRECTORY_RINGTONES}/Musify")
                put(MediaStore.Audio.Media.IS_RINGTONE, 1)
                put(MediaStore.Audio.Media.IS_MUSIC, 0)
                put(MediaStore.Audio.Media.IS_ALARM, 0)
                put(MediaStore.Audio.Media.IS_NOTIFICATION, 0)
                put(MediaStore.Audio.Media.IS_PENDING, 1)
            }

            val itemUri = resolver.insert(collection, values) ?: return null
            try {
                val outStream = resolver.openOutputStream(itemUri)
                if (outStream == null) {
                    try { resolver.delete(itemUri, null, null) } catch (_: Throwable) {}
                    return null
                }
                outStream.use { out ->
                    FileInputStream(sourceFile).use { input -> input.copyTo(out) }
                }
                values.clear()
                values.put(MediaStore.Audio.Media.IS_PENDING, 0)
                resolver.update(itemUri, values, null, null)
                return itemUri
            } catch (t: Throwable) {
                try { resolver.delete(itemUri, null, null) } catch (_: Throwable) {}
                throw t
            }
        } else {
            @Suppress("DEPRECATION")
            val dir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_RINGTONES),
                "Musify",
            ).apply { mkdirs() }
            val destFile = File(dir, displayName)
            FileInputStream(sourceFile).use { input ->
                destFile.outputStream().use { out -> input.copyTo(out) }
            }
            @Suppress("DEPRECATION")
            val dataCol = MediaStore.Audio.Media.DATA
            try {
                resolver.delete(
                    MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                    "$dataCol = ?",
                    arrayOf(destFile.absolutePath),
                )
            } catch (_: Throwable) {}

            val values = ContentValues().apply {
                put(dataCol, destFile.absolutePath)
                put(MediaStore.Audio.Media.DISPLAY_NAME, displayName)
                put(MediaStore.Audio.Media.TITLE, "$cleanTitle (${startSec}s)")
                put(MediaStore.Audio.Media.ARTIST, cleanArtist)
                put(MediaStore.Audio.Media.MIME_TYPE, "audio/mp4")
                put(MediaStore.Audio.Media.SIZE, destFile.length())
                put(MediaStore.Audio.Media.DURATION, durationMs)
                put(MediaStore.Audio.Media.IS_RINGTONE, 1)
                put(MediaStore.Audio.Media.IS_MUSIC, 0)
                put(MediaStore.Audio.Media.IS_ALARM, 0)
                put(MediaStore.Audio.Media.IS_NOTIFICATION, 0)
            }
            return resolver.insert(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, values)
        }
    }

    companion object {
        private const val REQ_WRITE_STORAGE = 4009
    }
}
