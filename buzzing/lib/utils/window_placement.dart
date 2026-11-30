import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:sp_util/sp_util.dart';
import 'package:window_manager/window_manager.dart';

/// Persists the main window bounds and computes a display-aware default size.
///
/// The stock 800x600 window is too small for the desktop workspace. The first
/// launch now uses ~78% of the primary display, later launches restore the
/// user's last windowed bounds.
class WindowPlacement {
  WindowPlacement._();

  static const _boundsKey = 'main_window_bounds_v1';
  static const _maximizedKey = 'main_window_maximized_v1';

  static Future<WindowPlacementState> load() async {
    List<Display> displays = const [];
    Display? primary;
    try {
      displays = await screenRetriever.getAllDisplays();
      primary = await screenRetriever.getPrimaryDisplay();
    } catch (_) {
      // Screen information is best-effort; fall back to a safe desktop size.
    }

    final saved = _readBounds(displays);
    final defaultSize = _defaultSize(primary);
    final minimumSize = _minimumSize(primary);
    return WindowPlacementState(
      options: WindowOptions(
        size: saved?.size ?? defaultSize,
        center: saved == null,
        backgroundColor: Colors.transparent,
        skipTaskbar: false,
        titleBarStyle: TitleBarStyle.hidden,
        minimumSize: minimumSize,
      ),
      bounds: saved,
      maximized: SpUtil.getBool(_maximizedKey) ?? false,
    );
  }

  static Future<void> apply(WindowPlacementState state) async {
    if (state.bounds != null) {
      await windowManager.setBounds(state.bounds!);
    }
    if (state.maximized) {
      await windowManager.maximize();
    }
  }

  /// Save the current normal bounds. Maximized/full-screen windows keep the
  /// last windowed bounds so unmaximizing after restart is not full-screen.
  static Future<void> save() async {
    try {
      final maximized = await windowManager.isMaximized();
      final fullScreen = await windowManager.isFullScreen();
      SpUtil.putBool(_maximizedKey, maximized || fullScreen);
      if (maximized || fullScreen) return;
      final bounds = await windowManager.getBounds();
      if (bounds.width < 200 || bounds.height < 200) return;
      SpUtil.putString(
        _boundsKey,
        jsonEncode([bounds.left, bounds.top, bounds.width, bounds.height]),
      );
    } catch (_) {
      // Never block window close on persistence errors.
    }
  }

  static Rect? _readBounds(List<Display> displays) {
    final raw = SpUtil.getString(_boundsKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final values = (jsonDecode(raw) as List).cast<num>();
      if (values.length != 4) return null;
      var rect = Rect.fromLTWH(
        values[0].toDouble(),
        values[1].toDouble(),
        values[2].toDouble(),
        values[3].toDouble(),
      );
      final display = _bestDisplay(rect, displays);
      if (display == null) return null;
      final area = _visibleArea(display);
      final minSize = _minimumSize(display);
      final width = rect.width.clamp(
        math.min(minSize.width, area.width),
        area.width,
      );
      final height = rect.height.clamp(
        math.min(minSize.height, area.height),
        area.height,
      );
      final left = rect.left.clamp(area.left, area.right - width).toDouble();
      final top = rect.top.clamp(area.top, area.bottom - height).toDouble();
      rect = Rect.fromLTWH(left, top, width.toDouble(), height.toDouble());
      return rect;
    } catch (_) {
      return null;
    }
  }

  static Display? _bestDisplay(Rect rect, List<Display> displays) {
    Display? best;
    double bestArea = 0;
    for (final display in displays) {
      final overlap = rect.intersect(_visibleArea(display));
      final area = overlap.width * overlap.height;
      if (overlap.width >= 160 && overlap.height >= 120 && area > bestArea) {
        best = display;
        bestArea = area;
      }
    }
    return best;
  }

  static Rect _visibleArea(Display display) {
    final position = display.visiblePosition ?? Offset.zero;
    final size = display.visibleSize ?? display.size;
    return Rect.fromLTWH(position.dx, position.dy, size.width, size.height);
  }

  static Size _defaultSize(Display? display) {
    if (display == null) return const Size(1280, 800);
    final area = _visibleArea(display);
    final availableWidth = math.max(720.0, area.width - 80);
    final availableHeight = math.max(520.0, area.height - 100);
    final maxWidth = math.min(1600.0, availableWidth);
    final maxHeight = math.min(1000.0, availableHeight);
    final minWidth = math.min(960.0, maxWidth);
    final minHeight = math.min(640.0, maxHeight);
    final width = (availableWidth * 0.78).clamp(minWidth, maxWidth);
    final height = (availableHeight * 0.82).clamp(minHeight, maxHeight);
    return Size(width, height);
  }

  static Size _minimumSize(Display? display) {
    if (display == null) return const Size(960, 640);
    final area = _visibleArea(display);
    return Size(
      math.min(960, math.max(640, area.width - 40)),
      math.min(640, math.max(480, area.height - 80)),
    );
  }
}

class WindowPlacementState {
  const WindowPlacementState({
    required this.options,
    required this.bounds,
    required this.maximized,
  });

  final WindowOptions options;
  final Rect? bounds;
  final bool maximized;
}
