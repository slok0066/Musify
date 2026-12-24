<div align="center">

<img src="assets/icon/app_icon.png" alt="Musify app icon" width="112" />

<h1>Musify</h1>

<p><strong>A complete, ad-free Android music player.</strong><br />
YouTube &amp; JioSaavn 320 kbps streaming · offline vault · real-time Kotlin 8D spatial DSP · Swiss-minimalist UI.</p>

<p>
  <a href="https://github.com/slok0066/Musify/releases/latest"><img src="https://img.shields.io/github/v/release/slok0066/Musify?style=flat-square&amp;label=release&amp;color=0A0B0E" alt="Latest release" /></a>
  <a href="#install"><img src="https://img.shields.io/badge/Android-7.0%2B%20(ARM64)-3DDC84?style=flat-square&amp;logo=android&amp;logoColor=white" alt="Android 7.0+ ARM64" /></a>
  <a href="#build-from-source"><img src="https://img.shields.io/badge/Flutter-3.47-02569B?style=flat-square&amp;logo=flutter&amp;logoColor=white" alt="Flutter 3.47" /></a>
  <a href="#verification"><img src="https://img.shields.io/badge/offline%20tests-95%20passing-2EA043?style=flat-square" alt="95 offline tests passing" /></a>
  <a href="#data-sources"><img src="https://img.shields.io/badge/paid%20API%20keys-0-0A0B0E?style=flat-square" alt="Zero paid API keys" /></a>
</p>

<p>
  <a href="https://github.com/slok0066/Musify/releases/latest"><strong>Download APK</strong></a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="docs/JUST_AUDIO_8D_HOOK.md">8D DSP hook</a>
</p>

</div>

---

Musify is a Swiss-minimalist Android music streaming player combining **YouTube** and **JioSaavn (up to 320 kbps)** playback, a rolling on-device stream cache, permanent offline downloads, Spotify-style scrollable synced lyrics, an in-app **ringtone trimmer**, HD **Canvas video** loops, a 10-band parametric equalizer, and a **real-time 8D spatial audio processor** running directly inside Media3 ExoPlayer.

No accounts. No ads. No subscriptions. No paid API keys.

It runs on **Android Media3 ExoPlayer** (via a locally hooked `just_audio` under `packages/just_audio_android`), a native Kotlin `Spatial8DAudioProcessor` attached to `DefaultAudioSink`, `audio_service` + `audio_session` for lock-screen controls and unified audio focus, `flutter_bloc` + `get_it` for state and wiring, and `hive_flutter` + `shared_preferences` for local persistence.

---

## Install

**Requirements:** Android 7.0 (API 24) or newer on an **ARM64-v8a** (`arm64-v8a`) device. Musify ships split ARM64-v8a APKs only.

1. Open the [latest release](https://github.com/slok0066/Musify/releases/latest) (or the [download page](https://github.com/slok0066/Musify/releases/tag/v4.2.0)).
2. Download **`app-arm64-v8a-release.apk`**.
3. Open the APK and allow installation from this source when Android prompts.
4. Launch Musify. The one-time credits and name-onboarding screens appear only on a fresh install.

Musify checks `version.json` on launch, from **Settings ▸ CHECK FOR UPDATES**, and periodically in the background via Android's `JobScheduler` (`UpdateCheckJobService` + `UpdateCheckNotifier`), showing a clean lock-screen/shade notification when a newer build is available.

To verify which build is installed, open **Settings** and check the build stamp at the bottom:

```text
MUSIFY 4.2.0+50 // SIGNED-LYRICS-8D · 2026-12-25
```

---

## Latest release — v4.2.0 (build 50)

- **Background audio hardening:** Unified `AudioSession` ownership and NaN-safe Kotlin 8D DSP eliminate silent playback after audio-focus transitions.
- **Home discovery rails:** Added **Browse Categories**, **Radio Stations**, **Genres & Vibes**, and **By Decade** rails with JioSaavn editorial artwork and curated radio playlists.
- **Minimal update alerts:** Native Android `JobScheduler` background checks with quiet lock-screen & notification-shade update alerts.
- **Bottom dock scroll clearance:** Dynamic bottom clearance across playlists, albums, library, search, and settings so the final rows are never hidden behind the floating mini-player dock.

[Full release notes](https://github.com/slok0066/Musify/releases/tag/v4.2.0) · [All versions](https://github.com/slok0066/Musify/releases)

---

## What's inside

| Surface | Highlights |
| --- | --- |
| **Home** | Mountain Atmosphere hero with personalized greeting, Jump Back In, Continue Listening, Daily Mixes, Trending Now, Top Charts, New Releases, Browse Categories, Radio Stations, Genres & Vibes, By Decade, Recently Cached, and 8D picks. Pull-to-refresh, skeleton loading, and an offline mode strip. |
| **Search** | 350 ms debounced multi-search across YouTube and JioSaavn tracks, artists, albums, and playlists, with facet pills, recent search chips, and pagination. |
| **Library** | Liked Songs, Offline Vault, custom playlists, albums, and artists in one place. List/grid layouts, sorting, in-library filtering, live download progress, and public YouTube/Spotify playlist import. |
| **Now Playing** | Full-bleed artwork or looping HD **Canvas video**, responsive seekbar with buffer readout, transport controls, queue editor, 8D calibration, sleep timer, and **Spotify-style scrollable synced lyrics** directly below the player (tap any synced line to seek; long-press or tap **SET RINGTONE** to trim from that moment). |
| **Ringtone Trimmer** | Preview and trim 15s, 20s, or 30s clips starting from a lyric timestamp or manual offset, losslessly muxed natively via Android `MediaExtractor` + `MediaMuxer` into `MediaStore` and applied through `RingtoneManager`. |
| **Settings** | Streaming & download quality ladder (320 / 160 / 96 kbps), 8D orbit/reverb/rear-LPF calibration, 10-band parametric EQ + bass boost + live spectrum visualizer, crossfade, gapless preload, prefetch, Carbon/Alabaster/System themes, haptics, storage cleanup, JSON backup/restore, and update checks. |
| **Shell** | Persistent `IndexedStack` tabs, a floating docked mini-player, and a full-screen Now Playing route. |

---

## Screenshots

<p align="center">
  <img src="assets/ui/screen_home.png" alt="Musify Home screen" width="240" />
  <img src="assets/ui/screen_player.png" alt="Musify Now Playing screen" width="240" />
  <img src="assets/ui/screen_search.png" alt="Musify Search screen" width="240" />
</p>

---

## How it works

### Playback engine (Media3 ExoPlayer + Kotlin DSP)

Audio playback runs on **Android Media3 ExoPlayer** (`1.9.2`) through `just_audio` (`0.10.6`), lightly patched locally in [`packages/just_audio_android`](packages/just_audio_android) so `DefaultRenderersFactory.buildAudioSink()` invokes `AudioPlayer.audioProcessorHook`. That hook attaches an independent [`Spatial8DAudioProcessor`](android/app/src/main/kotlin/com/musify/musify/Spatial8DAudioProcessor.kt) (`BaseAudioProcessor`) to every `AudioPlayer` instance, keeping crossfade instances isolated.

`audio_service` manages the foreground `MediaSession`, notification, and lock-screen/headset buttons, while `audio_session` coordinates audio focus and noisy-audio (headphone unplug) events.

### Bounded HTTP range streaming & cache

Upstream CDNs often throttle plain `GET` requests or reject unbounded `Range: bytes=0-` requests with HTTP 403. [`BoundedRangeAudioSource`](lib/services/player/bounded_audio_source.dart) translates ExoPlayer's range reads into bounded **256 KB** HTTP range chunks (`Range: bytes=start-end`) for instant start, safe scrubbing, and backward replay, while [`MediaCache`](lib/services/media_cache.dart) manages a bounded LRU stream cache and permanent **Offline Vault** downloads.

### Dual-catalogue resolution (YouTube + JioSaavn)

| Need | Source | Key required? |
| --- | --- | --- |
| Primary / global tracks & HD video clips | YouTube (`youtube_explode_dart`, `YouTubePoTokenProvider`, Invidious/Piped fallback) | No |
| Catalogue, charts, radio & 320 kbps audio | JioSaavn web-player API (`www.jiosaavn.com/api.php`, DES-ECB URL decryption) | No |
| Synced and plain lyrics | [LRCLIB](https://lrclib.net) | No |
| Canvas video & artwork fallback | Apple Music / iTunes & Deezer | No |
| Playlist import | Public YouTube and Spotify playlist pages | No |

### Real-time 8D spatial audio, EQ & FFT

Sample-by-sample DSP runs lock-free on Media3's audio rendering thread inside `Spatial8DAudioProcessor.kt`, controlled from Dart via `MethodChannel("com.slok0066.musify/audio_dsp")` and streaming spectrum bins back via `EventChannel("com.slok0066.musify/audio_fft")`:

- **8D Orbit:** 360° LFO panning (`5–20 s` period, default `10 s`), Haas interaural time delay (ITD), psychoacoustic rear low-pass filter (`16 kHz → 3.2 kHz`), and stereo hall reverb (`wet` smoothly fades `0 → 0.24` over `350 ms`).
- **10-Band Parametric EQ & Bass Boost:** Peaking biquad bands (`31 Hz` to `16 kHz`) plus a `95 Hz` low-shelf bass boost.
- **256-Point Radix-2 FFT:** Feeds the real-time visualizer with a zero-copy pass-through path when 8D, EQ, Bass Boost, and the visualizer are all off.

See [`docs/JUST_AUDIO_8D_HOOK.md`](docs/JUST_AUDIO_8D_HOOK.md) for the complete hook and Media3 alignment guide.

### Canvas video & native ringtone muxing

- **Canvas video (`CanvasClient` + `MainActivity.kt`):** Resolves Apple Music HD video previews or downloads a bounded 10–15 s YouTube H.264 DASH clip and losslessly remuxes it on-device using Android `MediaExtractor` + `MediaMuxer` into a clean local `.mp4` loop.
- **Ringtone trimmer (`RingtoneService` + `RingtoneHandler.kt`):** Previews the selected window with ExoPlayer, trims the AAC/M4A segment natively with `MediaExtractor` + `MediaMuxer`, writes it to Android `MediaStore`, and sets it as the system ringtone via `RingtoneManager` (prompting for `WRITE_SETTINGS` if needed).

---

## Interface

Two monochrome themes switched manually or with the system:

- **Carbon** — near-black obsidian chassis, crisp white ink, subtle hairline surfaces.
- **Alabaster** — paper-white chassis, deep ink, clean hairline borders.

Typography uses **Inter**, **JetBrains Mono**, and **Plus Jakarta Sans**, bundled locally in `assets/fonts/` so the UI renders identically offline with zero runtime font downloads.

---

## Architecture

```text
lib/
├── main.dart                     time-boxed bootstrap; audio service + warm-up
├── app.dart                      MaterialApp, themes, app-wide providers
├── core/
│   ├── build_info.dart           version, build number, release tag, date
│   ├── artwork_url.dart          artwork URL normalization & upgrade rules
│   ├── theme/                    SwissTokens, themes, tactile decorations, fault card
│   └── utils/                    debouncer, formatters
├── data/
│   ├── models/                   Track, Collection, Lyrics, UserPlaylist
│   ├── datasources/              JioSaavn, LRCLIB, Canvas, artwork, playlist import
│   ├── sources/local_store.dart  Hive/SharedPreferences persistence
│   └── repositories/             MusicRepository, LibraryRepository
├── services/
│   ├── player/
│   │   ├── playback_service.dart just_audio engine, queue, crossfade, 8D/EQ/FFT bridge
│   │   ├── bounded_audio_source.dart  256 KB chunked StreamAudioSource for Media3
│   │   └── audio_handler.dart    audio_service bridge, focus, interruptions
│   ├── yt_first/                 YouTube search, candidate ranking & stream resolution
│   ├── media_cache.dart          LRU stream cache & permanent Offline Vault
│   ├── ringtone_service.dart     lyric-synced ringtone preview & native trim bridge
│   ├── update_service.dart       GitHub version.json check, JobScheduler & APK install
│   ├── backup_service.dart       JSON export/import
│   ├── network_monitor.dart
│   ├── settings_service.dart
│   └── service_locator.dart      get_it wiring; bootstrap and warm-up
└── presentation/
    ├── cubits/                   Home, Search, Collection, Library, Player,
    │                             Settings, Navigation
    ├── shell/                    IndexedStack, nav bar, floating mini-player
    ├── screens/                  home, search, collection, library, now_playing,
    │                             settings, update, onboarding, credits
    └── widgets/                  Swiss UI kit, ringtone sheet, 8D calibration, FFT

android/app/src/main/kotlin/com/musify/musify/
├── MainActivity.kt               AudioServiceActivity, audioProcessorHook, channels & remux
├── Spatial8DAudioProcessor.kt    Media3 BaseAudioProcessor (8D, 10-band EQ, Bass Boost, FFT)
├── RingtoneHandler.kt            MediaExtractor/MediaMuxer trimmer + MediaStore/RingtoneManager
├── UpdateCheckNotifier.kt        JobScheduler background check + update notification
└── YouTubePoTokenProvider.kt     YouTube PO token WebView helper
```

Layering is strict: **screens never touch a datasource**. Cubits talk to repositories, repositories talk to datasources/services, and playback flows through `PlayerCubit` → `PlaybackService`.

---

## Build from source

**Prerequisites**

- Flutter **3.47.x** / Dart **3.13.x** or newer
- Android SDK (compileSdk / targetSdk **36**, minSdk **24**)
- JDK **17**
- An Android 7.0+ **ARM64-v8a** device

```bash
git clone https://github.com/slok0066/Musify.git
cd Musify
flutter pub get

# Run on an Android device
flutter run -d <android-device-id>

# Static checks and offline test suite
flutter analyze
```

**Release APK (ARM64-v8a split only)**

```bash
flutter build apk --release --split-per-abi --target-platform android-arm64
```

The release artifact lands at `build/app/outputs/flutter-apk/app-arm64-v8a-release.apk`. `android/app/build.gradle.kts` strips `armeabi-v7a`, `x86`, and `x86_64` native libraries so only `arm64-v8a` is packaged.

> **Signing note:** The checked-in `build.gradle.kts` falls back to Android debug signing so source builds are immediately sideloadable. Configure your own release keystore (`android/app/musify-release.jks`, already gitignored) before publishing public release APKs.

---

## Verification

Offline `flutter test` runs **95 unit and widget tests** across 13 test files with no device or audio hardware required:

- `artwork_url_test.dart` — artwork URL normalization and resolution upgrades
- `bounded_audio_source_test.dart` — 256 KB bounded range chunking and prefetch
- `featured_hits_filter_test.dart` — curated rail filtering
- `jiosaavn_parsing_test.dart` — hostile catalogue payloads, DES fixture, Hive recovery
- `streaming_test.dart` — streaming ladder, range probing, and container checks
- `now_playing_lyrics_test.dart` — inline scrollable lyrics & active line tracking
- `playback_queue_test.dart` — queue ordering, shuffle, and repeat transitions
- `ringtone_test.dart` — ringtone offset clamping and lyric-synced preview/apply flow
- `settings_credits_test.dart` — first-install credits gate
- `track_dedupe_test.dart` — track deduplication keys
- `update_notification_test.dart` — version comparison and update alert logic
- `widget_test.dart` — design tokens, tactile keycaps, seekbar, onboarding, dock clearance
- `yt_first_test.dart` — YouTube candidate ranking and fallback resolution

*(Plus `test/canvas_client_test.dart`, which exercises live Apple Music / YouTube Canvas resolution and remuxing when network access is available.)*

Standalone diagnostic scripts in `tool/`:
- `tool/des_check.dart` — `encrypted_media_url` decryption and `_96 → _320` verification
- `tool/mp4_probe.dart` — JioSaavn CDN `Range` and container probing

---

## Updates and releases

The in-app updater and Android `UpdateCheckJobService` read [`version.json`](version.json) from `main` on GitHub (cache-busted on each check).

To ship a new release:

1. Bump `version` in `pubspec.yaml`, `kAppVersion`/`kAppBuild` in `lib/core/build_info.dart`, and `version.json`.
2. Run `flutter analyze` and the offline `flutter test` suite.
3. Build with `flutter build apk --release --split-per-abi --target-platform android-arm64`.
4. Tag `vX.Y.Z`, attach `app-arm64-v8a-release.apk`, and publish the GitHub release.
5. Update `version.json`, `index.html`, and `README.md` on `main`.

---

## Project docs

| Document | Contents |
| --- | --- |
| [`docs/JUST_AUDIO_8D_HOOK.md`](docs/JUST_AUDIO_8D_HOOK.md) | Architecture and re-application guide for the `just_audio` + Media3 `Spatial8DAudioProcessor` hook. |
| [`docs/UI_INVENTORY.md`](docs/UI_INVENTORY.md) | Screen-by-screen UI inventory. |
| [`docs/IMPLEMENTATION_LOG.md`](docs/IMPLEMENTATION_LOG.md) | Historical build journal from earlier `v1.x` passes. |
| [`docs/YOUTUBE_FIRST.md`](docs/YOUTUBE_FIRST.md) | Historical engineering notes on YouTube stream resolution. |
| [`docs/design/stitch/`](docs/design/stitch/) | Visual design studies for Home, Library, Search, Now Playing, and Settings. |

---

## Privacy, security & legal

- **Privacy-first & zero accounts:** Musify does not require sign-in or send listening history to any server operated by the project. It sends one anonymous daily `app_active` ping (`version`, `build`) via [Aptabase](https://aptabase.com/) for install counts. Library, history, and preferences remain on-device and export to `Download/Musify/` and `Download/` as plain JSON.
- **Third-party requests:** Playback, metadata, lyrics, Canvas video, and update checks communicate directly with YouTube, JioSaavn, LRCLIB, Apple Music/iTunes, Deezer, and GitHub (`slok0066/Musify`).
- **Disclaimer:** Musify is a personal-use research and open-source learning project. It does not host, redistribute, or monetize any catalogue content. Music, artwork, lyrics, and trademarks belong to their respective owners. Public endpoints may change, rate-limit, or geo-restrict access; use at your own risk.
