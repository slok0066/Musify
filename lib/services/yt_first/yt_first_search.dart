import '../../core/utils/formatters.dart';

/// A YouTube title split into the app's title + primary artist fields.
class ParsedYtTitle {
  const ParsedYtTitle({required this.title, required this.artist});

  final String title;
  final String artist;
}

/// Best-effort normalisation of YouTube video titles:
/// `Kesariya - Arijit Singh (Official Video)` -> `Kesariya` / `Arijit Singh`.
class YtTitles {
  const YtTitles._();

  static final RegExp _noiseGroup = RegExp(
    r'[\(\[](?:[^\)\]]*\b(?:official|lyrics?|lyrical|audio|video|visuali[sz]er|full\s*(?:song|video)|remaster(?:ed)?|hd|4k|8k|slowed|reverb|bass\s*boosted)\b[^\)\]]*)[\)\]]',
    caseSensitive: false,
  );
  static final RegExp _separator = RegExp(r'\s+(?:[-–—|]|//)\s+');
  static final RegExp _spaces = RegExp(r'\s+');
  static final RegExp _edgePunctuation = RegExp(r'^[\s\-–—|]+|[\s\-–—|]+$');
  static final RegExp _noiseStart = RegExp(
    r'^(?:official|lyrics?|lyrical|audio|video|music|full\s*(?:song|video)|visuali[sz]er|remaster|from\b)',
    caseSensitive: false,
  );
  static final RegExp _hashtag = RegExp(r'#\S+');

  static ParsedYtTitle parse(String rawTitle, String fallbackArtist) {
    final original = _tidy(rawTitle.replaceAll(_hashtag, ' '));
    final uploader = _cleanUploader(_tidy(fallbackArtist));

    var title = _tidy(original.replaceAll(_noiseGroup, ' '));
    var artist = '';

    final parts = title
        .split(_separator)
        .map(_tidy)
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.length == 2) {
      final left = parts[0];
      final right = parts[1];
      if (_noiseStart.hasMatch(right)) {
        // `Song - Official Video`: the right side is not an artist.
        title = left;
      } else if (_noiseStart.hasMatch(left)) {
        // `Official Video - Song`: the left side is not a title.
        title = right;
      } else {
        title = left;
        artist = right;
      }
    } else if (parts.length > 2) {
      // Multi-pipe Indian/YouTube titles like `Song | Movie | Cast | Singer`:
      // keep the clean non-noise opening title rather than dumping all credits.
      final firstClean = parts.firstWhere(
        (p) => !_noiseStart.hasMatch(p),
        orElse: () => parts.first,
      );
      title = firstClean;
    }

    if (title.isEmpty) title = original.isEmpty ? 'Unknown' : original;
    if (artist.isEmpty) artist = uploader.isEmpty ? 'Unknown' : uploader;
    return ParsedYtTitle(title: title, artist: artist);
  }

  static String _cleanUploader(String raw) {
    return raw
        .replaceAll(RegExp(r'\s*-\s*Topic$', caseSensitive: false), '')
        .replaceAll(RegExp(r'VEVO$', caseSensitive: false), '')
        .trim();
  }

  static String _tidy(String raw) {
    if (raw.trim().isEmpty) return '';
    return Fmt.cleanTitle(raw)
        .replaceAll(_edgePunctuation, '')
        .replaceAll(_spaces, ' ')
        .trim();
  }
}

enum YtContainer { mp4, webm, other }

/// One audio URL from either resolver, carrying the UA that obtained it.
class YtAudioCandidate {
  const YtAudioCandidate({
    required this.itag,
    required this.container,
    required this.codec,
    required this.bitrateKbps,
    required this.url,
    required this.userAgent,
    required this.source,
    this.contentLength,
  });

  final int itag;
  final YtContainer container;
  final String codec;
  final int bitrateKbps;
  final String url;
  final String userAgent;
  final int? contentLength;

  /// `innertube_android`, `piped`, or `youtube_explode_<client>`; used in failure logs.
  final String source;

  bool get isMp4 => container == YtContainer.mp4;

  bool get isAacMp4 {
    final c = codec.toLowerCase();
    return isMp4 && (c.contains('mp4a') || c.contains('aac'));
  }
}

/// AAC/MP4 first (itag 140 ahead of every other stream), then any MP4, then
/// WebM; highest bitrate first inside each group.
List<YtAudioCandidate> rankYtAudio(Iterable<YtAudioCandidate> input) {
  final out = input.toList()
    ..sort((a, b) {
      final byContainer = _score(b) - _score(a);
      if (byContainer != 0) return byContainer;
      return b.bitrateKbps.compareTo(a.bitrateKbps);
    });
  return out;
}

int _score(YtAudioCandidate candidate) {
  if (candidate.itag == 140) return 3;
  if (candidate.isAacMp4) return 2;
  if (candidate.isMp4) return 1;
  return 0;
}

