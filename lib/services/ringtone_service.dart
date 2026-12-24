import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

import '../data/models/lyrics.dart';
import '../data/models/track.dart';
import '../data/repositories/music_repository.dart';
import 'player/bounded_audio_source.dart';
import 'player/playback_service.dart';

/// Outcome of a ringtone trim-and-apply attempt.
class RingtoneResult {
  const RingtoneResult({
    required this.ok,
    this.needsPermission = false,
    this.elapsedMs = 0,
    this.error,
  });

  final bool ok;
  final bool needsPermission;
  final int elapsedMs;
  final String? error;
}

/// Bridges Musify's audio/lyrics layer with ExoPlayer clip preview and
/// Android's native `MediaExtractor` / `MediaMuxer` / `MediaStore` /
/// `RingtoneManager` pipeline in `RingtoneHandler.kt`.
class RingtoneService {
  RingtoneService(this._music, {PlaybackService? playback})
      : _playback = playback;

  final MusicRepository _music;
  final PlaybackService? _playback;

  static const MethodChannel _channel =
      MethodChannel('com.slok0066.musify/ringtone');

  AudioPlayer? _previewPlayer;
  BoundedRangeAudioSource? _previewBounded;
  Future<bool>? _previewWarmFuture;
  String? _previewTrackId;
  int _previewGen = 0;

  Timer? _clipStopTimer;
  VoidCallback? _onPreviewEnded;
  bool _previewing = false;
  bool _usingMainPlayer = false;
  bool _seekInFlight = false;
  Duration? _queuedSeekTarget;
  Duration _desiredStart = Duration.zero;

  Future<bool> canWriteSettings() async {
    try {
      return await _channel.invokeMethod<bool>('canWriteSettings') ?? true;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return true;
    }
  }

  Future<void> openWriteSettings() async {
    try {
      await _channel.invokeMethod<void>('openWriteSettings');
    } catch (_) {}
  }

  Future<Duration?> probeDuration(String localPath) async {
    if (localPath.isEmpty) return null;
    try {
      final ms = await _channel.invokeMethod<int>(
        'probeDurationMs',
        {'path': localPath},
      );
      if (ms != null && ms > 0) return Duration(milliseconds: ms);
    } catch (_) {}
    return null;
  }

  Future<String?> prepareAudio(
    Track track, {
    ValueChanged<String>? onPreviewUrlReady,
    ValueChanged<double?>? onProgress,
  }) =>
      _music.resolveRingtoneAudio(
        track,
        onPreviewUrlReady: onPreviewUrlReady,
        onProgress: onProgress,
      );

  Future<Lyrics?> loadLyrics(Track track) => _music.lyricsFor(track);

  /// Pre-warms preview playback as soon as the sheet opens so tapping Play,
  /// tapping a lyric line, or dragging the slider starts with near-zero delay.
  Future<bool> warmPreview(
    Track track, {
    ValueChanged<Duration>? onDurationResolved,
  }) {
    final playback = _playback;
    if (playback != null && playback.hasLoadedTrack(track.id)) {
      _usingMainPlayer = true;
      _previewTrackId = track.id;
      final dur = playback.duration.value;
      if (dur > Duration.zero) onDurationResolved?.call(dur);
      return Future.value(true);
    }

    if (_previewTrackId == track.id && _previewWarmFuture != null) {
      return _previewWarmFuture!;
    }

    final gen = ++_previewGen;
    _usingMainPlayer = false;
    _previewTrackId = track.id;
    _previewWarmFuture = _warmDedicatedPlayer(
      track,
      gen: gen,
      onDurationResolved: onDurationResolved,
    );
    return _previewWarmFuture!;
  }

  Future<bool> _warmDedicatedPlayer(
    Track track, {
    required int gen,
    ValueChanged<Duration>? onDurationResolved,
  }) async {
    AudioPlayer? player;
    try {
      // Probe native plugin registration so headless VM unit tests never throw.
      await const MethodChannel('com.ryanheise.just_audio.methods')
          .invokeMethod<void>('disposePlayer', {'id': '__musify_ringtone_probe__'});

      final source = _playback?.activeSourceFor(track.id) ??
          await _music.resolvePlayable(track);
      if (gen != _previewGen || source == null) return false;

      await _disposeDedicatedPlayer();
      if (gen != _previewGen) return false;

      player = AudioPlayer(
        handleInterruptions: false,
        handleAudioSessionActivation: false,
        audioLoadConfiguration: const AudioLoadConfiguration(
          androidLoadControl: AndroidLoadControl(
            minBufferDuration: Duration(seconds: 8),
            maxBufferDuration: Duration(seconds: 20),
            bufferForPlaybackDuration: Duration(milliseconds: 150),
            bufferForPlaybackAfterRebufferDuration: Duration(milliseconds: 250),
            backBufferDuration: Duration(seconds: 15),
          ),
        ),
      );
      final audioSource = _toAudioSource(source, track);
      final loadedDur = await player.setAudioSource(audioSource);
      if (gen != _previewGen) {
        await player.dispose();
        player = null;
        _previewBounded?.dispose();
        _previewBounded = null;
        return false;
      }
      _previewPlayer = player;
      player = null;
      if (loadedDur != null && loadedDur > Duration.zero) {
        onDurationResolved?.call(loadedDur);
      }
      return true;
    } catch (e) {
      debugPrint('RingtoneService.warmPreview skipped: $e');
      if (player != null) {
        try {
          await player.dispose();
        } catch (_) {}
      }
      if (_previewPlayer == null) {
        _previewBounded?.dispose();
        _previewBounded = null;
      }
      return false;
    }
  }

  AudioSource _toAudioSource(PlayableSource source, Track track) {
    if (source.isLocalFile && File(source.path).existsSync()) {
      return AudioSource.file(source.path, tag: track);
    }
    if (source.useBoundedRange) {
      final bounded = BoundedRangeAudioSource(
        Uri.parse(source.path),
        headers: source.headers,
        contentType: source.contentType,
        totalBytes: source.totalBytes,
        tag: track,
      )..warmup();
      _previewBounded?.dispose();
      _previewBounded = bounded;
      return bounded;
    }
    return AudioSource.uri(
      Uri.parse(source.path),
      headers: source.headers,
      tag: track,
    );
  }

  /// Starts or jumps preview immediately to [start] and auto-stops after [clipDuration].
  Future<bool> startPreview({
    required Track track,
    required Duration start,
    required Duration clipDuration,
    VoidCallback? onEnded,
    ValueChanged<Duration>? onDurationResolved,
  }) async {
    _desiredStart = start;
    _onPreviewEnded = onEnded;
    _previewing = true;
    final gen = _previewGen;

    final playback = _playback;
    if (playback != null && playback.hasLoadedTrack(track.id)) {
      _usingMainPlayer = true;
      _previewTrackId = track.id;
      _scheduleClipStop(clipDuration);
      unawaited(playback.seek(start));
      if (!playback.isPlaying.value) {
        unawaited(playback.resume());
      }
      return true;
    }

    if (playback != null && playback.isPlaying.value) {
      unawaited(playback.pause());
    }

    final ready = await warmPreview(
      track,
      onDurationResolved: onDurationResolved,
    );
    if (!ready || gen != _previewGen || !_previewing) {
      return false;
    }

    final player = _previewPlayer;
    if (player == null) return false;

    _scheduleClipStop(clipDuration);
    await _seekCoalesced(player, _desiredStart);
    if (gen != _previewGen || !_previewing) return false;
    unawaited(player.play());
    return true;
  }

  /// Moves preview playback live while sliding the timeline scrubber.
  Future<void> scrubPreview({
    required Track track,
    required Duration start,
    required Duration clipDuration,
    VoidCallback? onEnded,
    ValueChanged<Duration>? onDurationResolved,
  }) async {
    _desiredStart = start;
    if (!_previewing) {
      await startPreview(
        track: track,
        start: start,
        clipDuration: clipDuration,
        onEnded: onEnded,
        onDurationResolved: onDurationResolved,
      );
      return;
    }

    _scheduleClipStop(clipDuration);
    final playback = _playback;
    if (_usingMainPlayer && playback != null && playback.hasLoadedTrack(track.id)) {
      unawaited(playback.seek(start));
      return;
    }

    final player = _previewPlayer;
    if (player != null) {
      await _seekCoalesced(player, start);
    }
  }

  Future<void> _seekCoalesced(AudioPlayer player, Duration target) async {
    if (_seekInFlight) {
      _queuedSeekTarget = target;
      return;
    }
    _seekInFlight = true;
    var next = target;
    try {
      while (_previewing && identical(_previewPlayer, player)) {
        _queuedSeekTarget = null;
        await player.seek(next);
        final queued = _queuedSeekTarget;
        if (queued == null) break;
        next = queued;
      }
    } catch (_) {
    } finally {
      _seekInFlight = false;
    }
  }

  void _scheduleClipStop(Duration clipDuration) {
    _clipStopTimer?.cancel();
    _clipStopTimer = Timer(clipDuration, () {
      unawaited(stopPreview(notifyEnded: true));
    });
  }

  Future<void> stopPreview({
    bool notifyEnded = false,
    bool disposePlayer = false,
  }) async {
    final wasPreviewing = _previewing;
    _previewing = false;
    _clipStopTimer?.cancel();
    _clipStopTimer = null;

    if (disposePlayer) {
      _previewGen++;
      _previewWarmFuture = null;
      _previewTrackId = null;
    }

    if (wasPreviewing && _usingMainPlayer) {
      final playback = _playback;
      if (playback != null && playback.isPlaying.value) {
        unawaited(playback.pause());
      }
    } else {
      final player = _previewPlayer;
      if (player != null) {
        try {
          if (player.playing) await player.pause();
        } catch (_) {}
      }
    }

    if (disposePlayer) {
      _usingMainPlayer = false;
      await _disposeDedicatedPlayer();
    }

    final cb = _onPreviewEnded;
    if (notifyEnded && cb != null) {
      cb();
    }
  }

  Future<void> _disposeDedicatedPlayer() async {
    final p = _previewPlayer;
    _previewPlayer = null;
    if (p != null) {
      try {
        await p.dispose();
      } catch (_) {}
    }
    _previewBounded?.dispose();
    _previewBounded = null;
  }

  Future<RingtoneResult> trimAndSetRingtone({
    required String inputPath,
    required Duration start,
    required Duration clipDuration,
    required Track track,
  }) async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'trimAndSetRingtone',
        {
          'inputPath': inputPath,
          'startMs': start.inMilliseconds,
          'durationMs': clipDuration.inMilliseconds,
          'title': track.title,
          'artist': track.artist,
        },
      );
      if (raw == null) {
        return const RingtoneResult(ok: false, error: 'No response from device');
      }
      return RingtoneResult(
        ok: raw['ok'] == true,
        needsPermission: raw['needsPermission'] == true,
        elapsedMs: (raw['elapsedMs'] as num?)?.toInt() ?? 0,
        error: raw['error'] as String?,
      );
    } on PlatformException catch (e) {
      return RingtoneResult(ok: false, error: e.message ?? 'Ringtone error');
    } catch (e) {
      return RingtoneResult(ok: false, error: e.toString());
    }
  }

  /// Clamps a ringtone start offset so `[start, start + clipDuration]` stays
  /// inside [trackDuration] whenever the track length is known.
  static Duration clampStart({
    required Duration desiredStart,
    required Duration trackDuration,
    required Duration clipDuration,
  }) {
    if (desiredStart <= Duration.zero) return Duration.zero;
    if (trackDuration <= Duration.zero) return desiredStart;
    final maxStart = trackDuration - const Duration(seconds: 3);
    if (maxStart <= Duration.zero) return Duration.zero;
    final preferMax = trackDuration > clipDuration
        ? trackDuration - clipDuration
        : maxStart;
    return desiredStart > preferMax ? preferMax : desiredStart;
  }

  /// Returns whether a synced lyric [line] falls inside `[start, start + clipDuration]`.
  static bool isLyricInClip(
    LyricLine line, {
    required Duration start,
    required Duration clipDuration,
  }) {
    final t = line.time;
    if (t == null) return false;
    final windowStart =
        start > const Duration(milliseconds: 350)
            ? start - const Duration(milliseconds: 350)
            : Duration.zero;
    final windowEnd = start + clipDuration;
    return t >= windowStart && t <= windowEnd;
  }
}
