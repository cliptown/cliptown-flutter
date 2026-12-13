import 'dart:async';
import 'package:flutter/material.dart';

import '../history/clip_item.dart';
import '../ui/thumbnail_cache.dart';
import 'quick_paste_controller.dart';

/// Wraps the app: while quick paste is open, the app is kept (offstage, so
/// its state survives) and only the floating panel is painted over a
/// transparent window.
class QuickPasteLayer extends StatelessWidget {
  const QuickPasteLayer({
    super.key,
    required this.controller,
    required this.child,
  });

  final QuickPasteController? controller;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final controller = this.controller;
    if (controller == null) return child;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => Stack(
        fit: StackFit.expand,
        children: <Widget>[
          Offstage(offstage: controller.isOpen, child: child),
          if (controller.isOpen) QuickPasteOverlay(controller: controller),
        ],
      ),
    );
  }
}

/// The floating panel: up to five recent clips, numbered 1–5.
class QuickPasteOverlay extends StatefulWidget {
  const QuickPasteOverlay({super.key, required this.controller});

  final QuickPasteController controller;

  @override
  State<QuickPasteOverlay> createState() => _QuickPasteOverlayState();
}

class _QuickPasteOverlayState extends State<QuickPasteOverlay> {
  final FocusNode _focus = FocusNode(debugLabel: 'quick-paste');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final theme = Theme.of(context);
    final items = controller.items;
    final surprise = controller.trigger == QuickPasteTrigger.surprise;
    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: (_, event) => controller.handleKey(event),
      child: Material(
        type: MaterialType.transparency,
        child: Center(
          child: Container(
            key: const Key('quick-paste-panel'),
            constraints: const BoxConstraints(maxWidth: 760),
            margin: const EdgeInsets.all(12),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
            decoration: BoxDecoration(
              color: const Color(0xe60b1424),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: Colors.white12),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  surprise ? 'New from another device' : 'Paste a recent clip',
                  key: const Key('quick-paste-title'),
                  style: theme.textTheme.titleSmall,
                ),
                const SizedBox(height: 10),
                SizedBox(
                  height: 112,
                  child: Row(
                    children: <Widget>[
                      for (final (index, clip) in items.indexed) ...<Widget>[
                        if (index > 0) const SizedBox(width: 8),
                        Expanded(
                          child: _QuickPasteTile(
                            key: Key('quick-paste-item-${index + 1}'),
                            number: index + 1,
                            clip: clip,
                            selected: index == controller.index,
                            onTap: () =>
                                unawaited(controller.choose(index + 1)),
                          ),
                        ),
                      ],
                      // Fewer than five: tiles keep their size.
                      for (
                        var i = items.length;
                        i < QuickPasteController.size;
                        i++
                      )
                        const Expanded(child: SizedBox.shrink()),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '1–${items.length} or ←/→ and Return to copy, then paste. '
                  'Esc closes.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _QuickPasteTile extends StatelessWidget {
  const _QuickPasteTile({
    super.key,
    required this.number,
    required this.clip,
    required this.selected,
    required this.onTap,
  });

  final int number;
  final ClipItem clip;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final text = switch (clip.kind) {
      ClipKind.image => clip.title,
      ClipKind.files =>
        clip.fileUris.map((uri) => uri.split('/').last).join(', '),
      _ => clip.text ?? clip.title,
    };
    return Semantics(
      selected: selected,
      button: true,
      label: 'Clip $number',
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 90),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: selected
                ? scheme.primary.withValues(alpha: 0.22)
                : Colors.white.withValues(alpha: 0.04),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected ? scheme.primary : Colors.white10,
              width: selected ? 2 : 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '$number',
                style: theme.textTheme.labelLarge?.copyWith(
                  color: selected ? scheme.primary : scheme.onSurfaceVariant,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 4),
              Expanded(
                child: clip.kind == ClipKind.image && clip.dataBase64 != null
                    ? _Thumb(clip: clip)
                    : Text(
                        text.trim(),
                        maxLines: 4,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Thumb extends StatelessWidget {
  const _Thumb({required this.clip});

  final ClipItem clip;

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(6),
    child: Image.memory(
      thumbnailBytes(clip),
      // Thumbnail-size decode only (see the history list).
      cacheHeight: (72 * MediaQuery.devicePixelRatioOf(context)).ceil(),
      fit: BoxFit.cover,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => const Icon(Icons.image_outlined),
    ),
  );
}
