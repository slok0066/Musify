package com.slok0066.musify

import android.content.ContentValues
import android.content.Intent
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import com.ryanheise.audioservice.AudioServiceActivity
import com.ryanheise.just_audio.AudioPlayer
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.Executors

/**
 * CRITICAL: extends [AudioServiceActivity], never a plain FlutterActivity.
 *
 * Using FlutterActivity with audio_service causes a fatal crash / blank screen
 * on Android launch because the media notification and foreground service
 * lifecycle cannot bind to the engine.
 */
class MainActivity : AudioServiceActivity() {
    private val remuxExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var updateChannel: MethodChannel? = null
    private var ringtoneHandler: RingtoneHandler? = null
    private var ytPoTokenProvider: YouTubePoTokenProvider? = null
    private var pendingOpenUpdate: Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pendingOpenUpdate = intent?.getBooleanExtra(UpdateCheckNotifier.EXTRA_OPEN_UPDATE, false) == true

        // Register Musify's custom Media3 AudioProcessor factory before any just_audio player boots.
        AudioPlayer.audioProcessorHook = AudioPlayer.AudioProcessorHook {
            arrayOf(Spatial8DAudioProcessor())
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.slok0066.musify/audio_dsp",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "set8DEnabled" -> {
                    Spatial8DDspState.enabled8D = call.argument<Boolean>("enabled") ?: false
                    result.success(null)
                }
                "update8DParameters" -> {
                    call.argument<Double>("orbitSeconds")?.let {
                        Spatial8DDspState.orbitSeconds = it.coerceIn(5.0, 20.0)
                    }
                    call.argument<Double>("reverbMix")?.let {
                        Spatial8DDspState.reverbMix = it.coerceIn(0.0, 0.5)
                    }
                    call.argument<Boolean>("rearLowPass")?.let {
                        Spatial8DDspState.rearLowPassEnabled = it
                    }
                    result.success(null)
                }
                "setEqualizer" -> {
                    val enabled = call.argument<Boolean>("enabled")
                    val gains = call.argument<List<Double>>("gains")
                    Spatial8DDspState.updateEq(enabled, gains)
                    result.success(null)
                }
                "setBassBoost" -> {
                    val boost = call.argument<Double>("boost") ?: 0.0
                    Spatial8DDspState.updateBassBoost(boost)
                    result.success(null)
                }
                "setVisualizerActive" -> {
                    Spatial8DDspState.visualizerActive = call.argument<Boolean>("active") ?: false
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.slok0066.musify/audio_fft",
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                Spatial8DDspState.fftSink = events
            }

            override fun onCancel(arguments: Any?) {
                Spatial8DDspState.fftSink = null
                Spatial8DDspState.visualizerActive = false
            }
        })

        updateChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.slok0066.musify/update_notification",
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "configure" -> {
                        val version = call.argument<String>("version") ?: ""
                        val build = call.argument<Int>("build") ?: 0
                        val endpoint = call.argument<String>("endpoint") ?: ""
                        UpdateCheckNotifier.configure(this, version, build, endpoint)
                        result.success(null)
                    }
                    "show" -> {
                        val version = call.argument<String>("version") ?: ""
                        val build = call.argument<Int>("build") ?: 0
                        val force = call.argument<Boolean>("force") ?: false
                        if (version.isNotEmpty() && build > 0) {
                            UpdateCheckNotifier.showIfNew(this, version, build, force)
                        }
                        result.success(null)
                    }
                    "consumePendingOpen" -> {
                        val pending = pendingOpenUpdate
                        pendingOpenUpdate = false
                        result.success(pending)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.slok0066.musify/canvas_remux",
        ).setMethodCallHandler { call, result ->
            if (call.method != "remuxToMp4") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val inputPath = call.argument<String>("inputPath")
            val outputPath = call.argument<String>("outputPath")
            val maxDurationMs = call.argument<Int>("maxDurationMs") ?: 16000
            if (inputPath.isNullOrEmpty() || outputPath.isNullOrEmpty() || remuxExecutor.isShutdown) {
                result.success(false)
                return@setMethodCallHandler
            }
            remuxExecutor.execute {
                val ok = remuxVideoToMp4(inputPath, outputPath, maxDurationMs.toLong() * 1000L)
                if (!isDestroyed) {
                    mainHandler.post { result.success(ok) }
                }
            }
        }

        val ringtoneChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.slok0066.musify/ringtone",
        )
        val handler = RingtoneHandler(this).also { ringtoneHandler = it }
        ringtoneChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "canWriteSettings" -> result.success(handler.canWriteSettings())
                "openWriteSettings" -> {
                    handler.openWriteSettings()
                    result.success(null)
                }
                "probeDurationMs" -> {
                    val path = call.argument<String>("path") ?: ""
                    if (path.isEmpty()) {
                        result.success(0L)
                    } else {
                        handler.probeDurationMs(path) { durationMs -> result.success(durationMs) }
                    }
                }
                "trimAndSetRingtone" -> {
                    val inputPath = call.argument<String>("inputPath") ?: ""
                    val startMs = (call.argument<Number>("startMs") ?: 0).toLong()
                    val durationMs = (call.argument<Number>("durationMs") ?: 20000).toLong()
                    val title = call.argument<String>("title") ?: "Musify Ringtone"
                    val artist = call.argument<String>("artist") ?: "Musify"
                    if (inputPath.isEmpty()) {
                        result.success(mapOf("ok" to false, "error" to "Missing audio file"))
                    } else {
                        handler.trimAndSetRingtone(inputPath, startMs, durationMs, title, artist) { res ->
                            result.success(res)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.slok0066.musify/backup",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "saveToDownloads" -> {
                    val fileName = call.argument<String>("fileName") ?: ""
                    val folderName = call.argument<String>("folderName") ?: "Musify"
                    val content = call.argument<String>("content") ?: ""
                    if (fileName.isEmpty() || content.isEmpty()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    result.success(saveBackupToDownloads(fileName, folderName, content))
                }
                else -> result.notImplemented()
            }
        }

        val potProvider = YouTubePoTokenProvider(this).also { ytPoTokenProvider = it }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.slok0066.musify/youtube_pot",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "warmUp" -> {
                    potProvider.warmUp()
                    result.success(null)
                }
                "getTokens" -> {
                    val videoId = call.argument<String>("videoId") ?: ""
                    val forceRefresh = call.argument<Boolean>("forceRefresh") ?: false
                    potProvider.getTokens(videoId, forceRefresh) { bundle ->
                        result.success(bundle?.toMap())
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.getBooleanExtra(UpdateCheckNotifier.EXTRA_OPEN_UPDATE, false)) {
            pendingOpenUpdate = false
            updateChannel?.invokeMethod("openUpdate", null)
        }
    }

    private fun saveBackupToDownloads(
        fileName: String,
        folderName: String,
        content: String,
    ): Boolean {
        val bytes = content.toByteArray(Charsets.UTF_8)
        val targets = listOf(
            "${Environment.DIRECTORY_DOWNLOADS}/$folderName",
            Environment.DIRECTORY_DOWNLOADS,
        )
        var savedAny = false
        for (relDir in targets) {
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val values = ContentValues().apply {
                        put(MediaStore.Downloads.DISPLAY_NAME, fileName)
                        put(MediaStore.Downloads.MIME_TYPE, "application/json")
                        put(MediaStore.Downloads.RELATIVE_PATH, relDir)
                        put(MediaStore.Downloads.IS_PENDING, 1)
                    }
                    val uri = contentResolver.insert(
                        MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                        values,
                    ) ?: continue
                    try {
                        val stream = contentResolver.openOutputStream(uri)
                        if (stream == null) {
                            contentResolver.delete(uri, null, null)
                            continue
                        }
                        stream.use { it.write(bytes) }
                        values.clear()
                        values.put(MediaStore.Downloads.IS_PENDING, 0)
                        contentResolver.update(uri, values, null, null)
                        savedAny = true
                    } catch (_: Throwable) {
                        try { contentResolver.delete(uri, null, null) } catch (_: Throwable) {}
                    }
                } else {
                    @Suppress("DEPRECATION")
                    val downloads = Environment.getExternalStoragePublicDirectory(
                        Environment.DIRECTORY_DOWNLOADS,
                    )
                    val dir = if (relDir == Environment.DIRECTORY_DOWNLOADS) {
                        downloads
                    } else {
                        File(downloads, folderName)
                    }
                    if (!dir.exists()) dir.mkdirs()
                    File(dir, fileName).writeBytes(bytes)
                    savedAny = true
                }
            } catch (_: Throwable) {
            }
        }
        return savedAny
    }

    override fun onDestroy() {
        ytPoTokenProvider?.release()
        ytPoTokenProvider = null
        ringtoneHandler?.release()
        ringtoneHandler = null
        remuxExecutor.shutdownNow()
        super.onDestroy()
    }

    /**
     * Losslessly remuxes a raw YouTube DASH fMP4 clip into a standard
     * non-fragmented MP4 (with clean moov/stbl sample table and t=0 timestamps)
     * so ExoPlayer loops it with zero stuttering or buffering stalls.
     */
    private fun remuxVideoToMp4(
        inputPath: String,
        outputPath: String,
        maxDurationUs: Long,
    ): Boolean {
        val outFile = File(outputPath)
        val tmpFile = File("$outputPath.tmp")
        var probe: MediaExtractor? = null
        var extractor: MediaExtractor? = null
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        var writtenFrames = 0

        try {
            // Pass 1: find video track and minimum PTS (prevents negative PTS on B-frames).
            probe = MediaExtractor()
            probe.setDataSource(inputPath)
            var videoTrack = -1
            var format: MediaFormat? = null
            for (i in 0 until probe.trackCount) {
                val f = probe.getTrackFormat(i)
                val mime = f.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("video/")) {
                    videoTrack = i
                    format = f
                    break
                }
            }
            if (videoTrack < 0 || format == null) return false

            probe.selectTrack(videoTrack)
            var seenSync = false
            var minPtsUs = Long.MAX_VALUE
            while (true) {
                val t = probe.sampleTime
                if (t < 0) break
                val isSync = (probe.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0
                if (!seenSync) {
                    if (!isSync) {
                        if (!probe.advance()) break
                        continue
                    }
                    seenSync = true
                }
                if (t < minPtsUs) minPtsUs = t
                if (!probe.advance()) break
            }
            probe.release()
            probe = null
            if (!seenSync || minPtsUs == Long.MAX_VALUE) return false

            // Pass 2: copy compressed H.264 frames into a clean standard MP4 container.
            extractor = MediaExtractor()
            extractor.setDataSource(inputPath)
            extractor.selectTrack(videoTrack)

            outFile.parentFile?.mkdirs()
            if (tmpFile.exists()) tmpFile.delete()

            muxer = MediaMuxer(tmpFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            if (format.containsKey(MediaFormat.KEY_ROTATION)) {
                muxer.setOrientationHint(format.getInteger(MediaFormat.KEY_ROTATION))
            }
            val dstTrack = muxer.addTrack(format)
            muxer.start()
            muxerStarted = true

            val initialCap = if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                maxOf(format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE), 2 * 1024 * 1024)
            } else {
                2 * 1024 * 1024
            }
            var buffer = ByteBuffer.allocate(initialCap)
            val info = MediaCodec.BufferInfo()
            var started = false

            while (true) {
                val rawPts = extractor.sampleTime
                if (rawPts < 0) break
                val isSync = (extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0
                if (!started) {
                    if (!isSync) {
                        if (!extractor.advance()) break
                        continue
                    }
                    started = true
                }

                val pts = maxOf(0L, rawPts - minPtsUs)
                // Stop cleanly on a keyframe boundary once past maxDurationUs.
                if (maxDurationUs > 0 && writtenFrames > 0 && isSync && pts >= maxDurationUs) {
                    break
                }

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    val needed = extractor.sampleSize
                    if (needed > buffer.capacity() && needed <= 8 * 1024 * 1024) {
                        buffer = ByteBuffer.allocate(needed.toInt())
                    }
                }

                var sampleSize: Int
                try {
                    sampleSize = extractor.readSampleData(buffer, 0)
                } catch (_: IllegalArgumentException) {
                    if (buffer.capacity() >= 8 * 1024 * 1024) break
                    buffer = ByteBuffer.allocate(minOf(buffer.capacity() * 2, 8 * 1024 * 1024))
                    sampleSize = extractor.readSampleData(buffer, 0)
                }
                if (sampleSize < 0) break

                info.offset = 0
                info.size = sampleSize
                info.presentationTimeUs = pts
                info.flags = if (isSync) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                muxer.writeSampleData(dstTrack, buffer, info)
                writtenFrames++

                if (!extractor.advance()) break
            }

            if (writtenFrames < 10) return false
            muxer.stop()
            muxerStarted = false
            muxer.release()
            muxer = null

            if (outFile.exists()) outFile.delete()
            return tmpFile.renameTo(outFile)
        } catch (_: Throwable) {
            return false
        } finally {
            try { probe?.release() } catch (_: Throwable) {}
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
}
