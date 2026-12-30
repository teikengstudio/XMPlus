import 'package:flutter/material.dart';

import '../common/widgets/app_scrollbar.dart';
import '../models/manuscript.dart';
import '../services/app_log.dart';

class TimedManuscriptReader extends StatefulWidget {
  const TimedManuscriptReader({
    required this.manuscript,
    required this.position,
    required this.onSeek,
    super.key,
  });

  final Manuscript manuscript;
  final int position;
  final ValueChanged<int>? onSeek;

  @override
  State<TimedManuscriptReader> createState() {
    AppLog.instance.trace(
      'lib/pages/timed_manuscript_reader.dart::TimedManuscriptReader.createState',
    );
    return _TimedManuscriptReaderState();
  }
}

class _TimedManuscriptReaderState extends State<TimedManuscriptReader> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    AppLog.instance.trace(
      'lib/pages/timed_manuscript_reader.dart::_TimedManuscriptReaderState.dispose',
    );
    _scroll.dispose();
    super.dispose();
  }

  int _activeSegment() {
    AppLog.instance.trace(
      'lib/pages/timed_manuscript_reader.dart::_TimedManuscriptReaderState._activeSegment',
    );
    final segments = widget.manuscript.segments;
    var low = 0, high = segments.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (segments[mid].start <= widget.position) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    final index = low - 1;
    return index >= 0 && widget.position < segments[index].end ? index : -1;
  }

  TextSpan _paragraph(ManuscriptSegment segment, bool active) {
    AppLog.instance.trace(
      'lib/pages/timed_manuscript_reader.dart::_TimedManuscriptReaderState._paragraph',
    );
    if (!active || segment.words.isEmpty) return TextSpan(text: segment.text);
    final words = segment.words;
    var low = 0, high = words.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (words[mid].start <= widget.position) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    if (low == 0 || widget.position >= words[low - 1].end) {
      return TextSpan(text: segment.text);
    }
    final word = words[low - 1];
    final colors = Theme.of(context).colorScheme;
    return TextSpan(
      children: [
        TextSpan(text: segment.text.substring(0, word.offset)),
        TextSpan(
          text: word.text,
          style: TextStyle(
            color: colors.onPrimaryContainer,
            backgroundColor: colors.primaryContainer,
          ),
        ),
        TextSpan(text: segment.text.substring(word.offset + word.text.length)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    AppLog.instance.trace(
      'lib/pages/timed_manuscript_reader.dart::_TimedManuscriptReaderState.build',
    );
    final active = _activeSegment();
    final theme = Theme.of(context);
    return SelectionArea(
      child: AppScrollbar(
        controller: _scroll,
        child: ListView.builder(
          key: const ValueKey('timedManuscriptScroll'),
          controller: _scroll,
          padding: const EdgeInsets.symmetric(vertical: 12),
          itemCount: widget.manuscript.segments.length,
          itemBuilder: (context, index) {
            AppLog.instance.trace(
              'lib/pages/timed_manuscript_reader.dart::_TimedManuscriptReaderState.build.closure#1',
            );
            final segment = widget.manuscript.segments[index];
            return Semantics(
              hint: '播放这一段',
              child: InkWell(
                key: ValueKey('manuscriptSegment:$index'),
                onTap: widget.onSeek == null
                    ? null
                    : () {
                        AppLog.instance.trace(
                          'lib/pages/timed_manuscript_reader.dart::_TimedManuscriptReaderState.build.closure#1.closure#1',
                        );
                        widget.onSeek!(segment.start);
                      },
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Text.rich(
                    _paragraph(segment, index == active),
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontSize: 17,
                      height: 1.9,
                      color: index == active
                          ? theme.colorScheme.onSurface
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
