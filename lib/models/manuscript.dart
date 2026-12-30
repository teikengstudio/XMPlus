import '../services/app_log.dart';
import 'xmly_models.dart';

class Manuscript {
  final String content;
  final List<ManuscriptSegment> segments;

  const Manuscript({required this.content, this.segments = const []});

  /// The service's paragraph text is authoritative; word pieces only add timing.
  static Manuscript? fromTimedJson(Object? value) {
    AppLog.instance.trace(
      'lib/models/manuscript.dart::Manuscript.fromTimedJson',
    );
    if (value is! List) {
      throw const XmlyException('protocol', '定时文稿响应格式无效');
    }
    final paragraphs = <({int index, ManuscriptSegment segment})>[];
    var hasText = false;
    for (final (index, raw) in value.indexed) {
      if (raw is! Map || raw['text'] is! String) {
        throw const XmlyException('protocol', '定时文稿段落格式无效');
      }
      final start = _time(raw['start']), end = _time(raw['end']);
      if (end < start) {
        throw const XmlyException('protocol', '定时文稿段落时间无效');
      }
      final text = raw['text'] as String;
      hasText = hasText || text.trim().isNotEmpty;
      final pieces = raw['wordPieces'];
      if (pieces != null && pieces is! List) {
        throw const XmlyException('protocol', '定时文稿词语格式无效');
      }
      final words = <({int index, ManuscriptWord word})>[];
      var cursor = 0;
      if (pieces is List) {
        for (final (wordIndex, piece) in pieces.indexed) {
          if (piece is! Map || piece['word'] is! String) {
            throw const XmlyException('protocol', '定时文稿词语格式无效');
          }
          final wordStart = _time(piece['start']);
          final wordEnd = _time(piece['end']);
          if (wordEnd < wordStart) {
            throw const XmlyException('protocol', '定时文稿词语时间无效');
          }
          final word = piece['word'] as String;
          if (word.isEmpty) continue;
          final offset = text.indexOf(word, cursor);
          // Unaligned recognition pieces must not replace or truncate the text.
          if (offset < 0) continue;
          cursor = offset + word.length;
          words.add((
            index: wordIndex,
            word: ManuscriptWord(
              start: wordStart,
              end: wordEnd,
              text: word,
              offset: offset,
            ),
          ));
        }
      }
      words.sort((a, b) {
        AppLog.instance.trace(
          'lib/models/manuscript.dart::Manuscript.fromTimedJson.closure#1',
        );
        final time = a.word.start.compareTo(b.word.start);
        return time != 0 ? time : a.index.compareTo(b.index);
      });
      paragraphs.add((
        index: index,
        segment: ManuscriptSegment(
          start: start,
          end: end,
          text: text,
          words: List.unmodifiable([for (final entry in words) entry.word]),
        ),
      ));
    }
    if (!hasText) return null;
    paragraphs.sort((a, b) {
      AppLog.instance.trace(
        'lib/models/manuscript.dart::Manuscript.fromTimedJson.closure#2',
      );
      final time = a.segment.start.compareTo(b.segment.start);
      return time != 0 ? time : a.index.compareTo(b.index);
    });
    final segments = List<ManuscriptSegment>.unmodifiable([
      for (final entry in paragraphs) entry.segment,
    ]);
    return Manuscript(
      content: [for (final segment in segments) segment.text].join('\n\n'),
      segments: segments,
    );
  }

  static int _time(Object? value) {
    AppLog.instance.trace('lib/models/manuscript.dart::Manuscript._time');
    if (value is! int || value < 0) {
      throw const XmlyException('protocol', '定时文稿时间格式无效');
    }
    return value;
  }
}

class ManuscriptSegment {
  final int start;
  final int end;
  final String text;
  final List<ManuscriptWord> words;

  const ManuscriptSegment({
    required this.start,
    required this.end,
    required this.text,
    this.words = const [],
  });
}

class ManuscriptWord {
  final int start;
  final int end;
  final String text;
  final int offset;

  const ManuscriptWord({
    required this.start,
    required this.end,
    required this.text,
    required this.offset,
  });
}
