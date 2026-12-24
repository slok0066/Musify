# `just_audio` + Media3 `Spatial8DAudioProcessor` Hook Guide

## Why this hook exists
Upstream `just_audio` builds `ExoPlayer` with a stock `DefaultRenderersFactory` and `DefaultAudioSink`, which exposes no API to insert a custom Media3 `AudioProcessor`. Android's platform `Equalizer` (`AudioEffect`) is also limited to ~5 fixed OEM bands and provides neither real-time 8D spatial orbit DSP nor an audio-thread PCM spectrum feed.

To keep `just_audio` as an upstream plugin **and** run custom real-time PCM DSP (10-band parametric EQ, bass boost, 8D orbit/rear-LPF/hall reverb, and 256-point FFT visualization) with zero extra `.aar`/C++ dependencies, Musify vendors a lightly patched copy of `just_audio` locally under `packages/just_audio_android` via `dependency_overrides`.

> **Note on package layout:** As of `just_audio 0.10.6`, upstream bundles its Android implementation directly inside the `just_audio` package (`com.ryanheise.just_audio`), not in a separate `just_audio_android` pub package. Therefore `packages/just_audio_android/pubspec.yaml` declares `name: just_audio` and is wired in the root `pubspec.yaml` under `dependency_overrides`.

---

## Architecture Overview

```
Dart (PlaybackService)
  ├── just_audio AudioPlayer ──▶ ExoPlayer ──▶ DefaultRenderersFactory.buildAudioSink()
  │                                                   │ (calls AudioPlayer.audioProcessorHook)
  │                                                   ▼
  │                                            Spatial8DAudioProcessor (Kotlin BaseAudioProcessor)
  │                                              ├─ 10-band Peaking EQ (31 Hz .. 16 kHz, Q=1.0)
  │                                              ├─ Bass Boost Low-Shelf (95 Hz)
  │                                              ├─ 8D Orbit Pan + Haas ITD + Rear LPF (3.2–16 kHz) + Hall Reverb
  │                                              └─ 256-pt Radix-2 FFT ──▶ EventChannel("com.slok0066.musify/audio_fft")
  │
  └── MethodChannel("com.slok0066.musify/audio_dsp") ──▶ Spatial8DDspState (@Volatile lock-free params)
```

- **Every `AudioPlayer` instance** (including the secondary crossfade player) receives its own `Spatial8DAudioProcessor` instance via `AudioPlayer.audioProcessorHook.createAudioProcessors()`, so per-player biquad/delay/reverb states never collide during crossfades.
- **All live DSP knobs** live in `Spatial8DDspState` (`@Volatile` fields + atomic EQ coefficient snapshots), updated asynchronously via `MethodChannel("com.slok0066.musify/audio_dsp")` with zero audio-thread blocking.
- **Zero-copy fast path:** When 8D, EQ, Bass Boost, and the FFT visualizer are all off (and 8D wet envelope has finished its 350 ms fade-out), `queueInput()` performs a direct `ByteBuffer` pass-through.

---

## Exact Patched Files & Lines

All Kotlin DSP logic lives in app code (`android/app/src/main/kotlin/com/musify/musify/`):
- `Spatial8DAudioProcessor.kt` — `Spatial8DDspState` + `Spatial8DAudioProcessor` (`BaseAudioProcessor`)
- `MainActivity.kt` — registers `AudioPlayer.audioProcessorHook`, `com.slok0066.musify/audio_dsp`, and `com.slok0066.musify/audio_fft`
- `android/app/build.gradle.kts` — adds `implementation("androidx.media3:media3-common:1.9.2")` and `implementation("androidx.media3:media3-exoplayer:1.9.2")` so Kotlin app code compiles directly against `BaseAudioProcessor` and `AudioPlayer` (`MetadataOutput` supertype)

Inside **`packages/just_audio_android`**, **only one file** is modified:
`packages/just_audio_android/android/src/main/java/com/ryanheise/just_audio/AudioPlayer.java`

1. **Lines 12–14** — Import Media3 audio sink/processor APIs:
   ```java
   import androidx.media3.common.audio.AudioProcessor;
   import androidx.media3.exoplayer.audio.AudioSink;
   import androidx.media3.exoplayer.audio.DefaultAudioSink;
   ```
2. **Lines 79–85** — Add static hook interface & holder on `AudioPlayer`:
   ```java
   public interface AudioProcessorHook {
       AudioProcessor[] createAudioProcessors();
   }

   public static volatile AudioProcessorHook audioProcessorHook;
   ```
3. **Lines 790–815** — Inside `ensurePlayerInitialized()`, override `DefaultRenderersFactory.buildAudioSink(...)`:
   ```java
   DefaultRenderersFactory defaultFactory = new DefaultRenderersFactory(context) {
       @Override
       protected AudioSink buildAudioSink(
           Context context,
           boolean enableFloatOutput,
           boolean enableAudioTrackPlaybackParams
       ) {
           DefaultAudioSink.Builder sinkBuilder = new DefaultAudioSink.Builder(context)
               .setEnableFloatOutput(enableFloatOutput)
               .setEnableAudioTrackPlaybackParams(enableAudioTrackPlaybackParams);
           AudioProcessorHook hook = audioProcessorHook;
           if (hook != null) {
               AudioProcessor[] processors = hook.createAudioProcessors();
               if (processors != null && processors.length > 0) {
                   sinkBuilder.setAudioProcessors(processors);
               }
           }
           return sinkBuilder.build();
       }
   };
   ```

---

## Re-applying the Hook After Upgrading `just_audio`, Flutter, or Media3

1. **Bump version in `pubspec.yaml`** (or resolve the new `just_audio` version into `.pub-cache` by temporarily commenting out `dependency_overrides.just_audio` and running `flutter pub get`).
2. **Copy the new plugin version into `packages/just_audio_android`** (replacing old contents):
   ```powershell
   $ver = "<NEW_VERSION>"
   Remove-Item -Recurse -Force packages\just_audio_android
   Copy-Item -Recurse -Force "$env:LOCALAPPDATA\Pub\Cache\hosted\pub.dev\just_audio-$ver" packages\just_audio_android
   ```
   *(If a future `just_audio` release splits Android into a separate `just_audio_android` federated package, copy `just_audio_android-<ver>` instead and override `just_audio_android:` in `pubspec.yaml`.)*
3. **Re-apply the 3 edits to `AudioPlayer.java`:**
   - Add the 3 imports (`AudioProcessor`, `AudioSink`, `DefaultAudioSink`) using the package namespace of that Media3 version (`androidx.media3.*`).
   - Add `AudioProcessorHook` interface and `public static volatile AudioProcessorHook audioProcessorHook;`.
   - Inside `ensurePlayerInitialized()`, override `buildAudioSink(...)` on `DefaultRenderersFactory` to call `audioProcessorHook.createAudioProcessors()` and pass the result to `DefaultAudioSink.Builder.setAudioProcessors(...)`.
4. **Check Media3 version alignment (if upgrading `video_player` or Media3):**
   - Check `packages/just_audio_android/android/build.gradle.kts` (`exoplayerVersion`) vs `video_player_android` (`exoplayerVersion`) and update `androidx.media3:media3-common:<version>` and `androidx.media3:media3-exoplayer:<version>` in `android/app/build.gradle.kts` to match the highest Media3 version in the dependency graph.
   - Verify `DefaultRenderersFactory.buildAudioSink(...)` signature did not gain parameters in the new Media3 release (in Media3 1.4.x–1.9.x it is `buildAudioSink(Context, boolean enableFloatOutput, boolean enableAudioTrackPlaybackParams)`).
5. **Restore `dependency_overrides` in `pubspec.yaml`** and verify:
   ```powershell
   flutter pub get
   dart analyze
   flutter test
   ```
