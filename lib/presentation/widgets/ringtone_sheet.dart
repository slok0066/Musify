import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/theme/swiss_tokens.dart';
import '../../core/theme/tactile_decorations.dart';
import '../../data/models/lyrics.dart';
import '../../data/models/track.dart';
import '../../services/player/playback_service.dart';
import '../../services/ringtone_service.dart';
import '../../services/service_locator.dart';
import '../cubits/library_cubit.dart';
import 'sheet_components.dart';

/// Opens the fast ringtone trimmer with synced lyric timing selection.
Future<void> showRingtoneSheet(
  BuildContext context,
  Track track, {
  Duration? initialStart,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _RingtoneSheet(track: track, initialStart: initialStart),
  );
}

class _RingtoneSheet extends StatefulWidget {
  const _RingtoneSheet({
    required this.track,
    this.initialStart,
  });

  final Track track;
  final Duration? initialStart;

  @override
  State<_RingtoneSheet> createState() => _RingtoneSheetState();
}

class _RingtoneSheetState extends State<_RingtoneSheet>
    with WidgetsBindingObserver {
  static const List<int> _durations = [15, 20, 30];

  final ScrollController _lyricsScroll = ScrollController();
  final List<GlobalKey> _lineKeys = [];

  late final RingtoneService _service = locator<RingtoneService>();
  late final PlaybackService? _playback =
      locator.isRegistered<PlaybackService>() ? locator<PlaybackService>() : null;

  Future<String?>? _prepareFuture;
  String? _localPath;
  double? _downloadProgress;
  DateTime? _lastScrubAt;

  Lyrics? _lyrics;
  bool _loadingLyrics = true;

  Duration _trackDuration = Duration.zero;
  Duration _start = Duration.zero;
  int _clipSeconds = 20;

  bool _canWriteSettings = true;
  bool _previewing = false;
  bool _applying = false;
  bool _pendingApplyAfterSettings = false;
  String? _error;

  Duration get _clipDuration => Duration(seconds: _clipSeconds);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _trackDuration = widget.track.duration;
    _initStartOffset();
    _boot();
  }

  void _initStartOffset() {
    final seed = widget.initialStart ??
        (_playback?.currentTrack.value?.id == widget.track.id
            ? _playback!.position.value
            : Duration.zero);
    _start = RingtoneService.clampStart(
      desiredStart: seed,
      trackDuration: _trackDuration,
      clipDuration: _clipDuration,
    );
  }

  Future<void> _boot() async {
    // Run permission check, ExoPlayer preview warm-up, lyrics lookup, and local
    // `.m4a` staging concurrently so clicking, sliding, and applying stay instant.
    unawaited(_refreshPermission());
    unawaited(
      _service.warmPreview(
        widget.track,
        onDurationResolved: _applyResolvedDuration,
      ),
    );
    unawaited(_loadLyrics());
    _prepareFuture = _prepareAudio();
  }

  void _applyResolvedDuration(Duration dur) {
    if (!mounted || dur <= Duration.zero) return;
    if (_trackDuration > Duration.zero) return;
    setState(() {
      _trackDuration = dur;
      _start = RingtoneService.clampStart(
        desiredStart: _start,
        trackDuration: _trackDuration,
        clipDuration: _clipDuration,
      );
    });
  }

  Future<void> _refreshPermission() async {
    final allowed = await _service.canWriteSettings();
    if (!mounted) return;
    setState(() => _canWriteSettings = allowed);
  }

  Future<void> _loadLyrics() async {
    try {
      final lyrics = await _service.loadLyrics(widget.track);
      if (!mounted) return;
      setState(() {
        _lyrics = lyrics;
        _loadingLyrics = false;
        _lineKeys
          ..clear()
          ..addAll(
            List<GlobalKey>.generate(
              lyrics?.lines.length ?? 0,
              (_) => GlobalKey(),
            ),
          );
      });
      if (lyrics != null && lyrics.synced) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToWindow());
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingLyrics = false);
    }
  }

  Future<String?> _prepareAudio() async {
    try {
      final path = await _service.prepareAudio(
        widget.track,
        onProgress: (p) {
          if (!mounted) return;
          setState(() => _downloadProgress = p);
        },
      );
      if (!mounted) return path;

      Duration? probed;
      if (path != null && _trackDuration <= Duration.zero) {
        probed = await _service.probeDuration(path);
      }

      if (!mounted) return path;
      setState(() {
        _localPath = path;
        if (probed != null && probed > Duration.zero) {
          _trackDuration = probed;
          _start = RingtoneService.clampStart(
            desiredStart: _start,
            trackDuration: _trackDuration,
            clipDuration: _clipDuration,
          );
        }
      });
      return path;
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not load song audio');
      return null;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _pendingApplyAfterSettings) {
      _pendingApplyAfterSettings = false;
      _resumeAfterSettings();
    }
  }

  Future<void> _resumeAfterSettings() async {
    await _refreshPermission();
    if (!mounted) return;
    if (_canWriteSettings) {
      await _applyRingtone();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_service.stopPreview(disposePlayer: true));
    _lyricsScroll.dispose();
    super.dispose();
  }

  Future<void> _togglePreview() async {
    Haptics.tap();
    if (_previewing) {
      setState(() => _previewing = false);
      await _service.stopPreview();
      return;
    }
    await _playPreviewFrom(_start);
  }

  Future<void> _playPreviewFrom(Duration start) async {
    setState(() {
      _previewing = true;
      _error = null;
    });

    final ok = await _service.startPreview(
      track: widget.track,
      start: start,
      clipDuration: _clipDuration,
      onDurationResolved: _applyResolvedDuration,
      onEnded: () {
        if (mounted) setState(() => _previewing = false);
      },
    );
    if (!ok && mounted) {
      setState(() => _previewing = false);
    }
  }

  void _onSliderScrub(Duration target) {
    setState(() {
      _start = target;
      _previewing = true;
      _error = null;
    });
    final now = DateTime.now();
    if (_lastScrubAt != null &&
        now.difference(_lastScrubAt!) < const Duration(milliseconds: 95)) {
      return;
    }
    _lastScrubAt = now;
    unawaited(
      _service.scrubPreview(
        track: widget.track,
        start: target,
        clipDuration: _clipDuration,
        onDurationResolved: _applyResolvedDuration,
        onEnded: () {
          if (mounted) setState(() => _previewing = false);
        },
      ),
    );
  }

  void _selectLyricLine(LyricLine line) {
    final t = line.time;
    if (t == null) return;
    Haptics.tap();
    final clamped = RingtoneService.clampStart(
      desiredStart: t,
      trackDuration: _trackDuration,
      clipDuration: _clipDuration,
    );
    setState(() {
      _start = clamped;
      _error = null;
    });
    _scrollToWindow();
    unawaited(_playPreviewFrom(clamped));
  }

  void _scrollToWindow() {
    final lyrics = _lyrics;
    if (lyrics == null || !lyrics.synced || lyrics.lines.isEmpty) return;
    final idx = lyrics.activeIndex(_start + const Duration(milliseconds: 200));
    final targetIdx = idx < 0 ? 0 : idx;
    if (targetIdx >= _lineKeys.length) return;
    final ctx = _lineKeys[targetIdx].currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      alignment: 0.25,
    );
  }

  Future<void> _applyRingtone() async {
    if (_applying) return;
    Haptics.commit();
    await _service.stopPreview();

    if (!_canWriteSettings) {
      _pendingApplyAfterSettings = true;
      await _service.openWriteSettings();
      return;
    }

    setState(() {
      _applying = true;
      _previewing = false;
      _error = null;
    });

    final local = _localPath ?? await _prepareFuture;
    if (!mounted) return;
    if (local == null || local.isEmpty) {
      setState(() {
        _applying = false;
        _error = 'Audio unavailable offline — connect and try again.';
      });
      return;
    }

    final res = await _service.trimAndSetRingtone(
      inputPath: local,
      start: _start,
      clipDuration: _clipDuration,
      track: widget.track,
    );
    if (!mounted) return;

    if (res.needsPermission) {
      _pendingApplyAfterSettings = true;
      setState(() {
        _applying = false;
        _canWriteSettings = false;
      });
      return;
    }

    if (!res.ok) {
      setState(() {
        _applying = false;
        _error = res.error ?? 'Could not apply ringtone';
      });
      return;
    }

    if (locator.isRegistered<LibraryCubit>()) {
      locator<LibraryCubit>()
          .showToast('RINGTONE SET // ${widget.track.title.toUpperCase()}');
    }
    Navigator.of(context).maybePop();
  }

  static String _fmt(Duration d) {
    final clamped = d < Duration.zero ? Duration.zero : d;
    final mins = clamped.inMinutes.toString().padLeft(2, '0');
    final secs = clamped.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  @override
  Widget build(BuildContext context) {
    final t = SwissTokens.of(context);
    final totalSec = _trackDuration.inSeconds > 3
        ? _trackDuration.inSeconds.toDouble()
        : (_start.inSeconds + _clipSeconds + 30).toDouble();
    final maxStartSec = (totalSec - _clipSeconds).clamp(0.0, totalSec);
    final startSec = _start.inSeconds.toDouble().clamp(0.0, maxStartSec);
    final endDuration = _start + _clipDuration;

    return MusifySheetShell(
      maxHeightFactor: 0.90,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          MusifySheetHeader(
            title: 'SET RINGTONE',
            subtitle: '${widget.track.title} · ${widget.track.artist}',
            trailing: TactileIconKeycap(
              icon: Icons.close,
              size: 30,
              iconSize: 15,
              hapticOnPress: false,
              onPressed: () => Navigator.of(context).maybePop(),
            ),
          ),

          // Clip timing + duration block (flat surface, 1px hairline border)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              SwissGrid.lg,
              SwissGrid.md,
              SwissGrid.lg,
              SwissGrid.sm,
            ),
            child: Container(
              padding: const EdgeInsets.all(SwissGrid.md),
              decoration: BoxDecoration(
                color: t.surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: t.hairline, width: 1),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      TactileIconKeycap(
                        icon: _previewing
                            ? Icons.stop_rounded
                            : Icons.play_arrow_rounded,
                        size: 36,
                        iconSize: 20,
                        tooltip: _previewing ? 'Stop preview' : 'Preview clip',
                        onPressed: _togglePreview,
                      ),
                      const SizedBox(width: SwissGrid.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(
                                '${_fmt(_start)} → ${_fmt(endDuration)}',
                                style: SwissType.monoStrong.copyWith(
                                  color: t.ink,
                                  fontSize: 14,
                                ),
                              ),
                            ),
                            Text(
                              'CLIP WINDOW',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: SwissType.micro.copyWith(color: t.inkFaint),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: SwissGrid.xs),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final sec in _durations) ...[
                            if (sec != _durations.first)
                              const SizedBox(width: 6),
                            _DurationPill(
                              label: '${sec}S',
                              selected: _clipSeconds == sec,
                              onTap: () {
                                Haptics.tap();
                                setState(() {
                                  _clipSeconds = sec;
                                  _start = RingtoneService.clampStart(
                                    desiredStart: _start,
                                    trackDuration: _trackDuration,
                                    clipDuration: Duration(seconds: sec),
                                  );
                                });
                                if (_previewing) {
                                  unawaited(_playPreviewFrom(_start));
                                }
                              },
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: SwissGrid.xs),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 6,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 14,
                      ),
                      activeTrackColor: t.accent,
                      inactiveTrackColor: t.hairlineStrong,
                      thumbColor: t.accent,
                      overlayColor: t.accent.withValues(alpha: 0.14),
                    ),
                    child: Slider(
                      value: startSec,
                      min: 0,
                      max: maxStartSec > 0 ? maxStartSec : 1,
                      onChanged: maxStartSec <= 0
                          ? null
                          : (v) => _onSliderScrub(
                                Duration(seconds: v.round()),
                              ),
                      onChangeEnd: maxStartSec <= 0
                          ? null
                          : (v) {
                              final target = Duration(seconds: v.round());
                              setState(() => _start = target);
                              _scrollToWindow();
                              unawaited(_playPreviewFrom(target));
                            },
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Lyric picker
          Padding(
            padding: const EdgeInsets.fromLTRB(
              SwissGrid.lg,
              SwissGrid.xs,
              SwissGrid.lg,
              SwissGrid.xs,
            ),
            child: Row(
              children: [
                Text(
                  _loadingLyrics
                      ? 'LOADING LYRICS…'
                      : (_lyrics?.synced == true)
                          ? 'TAP A LYRIC TO SET START'
                          : 'TIMING VIA SLIDER ABOVE',
                  style: SwissType.micro.copyWith(
                    color: t.inkMuted,
                    letterSpacing: 1.0,
                  ),
                ),
                const Spacer(),
                if (_localPath == null && _downloadProgress != null)
                  Text(
                    'PREPARING ${(_downloadProgress! * 100).round()}%',
                    style: SwissType.mono.copyWith(
                      color: t.inkFaint,
                      fontSize: 11,
                    ),
                  ),
              ],
            ),
          ),

          Flexible(
            child: _LyricsPicker(
              loading: _loadingLyrics,
              lyrics: _lyrics,
              controller: _lyricsScroll,
              lineKeys: _lineKeys,
              start: _start,
              clipDuration: _clipDuration,
              onSelectLine: _selectLyricLine,
            ),
          ),

          if (!_canWriteSettings)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                SwissGrid.lg,
                SwissGrid.xs,
                SwissGrid.lg,
                0,
              ),
              child: Text(
                'Android requires "Modify system settings" permission once to change your ringtone.',
                style: SwissType.bodyXs.copyWith(color: t.inkMuted),
              ),
            ),

          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                SwissGrid.lg,
                SwissGrid.xs,
                SwissGrid.lg,
                0,
              ),
              child: Text(
                _error!,
                style: SwissType.bodyXs.copyWith(color: t.danger),
              ),
            ),

          Padding(
            padding: const EdgeInsets.fromLTRB(
              SwissGrid.lg,
              SwissGrid.md,
              SwissGrid.lg,
              SwissGrid.md,
            ),
            child: TactileKeycap(
              accent: true,
              glow: false,
              width: double.infinity,
              height: 48,
              onPressed: _applying ? null : _applyRingtone,
              child: Text(
                _applying
                    ? 'SETTING RINGTONE…'
                    : !_canWriteSettings
                        ? 'ALLOW SETTINGS & APPLY'
                        : 'SET AS RINGTONE',
                style: SwissType.label.copyWith(
                  color: t.accentInk,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.3,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DurationPill extends StatelessWidget {
  const _DurationPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = SwissTokens.of(context);
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? t.accent : t.surfaceRaised,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: selected ? t.accent : t.hairline,
            width: 1,
          ),
        ),
        child: Text(
          label,
          style: SwissType.micro.copyWith(
            color: selected ? t.accentInk : t.inkMuted,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

class _LyricsPicker extends StatelessWidget {
  const _LyricsPicker({
    required this.loading,
    required this.lyrics,
    required this.controller,
    required this.lineKeys,
    required this.start,
    required this.clipDuration,
    required this.onSelectLine,
  });

  final bool loading;
  final Lyrics? lyrics;
  final ScrollController controller;
  final List<GlobalKey> lineKeys;
  final Duration start;
  final Duration clipDuration;
  final ValueChanged<LyricLine> onSelectLine;

  @override
  Widget build(BuildContext context) {
    final t = SwissTokens.of(context);
    if (loading) {
      return ListView(
        padding: const EdgeInsets.symmetric(
          horizontal: SwissGrid.lg,
          vertical: SwissGrid.sm,
        ),
        children: [
          for (var i = 0; i < 6; i++) ...[
            SwissSkeleton(height: 18, width: 160 + (i % 3) * 55),
            const SizedBox(height: SwissGrid.md),
          ],
        ],
      );
    }

    final data = lyrics;
    if (data == null || data.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(SwissGrid.lg),
        child: Text(
          'No synced lyrics available for this song — use the timeline slider above to choose your start time.',
          style: SwissType.bodySm.copyWith(color: t.inkMuted),
        ),
      );
    }

    return ListView.builder(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(
        SwissGrid.lg,
        SwissGrid.xs,
        SwissGrid.lg,
        SwissGrid.md,
      ),
      itemCount: data.lines.length,
      itemBuilder: (context, i) {
        final line = data.lines[i];
        final inClip = data.synced &&
            RingtoneService.isLyricInClip(
              line,
              start: start,
              clipDuration: clipDuration,
            );
        final time = line.time;

        return GestureDetector(
          key: lineKeys.length > i ? lineKeys[i] : null,
          behavior: HitTestBehavior.opaque,
          onTap: time == null ? null : () => onSelectLine(line),
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 2),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: inClip ? t.surface : Colors.transparent,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: inClip ? t.hairline : Colors.transparent,
                width: 1,
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (time != null) ...[
                  SizedBox(
                    width: 44,
                    child: Text(
                      _RingtoneSheetState._fmt(time),
                      style: SwissType.mono.copyWith(
                        color: inClip ? t.ink : t.inkFaint,
                        fontSize: 11,
                        fontWeight: inClip ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Text(
                    line.text.isEmpty ? '…' : line.text,
                    style: SwissType.bodySm.copyWith(
                      color: inClip
                          ? t.ink
                          : (data.synced ? t.inkMuted : t.ink),
                      fontWeight: inClip ? FontWeight.w700 : FontWeight.w500,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
