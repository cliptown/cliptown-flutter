import 'dart:io';

import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import 'quick_paste_controller.dart';

/// The platform panel for quick paste.
QuickPastePanelPort platformQuickPastePanel() => Platform.isMacOS
    ? const MacQuickPastePanel()
    : WindowManagerQuickPastePanel();

/// macOS: native borderless, transparent, floating panel (see
/// `QuickPastePanelChannel` in `macos/Runner/MainFlutterWindow.swift`).
final class MacQuickPastePanel implements QuickPastePanelPort {
  const MacQuickPastePanel();

  static const MethodChannel _channel = MethodChannel('cliptown/quick_paste');

  @override
  Future<bool> enter() async =>
      await _channel.invokeMethod<bool>('enter') ?? false;

  @override
  Future<void> exit({required bool returnFocus}) => _channel.invokeMethod<void>(
    'exit',
    <String, Object?>{'returnFocus': returnFocus},
  );
}

/// Windows and Linux: a small always-on-top window (not transparent).
final class WindowManagerQuickPastePanel implements QuickPastePanelPort {
  Rect? _bounds;
  bool _wasVisible = false;

  @override
  Future<bool> enter() async {
    _wasVisible = await windowManager.isVisible();
    final focused = _wasVisible && await windowManager.isFocused();
    _bounds = await windowManager.getBounds();
    await windowManager.setMinimumSize(const Size(560, 200));
    await windowManager.setSize(const Size(780, 230));
    await windowManager.center();
    await windowManager.setAlwaysOnTop(true);
    await windowManager.show();
    await windowManager.focus();
    return focused;
  }

  @override
  Future<void> exit({required bool returnFocus}) async {
    await windowManager.setAlwaysOnTop(false);
    if (_bounds case final bounds?) await windowManager.setBounds(bounds);
    if (returnFocus || !_wasVisible) await windowManager.hide();
  }
}
