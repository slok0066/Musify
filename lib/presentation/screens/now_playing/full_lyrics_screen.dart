import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../../core/theme/swiss_tokens.dart';
import '../../../core/theme/tactile_decorations.dart';
import '../../../data/models/lyrics.dart';
import '../../../data/models/track.dart';
import '../../../data/repositories/music_repository.dart';
import '../../../services/player/playback_service.dart';
import '../../../services/service_locator.dart';
import '../../cubits/player_cubit.dart';
import '../../widgets/ringtone_sheet.dart';
import '../../widgets/tactile_slider.dart';

/// Scrolls [controller] inside its own viewport so the line at [index] sits
/// near 35% from the top, without disturbing any outer ancestor scrollable.
void revealLyricLine({
  required ScrollController controller,
  required List<GlobalKey> keys,
  required int index,
  required int totalLines,
  required bool Function() isMounted,
  bool allowEstimate = true,
}) {
  if (!isMounted() || !controller.hasClients) return;
  if (index < 0 || index >= keys.length) return;
  final pos = controller.position;
  final keyContext = keys[index].currentContext;
  if (keyContext != null) {
    final renderObject = keyContext.findRenderObject();
    if (renderObject == null || !renderObject.attached) return;
    final viewport = RenderAbstractViewport.of(renderObject);
    final revealed = viewport.getOffsetToReveal(renderObject, 0.35);
    final target =
        revealed.offset.clamp(pos.minScrollExtent, pos.maxScrollExtent);
    if ((target - pos.pixels).abs() < 1.0) return;
    controller.animateTo(
      target,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
    return;
  }
  if (!allowEstimate || totalLines <= 1) return;
  final totalHeight = pos.maxScrollExtent + pos.viewportDimension;
  final approx =
      (totalHeight * (index / totalLines) - pos.viewportDimension * 0.35)
          .clamp(pos.minScrollExtent, pos.maxScrollExtent);
  controller.jumpTo(approx);
  WidgetsBinding.instance.addPostFrameCallback((_) {
    revealLyricLine(
      controller: controller,
      keys: keys,
      index: index,
      totalLines: totalLines,
      isMounted: isMounted,
      allowEstimate: false,
    );
  });
}

/// Dedicated Spotify-style full-screen lyrics view with live sync, tap-to-seek,
/// long-press ringtone trimming, and compact transport controls.
class FullLyricsScreen extends StatefulWidget {
  const FullLyricsScreen({
    required this.track,
    this.lyrics,
    super.key,
  });

  final Track track;
  final Lyrics? lyrics;

  @override
  State<FullLyricsScreen> createState() => _FullLyricsScreenState();
}

class _FullLyricsScreenState extends State<FullLyricsScreen> {
  final ScrollController _scroll = ScrollController();
  final List<GlobalKey> _lineKeys = [];

  late Track _track = widget.track;
  Lyrics? _lyrics;
  bool _loading = false;
  bool _failed = false;
  int _active = -1;
  String? _loadToken;

  bool _userScrolling = false;
  Timer? _resumeFollowTimer;

  @override
  void initState() {
    super.initState();
    final initial = widget.lyrics;
    if (initial != null) {
      _applyLyrics(initial);
    } else {
      _loadLyrics(_track);
    }
  }

  @override
  void dispose() {
    _resumeFollowTimer?.cancel();
    _detachPosition();
    _scroll.dispose();
    super.dispose();
  }

  void _detachPosition() {
    if (locator.isRegistered<PlaybackService>()) {
      locator<PlaybackService>().position.removeListener(_onPosition);
    }
  }

  void _applyLyrics(Lyrics? lyrics) {
    _detachPosition();
    _lineKeys
      ..clear()
      ..addAll(
        List<GlobalKey>.generate(
          lyrics?.lines.length ?? 0,
          (_) => GlobalKey(),
        ),
      );
    setState(() {
      _lyrics = lyrics;
      _loading = false;
      _failed = lyrics == null;
      _active = -1;
    });
    if (lyrics != null &&
        lyrics.synced &&
        locator.isRegistered<PlaybackService>()) {
      locator<PlaybackService>().position.addListener(_onPosition);
      _onPosition(jump: true);
    }
  }

  Future<void> _loadLyrics(Track track) async {
    final token = track.id;
    _loadToken = token;
    _detachPosition();
    setState(() {
      _lyrics = null;
      _loading = true;
      _failed = false;
      _active = -1;
      _lineKeys.clear();
    });

    try {
      if (!locator.isRegistered<MusicRepository>()) {
        if (!mounted || _loadToken != token) return;
        setState(() {
          _loading = false;
          _failed = true;
        });
        return;
      }
      final lyrics = await locator<MusicRepository>().lyricsFor(track);
      if (!mounted || _loadToken != token) return;
      _applyLyrics(lyrics);
    } catch (_) {
      if (!mounted || _loadToken != token) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  void _onPosition({bool jump = false}) {
    final lyrics = _lyrics;
    if (lyrics == null || !lyrics.synced || !mounted) return;
    if (!locator.isRegistered<PlaybackService>()) return;
    final index = lyrics.activeIndex(locator<PlaybackService>().position.value);
    if (index == _active && !jump) return;
    setState(() => _active = index);
    if (_userScrolling || index < 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      revealLyricLine(
        controller: _scroll,
        keys: _lineKeys,
        index: index,
        totalLines: lyrics.lines.length,
        isMounted: () => mounted,
      );
    });
  }

  void _onUserScrollStart() {
    _resumeFollowTimer?.cancel();
    _userScrolling = true;
  }

  void _onUserScrollEnd() {
    _resumeFollowTimer?.cancel();
    _resumeFollowTimer = Timer(const Duration(seconds: 4), () {
      if (!mounted) return;
      _userScrolling = false;
      final lyrics = _lyrics;
      if (lyrics != null && lyrics.synced && _active >= 0) {
        revealLyricLine(
          controller: _scroll,
          keys: _lineKeys,
          index: _active,
          totalLines: lyrics.lines.length,
          isMounted: () => mounted,
        );
      }
    });
  }

  void _openRingtoneSheet([Duration? explicitStart]) {
    Haptics.commit();
    final lyrics = _lyrics;
    final seed = explicitStart ??
        ((lyrics != null &&
                lyrics.synced &&
                _active >= 0 &&
                _active < lyrics.lines.length)
            ? lyrics.lines[_active].time
            : null);
    showRingtoneSheet(context, _track, initialStart: seed);
  }

  @override
  Widget build(BuildContext context) {
    final t = SwissTokens.of(context);
    final lyrics = _lyrics;

    return BlocListener<PlayerCubit, PlayerState>(
      listenWhen: (prev, next) =>
          next.track != null && prev.track?.id != next.track?.id,
      listener: (context, state) {
        final nextTrack = state.track!;
        _userScrolling = false;
        _resumeFollowTimer?.cancel();
        setState(() => _track = nextTrack);
        _loadLyrics(nextTrack);
      },
      child: Scaffold(
        backgroundColor: t.bg,
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  SwissGrid.sm,
                  SwissGrid.sm,
                  SwissGrid.sm,
                  SwissGrid.sm,
                ),
                child: Row(
                  children: [
                    TactileIconKeycap(
                      icon: Icons.keyboard_arrow_down,
                      size: 44,
                      iconSize: 26,
                      ghost: true,
                      tint: t.ink,
                      tooltip: 'Close lyrics',
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: SwissGrid.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _track.title,
                            style: SwissType.title.copyWith(color: t.ink),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _track.displayArtist,
                            style:
                                SwissType.bodySm.copyWith(color: t.inkMuted),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: SwissGrid.sm),
                    TactileIconKeycap(
                      icon: Icons.notifications_active_outlined,
                      size: 44,
                      iconSize: 20,
                      ghost: true,
                      tint: t.ink,
                      tooltip: 'Set ringtone',
                      onPressed: () => _openRingtoneSheet(),
                    ),
                  ],
                ),
              ),
              const Hairline(),
              Expanded(
                child: _buildLyricsBody(t, lyrics),
              ),
              const _CompactPlaybackBar(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLyricsBody(SwissTokens t, Lyrics? lyrics) {
    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: SwissGrid.gutter,
          vertical: SwissGrid.xl,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < 6; i++) ...[
              SwissSkeleton(height: 20, width: 170 + (i % 3) * 55),
              if (i < 5) const SizedBox(height: SwissGrid.lg),
            ],
          ],
        ),
      );
    }

    if (_failed || lyrics == null || lyrics.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: SwissGrid.xxl),
          child: Text(
            'No lyrics found for “${_track.title}”.\nTap the bell above to trim any section as a ringtone.',
            textAlign: TextAlign.center,
            style: SwissType.body.copyWith(color: t.inkMuted, height: 1.5),
          ),
        ),
      );
    }

    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification is ScrollStartNotification &&
            notification.dragDetails != null) {
          _onUserScrollStart();
        } else if (notification is ScrollEndNotification && _userScrolling) {
          _onUserScrollEnd();
        }
        return false;
      },
      child: ListView.builder(
        controller: _scroll,
        padding: const EdgeInsets.symmetric(
          horizontal: SwissGrid.gutter,
          vertical: SwissGrid.xl,
        ),
        itemCount: lyrics.lines.length,
        itemBuilder: (context, i) {
          final line = lyrics.lines[i];
          final active = lyrics.synced && i == _active;
          final isPast = lyrics.synced && _active >= 0 && i < _active;

          return GestureDetector(
            key: _lineKeys[i],
            behavior: HitTestBehavior.opaque,
            onTap: line.time == null
                ? null
                : () {
                    Haptics.tap();
                    _resumeFollowTimer?.cancel();
                    _userScrolling = false;
                    context.read<PlayerCubit>().seek(line.time!);
                  },
            onLongPress: line.time == null
                ? null
                : () => _openRingtoneSheet(line.time),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Text(
                line.text.isEmpty ? '…' : line.text,
                style: SwissType.displaySm.copyWith(
                  color: !lyrics.synced
                      ? t.ink
                      : active
                          ? t.accent
                          : (isPast ? t.inkFaint : t.inkMuted),
                  fontSize: !lyrics.synced ? 18 : (active ? 22 : 19),
                  fontWeight: active
                      ? FontWeight.w700
                      : (lyrics.synced ? FontWeight.w600 : FontWeight.w500),
                  height: 1.38,
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _CompactPlaybackBar extends StatelessWidget {
  const _CompactPlaybackBar();

  @override
  Widget build(BuildContext context) {
    final t = SwissTokens.of(context);
    final player = context.read<PlayerCubit>();

    return Container(
      decoration: BoxDecoration(
        color: t.bg,
        border: Border(top: BorderSide(color: t.hairline, width: 1)),
      ),
      padding: const EdgeInsets.fromLTRB(
        SwissGrid.gutter,
        SwissGrid.sm,
        SwissGrid.gutter,
        SwissGrid.md,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          BlocBuilder<PlayerCubit, PlayerState>(
            buildWhen: (previous, next) =>
                previous.position != next.position ||
                previous.duration != next.duration ||
                previous.buffered != next.buffered ||
                previous.canSeek != next.canSeek ||
                previous.bufferedFraction != next.bufferedFraction,
            builder: (context, state) => TactileSeekBar(
              position: state.position,
              duration: state.duration,
              buffered: state.bufferedFraction,
              enabled: state.canSeek,
              onSeek: player.seek,
              onSeekHint: player.seekHint,
            ),
          ),
          const SizedBox(height: SwissGrid.xs),
          BlocSelector<PlayerCubit, PlayerState, (bool, bool)>(
            selector: (s) => (s.isPlaying, s.isBuffering),
            builder: (context, status) {
              final (isPlaying, isBuffering) = status;
              return TactileIconKeycap(
                icon: isPlaying
                    ? Icons.pause
                    : (isBuffering ? Icons.hourglass_top : Icons.play_arrow),
                size: 52,
                iconSize: 28,
                accent: true,
                tooltip: isPlaying ? 'Pause' : 'Play',
                onPressed: player.togglePlayPause,
              );
            },
          ),
        ],
      ),
    );
  }
}
