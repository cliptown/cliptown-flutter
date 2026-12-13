import 'package:flutter/material.dart';

/// Upper bound on characters rendered for one clip. Clips can be megabytes;
/// laying all of that out inside a list row would stall the UI.
const int maxPreviewCharacters = 20000;

/// Tallest an expanded clip preview gets before it scrolls internally.
const double expandedPreviewMaxHeight = 360;

/// The text of one clip row (item 7).
///
/// Collapsed ([expansion] == 0), the text is limited to [collapsedLines] with
/// an ellipsis and **never scrolls**, so wheel scrolling over the history list
/// is never captured by a row. Expanded ([expansion] animates to 1, after a
/// double-click, or a single click on the selected row), the preview grows to
/// show the whole clip, up to [maxExpandedHeight]; only then, and only when
/// the clip is longer than that, does it scroll inside the row. The scrollbar
/// is shown only while the pointer is over the text.
class ClipContentPreview extends StatefulWidget {
  const ClipContentPreview({
    super.key,
    required this.text,
    this.style,
    this.collapsedLines = 3,
    this.expansion = 0,
    this.maxExpandedHeight = expandedPreviewMaxHeight,
    this.wrapWhenExpanded = true,
  });

  final String text;
  final TextStyle? style;
  final int collapsedLines;

  /// Expansion progress, 0 (collapsed) to 1 (fully expanded).
  final double expansion;

  /// Height cap of the fully expanded preview.
  final double maxExpandedHeight;

  /// When false, an expanded clip keeps its long lines whole and scrolls
  /// sideways as well as down, so wide text is not squeezed by the row.
  final bool wrapWhenExpanded;

  @override
  State<ClipContentPreview> createState() => _ClipContentPreviewState();
}

class _ClipContentPreviewState extends State<ClipContentPreview> {
  final ScrollController _scrollController = ScrollController();
  final ScrollController _horizontalController = ScrollController();
  bool _hovering = false;

  @override
  void didUpdateWidget(ClipContentPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    final collapsedNow = widget.expansion <= 0 && oldWidget.expansion > 0;
    if ((collapsedNow || oldWidget.text != widget.text) &&
        _scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
    if ((collapsedNow || oldWidget.text != widget.text) &&
        _horizontalController.hasClients) {
      _horizontalController.jumpTo(0);
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _horizontalController.dispose();
    super.dispose();
  }

  void _setHovering(bool hovering) {
    if (_hovering != hovering) setState(() => _hovering = hovering);
  }

  String get _displayText {
    final text = widget.text;
    if (text.length <= maxPreviewCharacters) return text;
    final cut = safePreviewCut(text, maxPreviewCharacters);
    final hidden = text.length - cut;
    return '${text.substring(0, cut)}\n… $hidden more characters (copy the clip to get all of it)';
  }

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    final text = _displayText;
    return LayoutBuilder(
      builder: (context, constraints) {
        TextPainter painter({int? maxLines, bool wrap = true}) => TextPainter(
          text: TextSpan(text: text, style: style),
          maxLines: maxLines,
          ellipsis: maxLines == null ? null : '…',
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: wrap ? constraints.maxWidth : double.infinity);

        final clipped = painter(maxLines: widget.collapsedLines);
        final overflows = clipped.didExceedMaxLines;
        final collapsedHeight = clipped.height;
        clipped.dispose();

        // Text that fits needs no expansion at all.
        if (widget.expansion <= 0 || !overflows) {
          if (!overflows) {
            return Text(
              text,
              key: const Key('clip-preview-text'),
              style: style,
            );
          }
          return Tooltip(
            message:
                'Double-click the row (or click it again once selected) to '
                'show the whole clip. Click anywhere else to shrink it.',
            child: Text(
              text,
              key: const Key('clip-preview-collapsed'),
              maxLines: widget.collapsedLines,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          );
        }

        final wrap = widget.wrapWhenExpanded;
        final full = painter(wrap: wrap);
        // Unwrapped text gets room below its last line for the sideways bar.
        final fullHeight = full.height + (wrap ? 0 : 12);
        // + the right padding, so the last characters clear the scrollbar.
        final fullWidth = full.width + 12;
        full.dispose();
        final target = fullHeight < widget.maxExpandedHeight
            ? fullHeight
            : widget.maxExpandedHeight;
        final progress = widget.expansion.clamp(0.0, 1.0);
        final height =
            collapsedHeight +
            (target - collapsedHeight).clamp(0.0, double.infinity) * progress;
        // Scroll only once fully open and only when the clip is taller than
        // the cap: no nested scrolling while the row animates.
        final scrollable = progress >= 1 && fullHeight > height + 0.5;
        final scrollableSideways =
            !wrap && progress >= 1 && fullWidth > constraints.maxWidth + 0.5;

        return MouseRegion(
          onEnter: (_) => _setHovering(true),
          onExit: (_) => _setHovering(false),
          child: SizedBox(
            key: const Key('clip-preview-expanded'),
            // Full width, so the scrollbar sits at the right edge of the row
            // however short the lines are.
            width: double.infinity,
            height: height,
            child: ScrollConfiguration(
              // The explicit Scrollbar below is the only one shown.
              behavior: ScrollConfiguration.of(
                context,
              ).copyWith(scrollbars: false),
              child: Scrollbar(
                key: const Key('clip-preview-scrollbar'),
                controller: _scrollController,
                thumbVisibility: scrollable && _hovering,
                // The sideways bar sits at the bottom of the box (not the bottom
                // of the text): it listens to the inner, horizontal scroll view.
                child: Scrollbar(
                  key: const Key('clip-preview-horizontal-scrollbar'),
                  controller: _horizontalController,
                  thumbVisibility: scrollableSideways && _hovering,
                  notificationPredicate: (notification) =>
                      notification.depth == 1,
                  child: SingleChildScrollView(
                    controller: _scrollController,
                    primary: false,
                    physics: scrollable
                        ? null
                        : const NeverScrollableScrollPhysics(),
                    child: wrap
                        ? Padding(
                            padding: const EdgeInsets.only(right: 12),
                            child: Text(text, style: style),
                          )
                        : SingleChildScrollView(
                            key: const Key('clip-preview-horizontal'),
                            controller: _horizontalController,
                            scrollDirection: Axis.horizontal,
                            primary: false,
                            physics: scrollableSideways
                                ? null
                                : const NeverScrollableScrollPhysics(),
                            child: Padding(
                              padding: const EdgeInsets.only(
                                right: 12,
                                bottom: 12,
                              ),
                              child: Text(text, style: style, softWrap: false),
                            ),
                          ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// A cut index at or below [limit] that never splits a UTF-16 surrogate pair:
/// a lone surrogate is malformed text that the engine may refuse to lay out.
int safePreviewCut(String text, int limit) {
  if (text.length <= limit) return text.length;
  final last = text.codeUnitAt(limit - 1);
  final isHighSurrogate = last >= 0xD800 && last <= 0xDBFF;
  return isHighSurrogate ? limit - 1 : limit;
}
