package com.musify.musify

import android.os.Handler
import android.os.Looper
import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor.AudioFormat
import androidx.media3.common.audio.AudioProcessor.UnhandledAudioFormatException
import androidx.media3.common.audio.BaseAudioProcessor
import io.flutter.plugin.common.EventChannel
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.ln
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sin
import kotlin.math.sqrt
import kotlin.math.tanh

/**
 * Shared live DSP parameters controlled over MethodChannel/EventChannel from Dart
 * and read lock-free on Media3's audio rendering thread.
 */
object Spatial8DDspState {
    val eqFrequencies = doubleArrayOf(
        31.0, 63.0, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0,
    )

    @Volatile var enabled8D: Boolean = false
    @Volatile var orbitSeconds: Double = 10.0
    @Volatile var reverbMix: Double = 0.24
    @Volatile var rearLowPassEnabled: Boolean = true

    @Volatile var eqEnabled: Boolean = false
    @Volatile var eqGains: FloatArray = FloatArray(10) { 1.0f }
    @Volatile var bassBoost: Float = 0.0f
    @Volatile var eqVersion: Int = 1

    @Volatile var visualizerActive: Boolean = false
    @Volatile var fftSink: EventChannel.EventSink? = null
    @Volatile var lastFftEmitMs: Long = 0L

    val mainHandler = Handler(Looper.getMainLooper())
    private val orbitAnchorNs = System.nanoTime()

    fun currentOrbitRadians(): Double {
        val period = orbitSeconds.coerceIn(5.0, 20.0)
        val elapsedSec = (System.nanoTime() - orbitAnchorNs) / 1_000_000_000.0
        return (2.0 * PI * elapsedSec) / period
    }

    fun updateEq(enabled: Boolean?, gains: List<Double>?) {
        if (enabled != null) eqEnabled = enabled
        if (gains != null && gains.size == 10) {
            val copy = FloatArray(10) { i -> gains[i].toFloat().coerceIn(0.0f, 4.0f) }
            eqGains = copy
        }
        eqVersion++
    }

    fun updateBassBoost(boost: Double) {
        bassBoost = boost.toFloat().coerceIn(0.0f, 4.0f)
        eqVersion++
    }

    fun emitFftIfDue(binsDb: FloatArray) {
        val sink = fftSink ?: return
        if (!visualizerActive) return
        val now = android.os.SystemClock.uptimeMillis()
        if (now - lastFftEmitMs < 32L) return
        lastFftEmitMs = now
        val payload = binsDb.copyOf()
        mainHandler.post {
            if (visualizerActive && fftSink === sink) {
                sink.success(payload)
            }
        }
    }
}

/**
 * Real-time Media3 [BaseAudioProcessor] implementing:
 * - 10-band parametric EQ + Bass Boost
 * - 8D spatial audio (orbit panning, Haas ITD ear delay, dynamic 3.2-16 kHz rear LPF, hall reverb)
 * - Optional 256-point Radix-2 FFT spectrum feed for Flutter [FftVisualizer]
 */
class Spatial8DAudioProcessor : BaseAudioProcessor() {

    private data class BiquadCoeffs(
        var b0: Float,
        var b1: Float,
        var b2: Float,
        var a1: Float,
        var a2: Float,
    )

    private var activeFormat: AudioFormat = AudioFormat.NOT_SET
    private var sampleRate: Int = 44100
    private var channels: Int = 2
    private var isFloatPcm: Boolean = false

    // Smoothly ramped wet mix (0..1) so toggling 8D never clicks.
    private var wet8DEnvelope: Float = if (Spatial8DDspState.enabled8D) 1.0f else 0.0f
    private var orbitPhaseRad: Double = Spatial8DDspState.currentOrbitRadians()

    // Biquad filter states: [0..9] = 10 EQ bands, [10] = bass shelf, [11] = rear low-pass.
    private val eqZ1L = FloatArray(12)
    private val eqZ2L = FloatArray(12)
    private val eqZ1R = FloatArray(12)
    private val eqZ2R = FloatArray(12)

    private var cachedEqVersion: Int = -1
    private var cachedEqSampleRate: Int = -1
    private val eqCoeffs = AtomicReference<Array<BiquadCoeffs>?>(null)
    private var bassCoeffs: BiquadCoeffs = BiquadCoeffs(1f, 0f, 0f, 0f, 0f)
    private var lpfCoeffs: BiquadCoeffs = BiquadCoeffs(1f, 0f, 0f, 0f, 0f)

    // Micro Haas ITD delay buffer for binaural depth (~up to 2 ms).
    private var itdBufferL = FloatArray(128)
    private var itdBufferR = FloatArray(128)
    private var itdIdx = 0

    // 4-comb + 2-allpass Freeverb-style stereo hall reverb buffers (tuned for 44.1/48k).
    private val combDelaysL = intArrayOf(1116, 1188, 1277, 1356)
    private val combDelaysR = intArrayOf(1139, 1211, 1300, 1379)
    private val allpassDelaysL = intArrayOf(556, 441)
    private val allpassDelaysR = intArrayOf(579, 464)

    private var combBufL = Array(4) { i -> FloatArray(combDelaysL[i] * 2) }
    private var combBufR = Array(4) { i -> FloatArray(combDelaysR[i] * 2) }
    private val combIdxL = IntArray(4)
    private val combIdxR = IntArray(4)
    private val combFilterL = FloatArray(4)
    private val combFilterR = FloatArray(4)

    private var apBufL = Array(2) { i -> FloatArray(allpassDelaysL[i] * 2) }
    private var apBufR = Array(2) { i -> FloatArray(allpassDelaysR[i] * 2) }
    private val apIdxL = IntArray(2)
    private val apIdxR = IntArray(2)

    // Scaled delay lengths matching actual sample rate.
    private val scaledCombL = IntArray(4) { combDelaysL[it] }
    private val scaledCombR = IntArray(4) { combDelaysR[it] }
    private val scaledApL = IntArray(2) { allpassDelaysL[it] }
    private val scaledApR = IntArray(2) { allpassDelaysR[it] }

    // 256-point Radix-2 FFT workspace.
    private val fftRing = FloatArray(FFT_SIZE)
    private var fftWritePos = 0
    private var fftSamplesSinceEmit = 0
    private val fftReal = DoubleArray(FFT_SIZE)
    private val fftImag = DoubleArray(FFT_SIZE)
    private val fftSmoothDb = FloatArray(FFT_SIZE / 2) { -90.0f }

    override fun isActive(): Boolean {
        return activeFormat != AudioFormat.NOT_SET
    }

    @Throws(UnhandledAudioFormatException::class)
    override fun onConfigure(inputAudioFormat: AudioFormat): AudioFormat {
        val encodingOk =
            inputAudioFormat.encoding == C.ENCODING_PCM_16BIT ||
                inputAudioFormat.encoding == C.ENCODING_PCM_FLOAT
        val channelsOk = inputAudioFormat.channelCount in 1..2
        if (!encodingOk || !channelsOk) {
            activeFormat = AudioFormat.NOT_SET
            throw UnhandledAudioFormatException(inputAudioFormat)
        }
        activeFormat = inputAudioFormat
        sampleRate = max(8000, inputAudioFormat.sampleRate)
        channels = inputAudioFormat.channelCount
        isFloatPcm = inputAudioFormat.encoding == C.ENCODING_PCM_FLOAT
        resizeDelayLines(sampleRate)
        rebuildEqAndBassIfNeeded(force = true)
        return inputAudioFormat
    }

    override fun queueInput(inputBuffer: ByteBuffer) {
        val remaining = inputBuffer.remaining()
        if (remaining <= 0) return

        val out = replaceOutputBuffer(remaining).order(ByteOrder.nativeOrder())
        val inBuf = inputBuffer.order(ByteOrder.nativeOrder())

        rebuildEqAndBassIfNeeded(force = false)

        val eqOn = Spatial8DDspState.eqEnabled
        val bands = if (eqOn) eqCoeffs.get() else null
        val bassOn = Spatial8DDspState.bassBoost > 0.01f
        val want8D = Spatial8DDspState.enabled8D
        val reverbMix = Spatial8DDspState.reverbMix.toFloat().coerceIn(0.0f, 0.5f)
        val rearLpfOn = Spatial8DDspState.rearLowPassEnabled
        val vizOn = Spatial8DDspState.visualizerActive

        // Fast memcpy bypass when every DSP feature and visualizer is off.
        if (!eqOn && !bassOn && !want8D && wet8DEnvelope < 0.0005f && !vizOn) {
            wet8DEnvelope = 0.0f
            out.put(inBuf)
            out.flip()
            return
        }

        val bytesPerSample = if (isFloatPcm) 4 else 2
        val frameCount = remaining / (bytesPerSample * channels)
        val envStep = 1.0f / max(1f, sampleRate * 0.35f)
        val periodSec = Spatial8DDspState.orbitSeconds.coerceIn(5.0, 20.0)
        val phaseStep = (2.0 * PI) / (periodSec * sampleRate)

        // Keep orbit synchronized with global clock on resume/seek without jumps on long streams.
        if (want8D && wet8DEnvelope < 0.01f) {
            orbitPhaseRad = Spatial8DDspState.currentOrbitRadians()
        }

        var lpfSampleCounter = 0
        var panGainL = 1.0f
        var panGainR = 1.0f
        var delayL = 0
        var delayR = 0
        val maxItdSamples = ((sampleRate * 0.00034).toInt()).coerceIn(1, 32)

        for (i in 0 until frameCount) {
            var left: Float
            var right: Float
            if (isFloatPcm) {
                left = inBuf.getFloat()
                right = if (channels == 2) inBuf.getFloat() else left
            } else {
                left = inBuf.getShort() / 32768.0f
                right = if (channels == 2) inBuf.getShort() / 32768.0f else left
            }

            // 1. 10-band Parametric EQ
            if (bands != null) {
                for (b in 0 until 10) {
                    val c = bands[b]
                    left = applyBiquadL(b, left, c)
                    right = applyBiquadR(b, right, c)
                }
            }

            // 2. Low-shelf Bass Boost
            if (bassOn) {
                val c = bassCoeffs
                left = applyBiquadL(10, left, c)
                right = applyBiquadR(10, right, c)
            }

            // 3. 8D Spatial Orbit + Rear Low-Pass + Hall Reverb
            if (want8D) {
                if (wet8DEnvelope < 1.0f) wet8DEnvelope = min(1.0f, wet8DEnvelope + envStep)
            } else {
                if (wet8DEnvelope > 0.0f) wet8DEnvelope = max(0.0f, wet8DEnvelope - envStep)
            }

            val wet8D = wet8DEnvelope
            if (wet8D > 0.0005f) {
                orbitPhaseRad += phaseStep
                if (orbitPhaseRad > 2.0 * PI) orbitPhaseRad -= 2.0 * PI

                if ((lpfSampleCounter and 63) == 0) {
                    val sinT = sin(orbitPhaseRad).toFloat()
                    val cosT = cos(orbitPhaseRad).toFloat()
                    val pan = 0.85f * sinT // -0.85 .. +0.85

                    // Constant-power stereo pan + slight rear attenuation for depth.
                    val angle = (pan + 1.0f) * (PI.toFloat() * 0.25f)
                    val rearDepth = 0.90f + 0.10f * ((cosT + 1.0f) * 0.5f)
                    panGainL = cos(angle) * 1.4142f * rearDepth
                    panGainR = sin(angle) * 1.4142f * rearDepth

                    val itd = (abs(sinT) * maxItdSamples).toInt()
                    if (sinT >= 0f) {
                        delayL = itd
                        delayR = 0
                    } else {
                        delayL = 0
                        delayR = itd
                    }

                    if (rearLpfOn) {
                        val frontFactor = ((cosT + 1.0f) * 0.5f).toDouble()
                        val cutoff = 3200.0 + (12800.0 * frontFactor)
                        updateLowPassInto(cutoff, sampleRate.toDouble(), lpfCoeffs)
                    }
                }
                lpfSampleCounter++

                // Micro Haas ear arrival delay for headphone localization.
                val mask = itdBufferL.size - 1
                itdBufferL[itdIdx] = left
                itdBufferR[itdIdx] = right
                val delayedL = itdBufferL[(itdIdx - delayL) and mask]
                val delayedR = itdBufferR[(itdIdx - delayR) and mask]
                itdIdx = (itdIdx + 1) and mask

                // Keep a tiny center bleed so mono/hard-panned vocals never disappear cleanly in one ear.
                val spL = delayedL * panGainL * 0.92f + delayedR * panGainL * 0.08f
                val spR = delayedR * panGainR * 0.92f + delayedL * panGainR * 0.08f

                val filtL = if (rearLpfOn) applyBiquadL(11, spL, lpfCoeffs) else spL
                val filtR = if (rearLpfOn) applyBiquadR(11, spR, lpfCoeffs) else spR

                // Stereo Schroeder/Freeverb hall reverb.
                val inputMix = (filtL + filtR) * 0.015f
                val revL = processReverbL(inputMix)
                val revR = processReverbR(inputMix)

                val dry = 1.0f - (reverbMix * wet8D * 0.35f)
                val wetRev = reverbMix * wet8D * 1.4f
                val procL = filtL * dry + revL * wetRev
                val procR = filtR * dry + revR * wetRev

                left = left * (1.0f - wet8D) + procL * wet8D
                right = right * (1.0f - wet8D) + procR * wet8D
            }

            // Soft limiter & NaN guard so one bad sample can never mute the filter chain.
            left = if (left.isFinite()) softLimit(left) else 0f
            right = if (right.isFinite()) softLimit(right) else 0f

            // 4. Visualizer FFT ring accumulation (only while UI listens).
            if (vizOn) {
                val mono = (left + right) * 0.5f
                fftRing[fftWritePos] = mono
                fftWritePos = (fftWritePos + 1) and (FFT_SIZE - 1)
                fftSamplesSinceEmit++
                if (fftSamplesSinceEmit >= FFT_SIZE) {
                    fftSamplesSinceEmit = 0
                    val nowMs = android.os.SystemClock.uptimeMillis()
                    if (nowMs - Spatial8DDspState.lastFftEmitMs >= 32L) {
                        computeAndEmitFft()
                    }
                }
            }

            if (isFloatPcm) {
                out.putFloat(left)
                if (channels == 2) out.putFloat(right)
            } else {
                out.putShort((left.coerceIn(-1.0f, 1.0f) * 32767.0f).toInt().toShort())
                if (channels == 2) {
                    out.putShort((right.coerceIn(-1.0f, 1.0f) * 32767.0f).toInt().toShort())
                }
            }
        }

        if (inBuf.hasRemaining()) {
            inBuf.position(inBuf.limit())
        }
        out.flip()
    }

    @Suppress("OVERRIDE_DEPRECATION")
    override fun onFlush() {
        eqZ1L.fill(0f)
        eqZ2L.fill(0f)
        eqZ1R.fill(0f)
        eqZ2R.fill(0f)
        itdBufferL.fill(0f)
        itdBufferR.fill(0f)
        combFilterL.fill(0f)
        combFilterR.fill(0f)
        for (b in combBufL) b.fill(0f)
        for (b in combBufR) b.fill(0f)
        for (b in apBufL) b.fill(0f)
        for (b in apBufR) b.fill(0f)
    }

    override fun onReset() {
        onFlush()
        activeFormat = AudioFormat.NOT_SET
    }

    private fun softLimit(x: Float): Float {
        if (x > 0.92f || x < -0.92f) {
            return tanh(x * 0.95).toFloat()
        }
        return x
    }

    private fun applyBiquadL(idx: Int, x: Float, c: BiquadCoeffs): Float {
        val y = c.b0 * x + eqZ1L[idx]
        if (!y.isFinite()) {
            eqZ1L[idx] = 0f
            eqZ2L[idx] = 0f
            return 0f
        }
        eqZ1L[idx] = c.b1 * x - c.a1 * y + eqZ2L[idx]
        eqZ2L[idx] = c.b2 * x - c.a2 * y
        return y
    }

    private fun applyBiquadR(idx: Int, x: Float, c: BiquadCoeffs): Float {
        val y = c.b0 * x + eqZ1R[idx]
        if (!y.isFinite()) {
            eqZ1R[idx] = 0f
            eqZ2R[idx] = 0f
            return 0f
        }
        eqZ1R[idx] = c.b1 * x - c.a1 * y + eqZ2R[idx]
        eqZ2R[idx] = c.b2 * x - c.a2 * y
        return y
    }

    private fun processReverbL(input: Float): Float {
        var out = 0f
        val damp = 0.50f
        val damp1 = 1.0f - damp
        val feedback = 0.72f * 0.28f + 0.70f // Freeverb roomSize 0.72 scaling
        for (i in 0 until 4) {
            val buf = combBufL[i]
            val idx = combIdxL[i]
            val y = buf[idx]
            combFilterL[i] = y * damp1 + combFilterL[i] * damp
            buf[idx] = input + combFilterL[i] * feedback
            combIdxL[i] = (idx + 1) % scaledCombL[i]
            out += y
        }
        for (i in 0 until 2) {
            val buf = apBufL[i]
            val idx = apIdxL[i]
            val bufOut = buf[idx]
            buf[idx] = out + bufOut * 0.5f
            apIdxL[i] = (idx + 1) % scaledApL[i]
            out = bufOut - out
        }
        return out
    }

    private fun processReverbR(input: Float): Float {
        var out = 0f
        val damp = 0.50f
        val damp1 = 1.0f - damp
        val feedback = 0.72f * 0.28f + 0.70f
        for (i in 0 until 4) {
            val buf = combBufR[i]
            val idx = combIdxR[i]
            val y = buf[idx]
            combFilterR[i] = y * damp1 + combFilterR[i] * damp
            buf[idx] = input + combFilterR[i] * feedback
            combIdxR[i] = (idx + 1) % scaledCombR[i]
            out += y
        }
        for (i in 0 until 2) {
            val buf = apBufR[i]
            val idx = apIdxR[i]
            val bufOut = buf[idx]
            buf[idx] = out + bufOut * 0.5f
            apIdxR[i] = (idx + 1) % scaledApR[i]
            out = bufOut - out
        }
        return out
    }

    private fun resizeDelayLines(sr: Int) {
        val scale = sr.toDouble() / 44100.0
        for (i in 0 until 4) {
            scaledCombL[i] = max(16, (combDelaysL[i] * scale).toInt())
            scaledCombR[i] = max(16, (combDelaysR[i] * scale).toInt())
            combBufL[i] = FloatArray(scaledCombL[i])
            combBufR[i] = FloatArray(scaledCombR[i])
            combIdxL[i] = 0
            combIdxR[i] = 0
        }
        for (i in 0 until 2) {
            scaledApL[i] = max(16, (allpassDelaysL[i] * scale).toInt())
            scaledApR[i] = max(16, (allpassDelaysR[i] * scale).toInt())
            apBufL[i] = FloatArray(scaledApL[i])
            apBufR[i] = FloatArray(scaledApR[i])
            apIdxL[i] = 0
            apIdxR[i] = 0
        }
    }

    private fun rebuildEqAndBassIfNeeded(force: Boolean) {
        val ver = Spatial8DDspState.eqVersion
        if (!force && ver == cachedEqVersion && sampleRate == cachedEqSampleRate) return
        cachedEqVersion = ver
        cachedEqSampleRate = sampleRate

        val sr = sampleRate.toDouble()
        val gains = Spatial8DDspState.eqGains
        val list = Array(10) { i ->
            val gainLinear = gains[i].coerceIn(0.05f, 4.0f).toDouble()
            val db = (20.0 * log10(gainLinear)).coerceIn(-18.0, 12.0)
            computePeakingEq(Spatial8DDspState.eqFrequencies[i], sr, q = 1.0, dbGain = db)
        }
        eqCoeffs.set(list)

        val bassDb = (Spatial8DDspState.bassBoost.coerceIn(0.0f, 4.0f) * 3.5).coerceIn(0.0, 14.0)
        bassCoeffs = computeLowShelf(95.0, sr, slope = 0.75, dbGain = bassDb)
        lpfCoeffs = computeLowPass(16000.0, sr)
    }

    private fun updateLowPassInto(freq: Double, sr: Double, target: BiquadCoeffs) {
        val f = freq.coerceIn(200.0, sr * 0.45)
        val w0 = 2.0 * PI * f / sr
        val cosW0 = cos(w0)
        val alpha = sin(w0) / (2.0 * 0.7071)
        val a0 = 1.0 + alpha
        target.b0 = (((1.0 - cosW0) * 0.5) / a0).toFloat()
        target.b1 = ((1.0 - cosW0) / a0).toFloat()
        target.b2 = (((1.0 - cosW0) * 0.5) / a0).toFloat()
        target.a1 = ((-2.0 * cosW0) / a0).toFloat()
        target.a2 = ((1.0 - alpha) / a0).toFloat()
    }

    private fun computePeakingEq(freq: Double, sr: Double, q: Double, dbGain: Double): BiquadCoeffs {
        if (abs(dbGain) < 0.05 || freq >= sr * 0.48) {
            return BiquadCoeffs(1f, 0f, 0f, 0f, 0f)
        }
        val a = 10.0.pow(dbGain / 40.0)
        val w0 = 2.0 * PI * freq / sr
        val alpha = sin(w0) / (2.0 * q)
        val cosW0 = cos(w0)
        val a0 = 1.0 + alpha / a
        return BiquadCoeffs(
            b0 = ((1.0 + alpha * a) / a0).toFloat(),
            b1 = ((-2.0 * cosW0) / a0).toFloat(),
            b2 = ((1.0 - alpha * a) / a0).toFloat(),
            a1 = ((-2.0 * cosW0) / a0).toFloat(),
            a2 = ((1.0 - alpha / a) / a0).toFloat(),
        )
    }

    private fun computeLowShelf(freq: Double, sr: Double, slope: Double, dbGain: Double): BiquadCoeffs {
        if (abs(dbGain) < 0.05) {
            return BiquadCoeffs(1f, 0f, 0f, 0f, 0f)
        }
        val a = 10.0.pow(dbGain / 40.0)
        val w0 = 2.0 * PI * freq / sr
        val cosW0 = cos(w0)
        val sinW0 = sin(w0)
        val alpha = (sinW0 / 2.0) * sqrt((a + 1.0 / a) * (1.0 / slope - 1.0) + 2.0)
        val twoSqrtAAlpha = 2.0 * sqrt(a) * alpha
        val a0 = (a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha
        return BiquadCoeffs(
            b0 = (a * ((a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha) / a0).toFloat(),
            b1 = (2.0 * a * ((a - 1.0) - (a + 1.0) * cosW0) / a0).toFloat(),
            b2 = (a * ((a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha) / a0).toFloat(),
            a1 = (-2.0 * ((a - 1.0) + (a + 1.0) * cosW0) / a0).toFloat(),
            a2 = (((a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha) / a0).toFloat(),
        )
    }

    private fun computeLowPass(freq: Double, sr: Double): BiquadCoeffs {
        val f = freq.coerceIn(200.0, sr * 0.45)
        val w0 = 2.0 * PI * f / sr
        val cosW0 = cos(w0)
        val alpha = sin(w0) / (2.0 * 0.7071)
        val a0 = 1.0 + alpha
        return BiquadCoeffs(
            b0 = (((1.0 - cosW0) * 0.5) / a0).toFloat(),
            b1 = ((1.0 - cosW0) / a0).toFloat(),
            b2 = (((1.0 - cosW0) * 0.5) / a0).toFloat(),
            a1 = ((-2.0 * cosW0) / a0).toFloat(),
            a2 = ((1.0 - alpha) / a0).toFloat(),
        )
    }

    private fun computeAndEmitFft() {
        val n = FFT_SIZE
        val half = n / 2
        // Copy ring chronologically with Hann window.
        for (i in 0 until n) {
            val sample = fftRing[(fftWritePos + i) and (n - 1)].toDouble()
            fftReal[i] = sample * HANN[i]
            fftImag[i] = 0.0
        }

        // Bit-reversal permutation.
        var j = 0
        for (i in 1 until n) {
            var bit = n shr 1
            while ((j and bit) != 0) {
                j = j xor bit
                bit = bit shr 1
            }
            j = j xor bit
            if (i < j) {
                val tr = fftReal[i]
                fftReal[i] = fftReal[j]
                fftReal[j] = tr
            }
        }

        // Radix-2 Cooley-Tukey butterflies.
        var len = 2
        while (len <= n) {
            val ang = -2.0 * PI / len
            val wLenR = cos(ang)
            val wLenI = sin(ang)
            var i = 0
            while (i < n) {
                var wR = 1.0
                var wI = 0.0
                for (k in 0 until (len shr 1)) {
                    val uR = fftReal[i + k]
                    val uI = fftImag[i + k]
                    val vR = fftReal[i + k + (len shr 1)] * wR - fftImag[i + k + (len shr 1)] * wI
                    val vI = fftReal[i + k + (len shr 1)] * wI + fftImag[i + k + (len shr 1)] * wR
                    fftReal[i + k] = uR + vR
                    fftImag[i + k] = uI + vI
                    fftReal[i + k + (len shr 1)] = uR - vR
                    fftImag[i + k + (len shr 1)] = uI - vI
                    val nextWR = wR * wLenR - wI * wLenI
                    wI = wR * wLenI + wI * wLenR
                    wR = nextWR
                }
                i += len
            }
            len = len shl 1
        }

        // Normalize magnitudes to dB (-90..0) with 0.75 smoothing (matching SoLoud's analyser).
        val normScale = 2.0 / (n * 0.5)
        for (bin in 0 until half) {
            val mag = sqrt(fftReal[bin] * fftReal[bin] + fftImag[bin] * fftImag[bin]) * normScale
            val db = if (mag > 1e-5) (20.0 * ln(mag) / LN10).coerceIn(-90.0, 0.0) else -90.0
            fftSmoothDb[bin] = (fftSmoothDb[bin] * 0.55f + db.toFloat() * 0.45f)
        }

        Spatial8DDspState.emitFftIfDue(fftSmoothDb)
    }

    companion object {
        private const val FFT_SIZE = 256
        private val LN10 = ln(10.0)
        private val HANN = DoubleArray(FFT_SIZE) { i ->
            0.5 * (1.0 - cos(2.0 * PI * i / (FFT_SIZE - 1)))
        }
    }
}
