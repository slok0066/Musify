import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

import '../../data/models/track.dart';
import '../settings_service.dart';
import 'bounded_audio_source.dart';

/// What the engine needs in order to start a track.
class PlayableSource {
  const PlayableSource({
    required this.path,
    required this.isLocalFile,
    required this.bitrate,
    this.headers,
    this.useBoundedRange = false,
    this.contentType = 'audio/mp4',
    this.totalBytes,
  });

  /// A filesystem path, or an http(s) URL.
  final String path;
  final bool isLocalFile;
  final int bitrate;
  final Map<String, String>? headers;
  final bool useBoundedRange;
  final String contentType;
  final int? totalBytes;
}

/// Resolves a track to something playable and reports transfer progress.
typedef SourceResolver = Future<PlayableSource?> Function(
  Track track, {
  ValueChanged<double?>? onProgress,
  bool prefetch,
});

/// Resolves a fallback source (e.g. Saavn match) if a YouTube stream fails.
typedef FallbackResolver = Future<PlayableSource?> Function(Track track);

/// The completed local file for a track, or `null` when it is not whole yet.
typedef CompletedPathLookup = String? Function(Track track);

/// Playback loop mode: off (play queue through), all (loop entire queue), or one (loop current track).
enum RepeatMode { off, all, one }

/// The Musify audio engine backed by `just_audio` + Android Media3 ExoPlayer.
///
/// Playback, seeking, and buffering run natively in Media3 ExoPlayer, while
/// 8D spatial audio, 10-band parametric EQ, bass boost, and the live 256-point
/// FFT spectrum are processed sample-by-sample inside Kotlin's
/// `Spatial8DAudioProcessor` attached to `DefaultAudioSink`.
class PlaybackService {
  PlaybackService({
    required SourceResolver resolveSource,
    required SettingsService settings,
    FallbackResolver? resolveFallback,
    CompletedPathLookup? completedPath,
    void Function(Track track)? invalidateTrack,
  })  : _resolveSource = resolveSource,
        _resolveFallback = resolveFallback,
        _completedPath = completedPath,
        _invalidateTrack = invalidateTrack,
        _settings = settings {
    _settings.addListener(_onSettingsChanged);
  }

  final SourceResolver _resolveSource;
  final FallbackResolver? _resolveFallback;
  final CompletedPathLookup? _completedPath;
  final void Function(Track track)? _invalidateTrack;
  final SettingsService _settings;

  SettingsService get settings => _settings;

  static const MethodChannel _dspChannel =
      MethodChannel('com.slok0066.musify/audio_dsp');
  static const EventChannel _fftEventChannel =
      EventChannel('com.slok0066.musify/audio_fft');

  final ValueNotifier<Track?> currentTrack = ValueNotifier<Track?>(null);
  final ValueNotifier<bool> isPlaying = ValueNotifier<bool>(false);
  final ValueNotifier<bool> isBuffering = ValueNotifier<bool>(false);
  final ValueNotifier<Duration> position =
      ValueNotifier<Duration>(Duration.zero);
  final ValueNotifier<Duration> duration =
      ValueNotifier<Duration>(Duration.zero);
  final ValueNotifier<Duration> buffered =
      ValueNotifier<Duration>(Duration.zero);
  final ValueNotifier<double?> bufferFraction = ValueNotifier<double?>(null);
  final ValueNotifier<String?> errorText = ValueNotifier<String?>(null);

  final ValueNotifier<bool> is8DEnabled = ValueNotifier<bool>(false);
  final ValueNotifier<bool> shuffleEnabled = ValueNotifier<bool>(false);
  final ValueNotifier<RepeatMode> repeatMode =
      ValueNotifier<RepeatMode>(RepeatMode.off);
  final ValueNotifier<Duration?> sleepRemaining = ValueNotifier<Duration?>(null);
  final ValueNotifier<List<Track>> queue = ValueNotifier<List<Track>>([]);
  final ValueNotifier<int> queueIndex = ValueNotifier<int>(0);
  final ValueNotifier<bool> headphonesConnected = ValueNotifier<bool>(false);
  final ValueNotifier<int> stateRevision = ValueNotifier<int>(0);

  final StreamController<Float32List> _fftController =
      StreamController<Float32List>.broadcast();
  Stream<Float32List> get fftStream => _fftController.stream;

  AudioPlayer? _player;
  AudioPlayer? _crossfadeIncoming;
  AudioPlayer? _crossfadeOutgoing;
  BoundedRangeAudioSource? _activeBoundedSource;
  BoundedRangeAudioSource? _incomingBoundedSource;
  BoundedRangeAudioSource? _outgoingBoundedSource;

  final List<StreamSubscription<dynamic>> _playerSubs = [];
  StreamSubscription<dynamic>? _fftSub;

  Timer? _crossfadeTimer;
  Timer? _sleepTimer;
  Timer? _seekHintTimer;
  DateTime? _seekSuppressedUntil;
  DateTime? _lastHintAt;
  bool _seekInFlight = false;
  Duration? _queuedSeekTarget;
  String? _activeSourceTrackId;
  PlayableSource? _activeSource;
  int _recoveryGeneration = -1;
  int _initialLoadingGeneration = -1;

  bool hasLoadedTrack(String trackId) =>
      currentTrack.value?.id == trackId &&
      _player != null &&
      _player!.processingState != ProcessingState.idle;

  PlayableSource? activeSourceFor(String trackId) =>
      _activeSourceTrackId == trackId ? _activeSource : null;

  bool _engineReady = false;
  bool _disposed = false;
  bool _crossfading = false;
  bool _endHandledForTrack = false;
  bool _visualizerOn = false;
  double _userVolume = 1.0;
  double _duckMultiplier = 1.0;

  int _queueIndex = 0;
  int _playGeneration = 0;
  List<int> _shuffleOrder = const [];
  int _shufflePosition = 0;

  final Map<String, String> _staged = {};

  bool get engineReady => _engineReady;

  AudioPlayer _createPlayer() => AudioPlayer(
        handleInterruptions: false,
        handleAudioSessionActivation: false,
        audioLoadConfiguration: const AudioLoadConfiguration(
          androidLoadControl: AndroidLoadControl(
            minBufferDuration: Duration(seconds: 20),
            maxBufferDuration: Duration(seconds: 50),
            bufferForPlaybackDuration: Duration(milliseconds: 250),
            bufferForPlaybackAfterRebufferDuration: Duration(milliseconds: 400),
            backBufferDuration: Duration(seconds: 25),
          ),
        ),
      );

  /// Boots the Media3 `just_audio` instance and syncs persisted DSP settings.
  Future<void> initEngine() async {
    if (_engineReady || _disposed) return;
    AudioPlayer? player;
    try {
      // Probe native plugin registration so headless VM tests fail fast.
      await const MethodChannel('com.ryanheise.just_audio.methods')
          .invokeMethod<void>('disposePlayer', {'id': '__musify_probe__'});
      player = _createPlayer();
      await player.setVolume(_effectiveVolume());
      _player = player;
      _bindPlayerStreams(player);
      _engineReady = true;
      await _syncAllDspToNative();
    } catch (e) {
      // Headless unit tests without Android host land here cleanly.
      debugPrint('just_audio init skipped: $e');
      _engineReady = false;
      errorText.value = 'AUDIO ENGINE UNAVAILABLE';
      try {
        await player?.dispose();
      } catch (_) {}
      _player = null;
    }
  }

  void _bindPlayerStreams(AudioPlayer player) {
    _unbindPlayerStreams();

    _playerSubs.add(
      player.positionStream.listen((pos) {
        if (_disposed || !identical(_player, player)) return;
        if (_seekSuppressedUntil != null &&
            DateTime.now().isBefore(_seekSuppressedUntil!)) {
          return;
        }
        position.value = pos;
        _maybeCrossfade(pos);
      }),
    );

    _playerSubs.add(
      player.durationStream.listen((dur) {
        if (_disposed || !identical(_player, player)) return;
        if (dur != null && dur > Duration.zero) {
          duration.value = dur;
          _bump();
        }
      }),
    );

    _playerSubs.add(
      player.bufferedPositionStream.listen((buf) {
        if (_disposed || !identical(_player, player)) return;
        buffered.value = buf;
        final total = duration.value;
        if (total > Duration.zero) {
          bufferFraction.value =
              (buf.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0);
        }
      }),
    );

    _playerSubs.add(
      player.playerStateStream.listen((state) {
        if (_disposed || !identical(_player, player)) return;
        onPlayerStateForTest(state);
      }),
    );

    _playerSubs.add(
      player.errorStream.listen((err) {
        if (_disposed || !identical(_player, player)) return;
        debugPrint('ExoPlayer runtime error: $err');
        if (_initialLoadingGeneration == _playGeneration) return;
        final track = currentTrack.value;
        if (track == null || !track.isYouTube) return;
        unawaited(_recoverFromRuntimeError(track, player));
      }),
    );
  }

  void _unbindPlayerStreams() {
    for (final sub in _playerSubs) {
      unawaited(sub.cancel());
    }
    _playerSubs.clear();
  }

  /// Starts [tracks] as the queue at [startIndex].
  Future<void> playCollection(
    List<Track> tracks, {
    int startIndex = 0,
    bool? shuffle,
  }) async {
    final playable = tracks.where((t) => t.id.isNotEmpty).toList();
    if (playable.isEmpty) return;

    if (shuffle != null) shuffleEnabled.value = shuffle;

    queue.value = playable;
    final isShuffle = shuffle ?? shuffleEnabled.value;
    final initialIndex = (isShuffle && startIndex == 0 && playable.length > 1)
        ? math.Random().nextInt(playable.length)
        : startIndex.clamp(0, playable.length - 1);
    _queueIndex = initialIndex;
    queueIndex.value = _queueIndex;
    _rebuildShuffleOrder(seedWith: _queueIndex);
    _staged.clear();

    await _startCurrent(prefetchAhead: true);
  }

  Future<void> playTrack(Track track, {List<Track>? context}) async {
    final rest =
        context?.where((t) => t.id != track.id).toList() ?? const <Track>[];
    queue.value = [track, ...rest];
    _queueIndex = 0;
    queueIndex.value = 0;
    _rebuildShuffleOrder(seedWith: 0);
    _staged.clear();
    await _startCurrent(prefetchAhead: true);
  }

  /// Inserts directly after the current track.
  Future<void> playNext(Track track) async {
    final list = [...queue.value];
    if (list.isEmpty) {
      await playTrack(track);
      return;
    }
    list.insert(_queueIndex + 1, track);
    queue.value = list;
    _rebuildShuffleOrder(seedWith: _queueIndex);
  }

  /// Appends to the end of the queue.
  Future<void> addToQueue(Track track) async {
    final list = [...queue.value];
    if (list.isEmpty) {
      await playTrack(track);
      return;
    }
    list.add(track);
    queue.value = list;
    _rebuildShuffleOrder(seedWith: _queueIndex);
  }

  Future<void> addAllToQueue(List<Track> tracks) async {
    if (tracks.isEmpty) return;
    if (queue.value.isEmpty) {
      await playCollection(tracks);
      return;
    }
    queue.value = [...queue.value, ...tracks];
    _rebuildShuffleOrder(seedWith: _queueIndex);
  }

  Future<void> removeFromQueue(int index) async {
    final list = [...queue.value];
    if (index < 0 || index >= list.length) return;
    final removingCurrent = index == _queueIndex;
    list.removeAt(index);
    queue.value = list;

    if (list.isEmpty) {
      await stop();
      currentTrack.value = null;
      duration.value = Duration.zero;
      _bump();
      return;
    }

    if (index < _queueIndex) _queueIndex--;
    if (removingCurrent) {
      _queueIndex = _queueIndex.clamp(0, list.length - 1);
      queueIndex.value = _queueIndex;
      await _startCurrent();
      return;
    }
    _queueIndex = _queueIndex.clamp(0, list.length - 1);
    queueIndex.value = _queueIndex;
    _rebuildShuffleOrder(seedWith: _queueIndex);
  }

  Future<void> reorderQueue(int oldIndex, int newIndex) async {
    final list = [...queue.value];
    if (oldIndex < 0 || oldIndex >= list.length) return;
    var target = newIndex;
    if (target < 0) target = 0;
    if (target >= list.length) target = list.length - 1;

    final playing = list[_queueIndex];
    final moved = list.removeAt(oldIndex);
    list.insert(target, moved);
    queue.value = list;
    _queueIndex = list.indexWhere((t) => t.id == playing.id);
    if (_queueIndex < 0) _queueIndex = 0;
    queueIndex.value = _queueIndex;
    _rebuildShuffleOrder(seedWith: _queueIndex);
  }

  Future<void> clearQueue() async {
    final current = currentTrack.value;
    if (current == null) {
      queue.value = const [];
      return;
    }
    queue.value = [current];
    _queueIndex = 0;
    queueIndex.value = 0;
    _rebuildShuffleOrder(seedWith: 0);
  }

  /// Jumps to a specific queue position.
  Future<void> jumpTo(int index) async {
    final list = queue.value;
    if (index < 0 || index >= list.length) return;
    _queueIndex = index;
    queueIndex.value = index;
    final pos = _shuffleOrder.indexOf(index);
    if (pos >= 0) _shufflePosition = pos;
    await _startCurrent(prefetchAhead: true);
  }

  void _rebuildShuffleOrder({required int seedWith}) {
    if (queue.value.isEmpty) {
      _shuffleOrder = const [];
      _shufflePosition = 0;
      return;
    }
    final indices = List<int>.generate(queue.value.length, (i) => i);
    if (shuffleEnabled.value) {
      indices.shuffle(math.Random());
      indices.remove(seedWith);
      indices.insert(0, seedWith);
      _shufflePosition = 0;
    }
    _shuffleOrder = indices;
  }

  Future<void> togglePlayPause() async =>
      isPlaying.value ? await pause() : await resume();

  Future<void> pause() async {
    if (_crossfading) _abortCrossfade();
    final player = _player;
    if (player != null) {
      try {
        await player.pause();
      } catch (e) {
        debugPrint('pause failed: $e');
      }
    }
    isPlaying.value = false;
    _bump();
  }

  Future<void> resume() async {
    if (!_engineReady) await initEngine();
    final player = _player;
    if (player != null && player.processingState != ProcessingState.idle) {
      isPlaying.value = true;
      _bump();
      try {
        await player.play();
      } catch (e) {
        debugPrint('resume failed: $e');
      }
      return;
    }
    if (queue.value.isNotEmpty) await _startCurrent();
  }

  /// Pre-warms target byte range while dragging the scrubber on live streams,
  /// ensuring the final resting finger offset is prefetched immediately.
  void hintSeek(Duration target) {
    final total = duration.value;
    final bounded = _activeBoundedSource;
    if (total <= Duration.zero || bounded == null) return;
    _seekHintTimer?.cancel();
    final fraction = target.inMilliseconds / total.inMilliseconds;
    final now = DateTime.now();
    if (_lastHintAt == null ||
        now.difference(_lastHintAt!) >= const Duration(milliseconds: 200)) {
      _lastHintAt = now;
      bounded.prefetchAtFraction(fraction);
      return;
    }
    _seekHintTimer = Timer(const Duration(milliseconds: 65), () {
      final active = _activeBoundedSource;
      if (_disposed || active == null) return;
      _lastHintAt = DateTime.now();
      active.prefetchAtFraction(fraction);
    });
  }

  Future<void> seek(Duration target) async {
    _seekHintTimer?.cancel();
    if (_crossfading) _abortCrossfade();
    final total = duration.value;
    var clamped = target;
    if (total > Duration.zero && clamped > total) clamped = total;
    if (clamped < Duration.zero) clamped = Duration.zero;

    _seekSuppressedUntil =
        DateTime.now().add(const Duration(milliseconds: 900));
    position.value = clamped;
    _bump();

    final player = _player;
    if (player == null || player.processingState == ProcessingState.idle) {
      return;
    }

    if (_seekInFlight) {
      _queuedSeekTarget = clamped;
      return;
    }

    _seekInFlight = true;
    var nextTarget = clamped;
    try {
      while (!_disposed) {
        _queuedSeekTarget = null;
        await player.seek(nextTarget);
        _seekSuppressedUntil =
            DateTime.now().add(const Duration(milliseconds: 250));
        final queued = _queuedSeekTarget;
        if (queued == null || _disposed) break;
        nextTarget = queued;
      }
    } catch (e) {
      debugPrint('seek failed: $e');
    } finally {
      _seekInFlight = false;
    }
  }

  Future<void> skipToNext() async {
    if (queue.value.isEmpty) return;
    final next = _peekNextIndex();
    if (next == null) {
      await pause();
      await seek(Duration.zero);
      return;
    }
    _queueIndex = next;
    queueIndex.value = next;
    await _startCurrent(prefetchAhead: true);
  }

  Future<void> skipToPrevious() async {
    if (queue.value.isEmpty) return;

    if (position.value.inSeconds > 3) {
      await seek(Duration.zero);
      return;
    }

    final previous = _peekPreviousIndex();
    if (previous == null) {
      await seek(Duration.zero);
      return;
    }
    _queueIndex = previous;
    queueIndex.value = previous;
    await _startCurrent();
  }

  int? _peekNextIndex() {
    if (queue.value.isEmpty) return null;

    if (shuffleEnabled.value && queue.value.length > 1) {
      if (_shuffleOrder.length != queue.value.length) {
        _rebuildShuffleOrder(seedWith: _queueIndex);
      }
      if (_shufflePosition + 1 < _shuffleOrder.length) {
        return _shuffleOrder[_shufflePosition + 1];
      }
      final candidates = List<int>.generate(queue.value.length, (i) => i)
        ..remove(_queueIndex);
      if (candidates.isNotEmpty) {
        return candidates[math.Random().nextInt(candidates.length)];
      }
      return _shuffleOrder.isNotEmpty ? _shuffleOrder.first : 0;
    }

    if (_queueIndex + 1 < queue.value.length) return _queueIndex + 1;
    if (repeatMode.value == RepeatMode.all) return 0;
    return null;
  }

  int? _peekPreviousIndex() {
    if (queue.value.isEmpty) return null;

    if (shuffleEnabled.value && queue.value.length > 1) {
      if (_shuffleOrder.length != queue.value.length) {
        _rebuildShuffleOrder(seedWith: _queueIndex);
      }
      if (_shufflePosition - 1 >= 0) return _shuffleOrder[_shufflePosition - 1];
      return _shuffleOrder.isNotEmpty ? _shuffleOrder.last : 0;
    }

    if (_queueIndex - 1 >= 0) return _queueIndex - 1;
    if (repeatMode.value == RepeatMode.all) return queue.value.length - 1;
    return null;
  }

  void _advanceShuffleCursor() {
    if (!shuffleEnabled.value) return;
    final pos = _shuffleOrder.indexOf(_queueIndex);
    if (pos >= 0) _shufflePosition = pos;
  }

  AudioSource _toAudioSource(
    PlayableSource source, {
    required Track track,
    required bool trackAsPrimary,
  }) {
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
      if (trackAsPrimary) {
        _activeBoundedSource?.dispose();
        _activeBoundedSource = bounded;
      } else {
        _incomingBoundedSource?.dispose();
        _incomingBoundedSource = bounded;
      }
      return bounded;
    }
    return AudioSource.uri(
      Uri.parse(source.path),
      headers: source.headers,
      tag: track,
    );
  }

  /// Loads and plays [queue.value][_queueIndex].
  Future<void> _startCurrent({
    bool prefetchAhead = false,
    bool allowAutoSkip = true,
  }) async {
    final gen = ++_playGeneration;
    _abortCrossfade();

    final list = queue.value;
    if (list.isEmpty || _disposed) return;

    final track = list[_queueIndex.clamp(0, list.length - 1)];
    currentTrack.value = track;
    position.value = Duration.zero;
    duration.value = track.duration;
    buffered.value = Duration.zero;
    bufferFraction.value = null;
    errorText.value = null;
    isBuffering.value = true;
    // Stay armed until the new source reaches ready; just_audio's stop() re-emits
    // completed with playing=false, which would otherwise trigger a second skip.
    _endHandledForTrack = true;
    _advanceShuffleCursor();
    _bump();

    await initEngine();
    if (_disposed || gen != _playGeneration) return;

    final player = _player;
    if (!_engineReady || player == null) {
      errorText.value = 'AUDIO ENGINE UNAVAILABLE';
      isBuffering.value = false;
      isPlaying.value = false;
      _bump();
      return;
    }

    try {
      await player.stop();
    } catch (_) {}

    _activeBoundedSource?.dispose();
    _activeBoundedSource = null;

    var source = await _resolveFor(track);
    if (_disposed || gen != _playGeneration) return;

    if (source == null) {
      errorText.value =
          track.isYouTube ? 'PLAYBACK ERROR' : 'TRACK UNAVAILABLE — SKIPPING';
      isBuffering.value = false;
      isPlaying.value = false;
      _bump();
      if (allowAutoSkip && !track.isYouTube && gen == _playGeneration) {
        await _autoSkipAfterFailure();
      }
      return;
    }

    Future<bool> loadAndPlay(PlayableSource s) async {
      _initialLoadingGeneration = gen;
      try {
        _activeSourceTrackId = track.id;
        _activeSource = s;
        final audioSource =
            _toAudioSource(s, track: track, trackAsPrimary: true);
        final loadedDur = await player.setAudioSource(audioSource);
        if (_disposed || gen != _playGeneration) return true;
        if (loadedDur != null && loadedDur > Duration.zero) {
          duration.value = loadedDur;
        }
        await player.setVolume(_effectiveVolume());
        isPlaying.value = true;
        isBuffering.value = false;
        _bump();
        unawaited(player.play());
        return true;
      } finally {
        if (_initialLoadingGeneration == gen) {
          _initialLoadingGeneration = -1;
        }
      }
    }

    try {
      await loadAndPlay(source);
    } catch (e, stack) {
      debugPrint('ExoPlayer load failed for ${track.id}: $e\n$stack');
      if (_disposed || gen != _playGeneration) return;

      // Retry once with fallback resolver (e.g. Saavn match if YouTube URL returned 403).
      final fallback = await _resolveFallback?.call(track);
      if (_disposed || gen != _playGeneration) return;
      if (fallback != null) {
        try {
          await loadAndPlay(fallback);
          if (prefetchAhead && _settings.value.prefetchNext) {
            unawaited(_prefetchNext());
          }
          return;
        } catch (fallbackErr) {
          debugPrint('Fallback load also failed for ${track.id}: $fallbackErr');
        }
      }

      errorText.value = 'PLAYBACK ERROR';
      isBuffering.value = false;
      isPlaying.value = false;
      _bump();
      return;
    }

    if (prefetchAhead && _settings.value.prefetchNext) {
      unawaited(
        Future<void>.delayed(const Duration(seconds: 2), () {
          if (!_disposed && gen == _playGeneration) {
            unawaited(_prefetchNext());
          }
        }),
      );
    }
  }

  Future<void> _recoverFromRuntimeError(Track track, AudioPlayer player) async {
    final gen = _playGeneration;
    if (_recoveryGeneration == gen || _disposed || !identical(_player, player)) {
      return;
    }
    _recoveryGeneration = gen;
    final resumePos = position.value;
    final prevPath = _activeSource?.path;

    isBuffering.value = true;
    errorText.value = null;
    _bump();

    _invalidateTrack?.call(track);
    PlayableSource? nextSource = await _resolveFor(track);
    if (_disposed || gen != _playGeneration || !identical(_player, player)) {
      return;
    }
    if (nextSource == null || nextSource.path == prevPath) {
      nextSource = await _resolveFallback?.call(track);
      if (_disposed || gen != _playGeneration || !identical(_player, player)) {
        return;
      }
    }
    if (nextSource == null) {
      errorText.value = 'PLAYBACK ERROR';
      isBuffering.value = false;
      isPlaying.value = false;
      _bump();
      return;
    }

    try {
      _activeSourceTrackId = track.id;
      _activeSource = nextSource;
      final audioSource =
          _toAudioSource(nextSource, track: track, trackAsPrimary: true);
      final loadedDur = await player.setAudioSource(
        audioSource,
        initialPosition: resumePos > Duration.zero ? resumePos : Duration.zero,
      );
      if (_disposed || gen != _playGeneration || !identical(_player, player)) {
        return;
      }
      if (loadedDur != null && loadedDur > Duration.zero) {
        duration.value = loadedDur;
      }
      await player.setVolume(_effectiveVolume());
      isPlaying.value = true;
      isBuffering.value = false;
      errorText.value = null;
      _bump();
      unawaited(player.play());
    } catch (e) {
      debugPrint('Runtime playback recovery failed for ${track.id}: $e');
      if (_disposed || gen != _playGeneration) return;
      errorText.value = 'PLAYBACK ERROR';
      isBuffering.value = false;
      isPlaying.value = false;
      _bump();
    }
  }

  Future<void> _autoSkipAfterFailure() async {
    if (queue.value.length <= 1) return;
    final next = _peekNextIndex();
    if (next == null || next <= _queueIndex) return;
    _queueIndex = next;
    queueIndex.value = next;
    // One retry only: a whole dead album should stop, not spin.
    await _startCurrent(allowAutoSkip: false);
  }

  Future<PlayableSource?> _resolveFor(Track track) async {
    try {
      final source = await _resolveSource(
        track,
        onProgress: (fraction) {
          if (_disposed) return;
          bufferFraction.value = fraction;
          final total = duration.value;
          if (fraction != null && total > Duration.zero) {
            buffered.value = total * fraction;
          }
        },
        prefetch: false,
      );
      bufferFraction.value = null;
      return source;
    } catch (e) {
      debugPrint('resolve failed for ${track.id}: $e');
      return null;
    }
  }

  Future<void> _prefetchNext() async {
    final nextIndex = _peekNextIndex();
    if (nextIndex == null) return;
    final list = queue.value;
    if (nextIndex < 0 || nextIndex >= list.length) return;
    final next = list[nextIndex];
    if (_staged.containsKey(next.id) || next.isDownloaded) return;

    try {
      final source = await _resolveSource(next, prefetch: true);
      if (source != null) _staged[next.id] = source.path;
    } catch (e) {
      debugPrint('prefetch failed for ${next.id}: $e');
    }
  }

  @visibleForTesting
  void onPlayerStateForTest(PlayerState state) {
    final processing = state.processingState;
    final playing = state.playing &&
        processing != ProcessingState.completed &&
        processing != ProcessingState.idle;
    final buffering = processing == ProcessingState.loading ||
        processing == ProcessingState.buffering;

    var changed = false;
    if (isPlaying.value != playing) {
      isPlaying.value = playing;
      changed = true;
    }
    if (isBuffering.value != buffering) {
      isBuffering.value = buffering;
      changed = true;
    }
    if (processing == ProcessingState.completed &&
        !_endHandledForTrack &&
        _initialLoadingGeneration != _playGeneration) {
      _endHandledForTrack = true;
      unawaited(_onNaturalFinish());
    } else if (processing == ProcessingState.ready) {
      _endHandledForTrack = false;
    }
    if (changed) _bump();
  }

  Future<void> _onNaturalFinish() async {
    if (_disposed || _crossfading) return;

    if (repeatMode.value == RepeatMode.one) {
      final player = _player;
      if (player != null) {
        try {
          await player.seek(Duration.zero);
          await player.play();
          return;
        } catch (_) {}
      }
      await _startCurrent();
      return;
    }
    await skipToNext();
  }

  Future<void> stop() async {
    _abortCrossfade();
    final player = _player;
    if (player != null) {
      try {
        await player.stop();
      } catch (e) {
        debugPrint('stop failed: $e');
      }
    }
    _activeBoundedSource?.dispose();
    _activeBoundedSource = null;
    isPlaying.value = false;
    isBuffering.value = false;
    position.value = Duration.zero;
    _bump();
  }

  void _maybeCrossfade(Duration current) {
    final fadeSeconds = _settings.value.crossfadeSeconds;
    if (fadeSeconds <= 0) return;
    if (_crossfading || _disposed) return;
    if (!isPlaying.value) return;

    final total = duration.value;
    if (total <= Duration.zero) return;

    final remaining = total - current;
    if (remaining > Duration(seconds: fadeSeconds)) return;
    if (remaining < const Duration(milliseconds: 250)) return;

    final nextIndex = _peekNextIndex();
    if (nextIndex == null || nextIndex == _queueIndex) return;
    final list = queue.value;
    if (nextIndex < 0 || nextIndex >= list.length) return;

    final next = list[nextIndex];
    final staged =
        _staged[next.id] ?? _completedPath?.call(next) ?? next.localPath;
    if (staged == null || staged.isEmpty || !File(staged).existsSync()) return;

    _crossfading = true;
    unawaited(
      _runCrossfade(next, nextIndex, staged, Duration(seconds: fadeSeconds)),
    );
  }

  Future<void> _runCrossfade(
    Track next,
    int nextIndex,
    String stagedPath,
    Duration fade,
  ) async {
    AudioPlayer? incoming;
    final outgoing = _player;
    final outgoingBounded = _activeBoundedSource;
    try {
      incoming = _createPlayer();
      _crossfadeIncoming = incoming;
      final dur = await incoming.setAudioSource(
        AudioSource.file(stagedPath, tag: next),
      );
      if (_disposed || !_crossfading) {
        if (identical(_crossfadeIncoming, incoming)) {
          _crossfadeIncoming = null;
        }
        await incoming.dispose();
        return;
      }

      await incoming.setVolume(0.0);
      unawaited(incoming.play());

      // Promote incoming player immediately so UI & lock screen advance cleanly.
      _crossfadeOutgoing = outgoing;
      _outgoingBoundedSource = outgoingBounded;
      _player = incoming;
      _crossfadeIncoming = null;
      _activeBoundedSource = null;
      _bindPlayerStreams(incoming);

      _queueIndex = nextIndex;
      queueIndex.value = nextIndex;
      currentTrack.value = next;
      position.value = Duration.zero;
      if (dur != null && dur > Duration.zero) duration.value = dur;
      buffered.value = duration.value;
      _endHandledForTrack = false;
      _advanceShuffleCursor();
      _bump();

      final steps = math.max(10, (fade.inMilliseconds / 50).round());
      var step = 0;
      _crossfadeTimer?.cancel();
      _crossfadeTimer = Timer.periodic(const Duration(milliseconds: 50), (t) {
        step++;
        final frac = (step / steps).clamp(0.0, 1.0);
        final targetVol = _effectiveVolume();
        unawaited(incoming?.setVolume(targetVol * frac));
        unawaited(outgoing?.setVolume(targetVol * (1.0 - frac)));
        if (step >= steps || _disposed || !_crossfading) {
          t.cancel();
          _crossfadeTimer = null;
          _crossfading = false;
          _crossfadeOutgoing = null;
          _outgoingBoundedSource = null;
          unawaited(outgoing?.dispose());
          outgoingBounded?.dispose();
          if (!_disposed && _settings.value.prefetchNext) {
            unawaited(_prefetchNext());
          }
        }
      });
    } catch (e) {
      debugPrint('crossfade failed, falling back to hard cut: $e');
      _crossfading = false;
      _crossfadeIncoming = null;
      try {
        await incoming?.dispose();
      } catch (_) {}
      _queueIndex = nextIndex;
      queueIndex.value = nextIndex;
      await _startCurrent(prefetchAhead: true);
    }
  }

  void _abortCrossfade() {
    _crossfadeTimer?.cancel();
    _crossfadeTimer = null;
    _crossfading = false;
    final incoming = _crossfadeIncoming;
    _crossfadeIncoming = null;
    if (incoming != null) {
      unawaited(incoming.dispose());
    }
    _incomingBoundedSource?.dispose();
    _incomingBoundedSource = null;
    final outgoing = _crossfadeOutgoing;
    _crossfadeOutgoing = null;
    if (outgoing != null) {
      unawaited(outgoing.dispose());
    }
    _outgoingBoundedSource?.dispose();
    _outgoingBoundedSource = null;
    unawaited(_player?.setVolume(_effectiveVolume()));
  }

  Future<void> set8DEnabled(bool enabled) async {
    if (is8DEnabled.value == enabled) return;
    is8DEnabled.value = enabled;
    _bump();
    if (!_engineReady && enabled) await initEngine();
    await _invokeDsp('set8DEnabled', {'enabled': enabled});
    if (enabled) await _push8DParams();
  }

  Future<void> toggle8D() => set8DEnabled(!is8DEnabled.value);

  void update8DParameters({
    double? orbitSeconds,
    double? reverbMix,
    bool? rearLowPass,
  }) {
    final next = _settings.value.copyWith(
      orbitSeconds: orbitSeconds,
      reverbMix: reverbMix,
      rearLowPassEnabled: rearLowPass,
    );
    _settings.update(next);
  }

  void _onSettingsChanged() {
    if (_disposed) return;
    unawaited(_syncAllDspToNative());
  }

  Future<void> _syncAllDspToNative() async {
    await _invokeDsp('set8DEnabled', {'enabled': is8DEnabled.value});
    await _push8DParams();
    await _applyEqualizer();
    await _applyBassBoost();
  }

  Future<void> _push8DParams() async {
    final s = _settings.value;
    await _invokeDsp('update8DParameters', {
      'orbitSeconds': s.orbitSeconds.clamp(5.0, 20.0),
      'reverbMix': s.reverbMix.clamp(0.0, 0.5),
      'rearLowPass': s.rearLowPassEnabled,
    });
  }

  Future<void> _applyEqualizer() async {
    final s = _settings.value;
    await _invokeDsp('setEqualizer', {
      'enabled': s.eqEnabled,
      'gains': s.eqGains.map((g) => g.clamp(0.0, 4.0)).toList(),
    });
  }

  Future<void> _applyBassBoost() async {
    final s = _settings.value;
    await _invokeDsp('setBassBoost', {
      'boost': s.bassBoost.clamp(0.0, 4.0),
    });
  }

  void setEqualizer({
    bool? enabled,
    String? presetName,
    List<double>? gains,
  }) {
    var next = _settings.value;
    if (enabled != null) next = next.copyWith(eqEnabled: enabled);
    if (presetName != null) next = next.copyWith(eqPresetName: presetName);
    if (gains != null && gains.length == EqPreset.bandFrequencies.length) {
      next = next.copyWith(eqGains: gains, eqPresetName: 'Custom');
    }
    _settings.update(next);
  }

  void setBassBoost(double value) {
    _settings
        .update(_settings.value.copyWith(bassBoost: value.clamp(0.0, 4.0)));
  }

  Future<void> setVisualizerActive(bool active) async {
    if (active == _visualizerOn) return;
    _visualizerOn = active;
    if (active) {
      _fftSub ??= _fftEventChannel.receiveBroadcastStream().listen(
        (event) {
          if (_disposed || _fftController.isClosed) return;
          if (event is Float32List) {
            _fftController.add(event);
          } else if (event is List) {
            final converted = Float32List(event.length);
            for (var i = 0; i < event.length; i++) {
              converted[i] = (event[i] as num).toDouble();
            }
            _fftController.add(converted);
          }
        },
        onError: (Object _) {},
      );
    } else {
      await _fftSub?.cancel();
      _fftSub = null;
    }
    await _invokeDsp('setVisualizerActive', {'active': active});
  }

  Future<void> _invokeDsp(String method, Map<String, dynamic> args) async {
    if (_disposed) return;
    try {
      await _dspChannel.invokeMethod<void>(method, args);
    } on MissingPluginException {
      // Desktop / unit-test environments without Android host ignore DSP calls.
    } catch (e) {
      debugPrint('DSP channel "$method" skipped: $e');
    }
  }

  void setSleepTimer(Duration? duration) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    sleepRemaining.value = duration;
    if (duration == null) return;

    var remaining = duration;
    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      remaining -= const Duration(seconds: 1);
      sleepRemaining.value = remaining <= Duration.zero ? null : remaining;
      if (remaining > Duration.zero) return;

      timer.cancel();
      _sleepTimer = null;
      unawaited(_fadeOutAndPause());
    });
  }

  Future<void> _fadeOutAndPause() async {
    final player = _player;
    if (player != null && isPlaying.value) {
      try {
        const steps = 15;
        final base = _effectiveVolume();
        for (var i = steps - 1; i >= 0; i--) {
          if (_disposed || !isPlaying.value) break;
          await player.setVolume(base * (i / steps));
          await Future<void>.delayed(const Duration(milliseconds: 180));
        }
        await pause();
        await player.setVolume(_effectiveVolume());
        return;
      } catch (e) {
        debugPrint('sleep fade failed: $e');
      }
    }
    await pause();
  }

  void duck() {
    _duckMultiplier = 0.25;
    unawaited(_player?.setVolume(_effectiveVolume()));
  }

  void unduck() {
    _duckMultiplier = 1.0;
    unawaited(_player?.setVolume(_effectiveVolume()));
  }

  void setVolume(double value) {
    _userVolume = value.clamp(0.0, 1.0);
    unawaited(_player?.setVolume(_effectiveVolume()));
  }

  double _effectiveVolume() => (_userVolume * _duckMultiplier).clamp(0.0, 1.0);

  void setShuffle(bool enabled) {
    shuffleEnabled.value = enabled;
    _rebuildShuffleOrder(seedWith: _queueIndex);
    _bump();
  }

  void setRepeatMode(RepeatMode mode) {
    repeatMode.value = mode;
    _bump();
  }

  void cycleRepeatMode() {
    final next = switch (repeatMode.value) {
      RepeatMode.off => RepeatMode.all,
      RepeatMode.all => RepeatMode.one,
      RepeatMode.one => RepeatMode.off,
    };
    setRepeatMode(next);
  }

  void _bump() => stateRevision.value++;

  Future<void> disposeEngine() async {
    _disposed = true;
    _seekHintTimer?.cancel();
    _settings.removeListener(_onSettingsChanged);
    _abortCrossfade();
    _sleepTimer?.cancel();
    await _fftSub?.cancel();
    _fftSub = null;
    _unbindPlayerStreams();
    _activeBoundedSource?.dispose();
    _activeBoundedSource = null;
    await _fftController.close();
    final player = _player;
    _player = null;
    try {
      await player?.dispose();
    } catch (_) {}
  }
}
