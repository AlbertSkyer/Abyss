import 'dart:async';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// Foreground-only 60fps clock for ambient theme particles.
///
/// - Pauses immediately when the window is unfocused (`inactive`), hidden,
///   paused, or detached, so background windows schedule zero frames and zero
///   timers.
/// - On high-refresh-rate displays (>75Hz, e.g. 120Hz/180Hz), paces frame
///   requests to ~60fps via a short [Timer] before scheduling the next vsync
///   callback, avoiding unnecessary high-refresh wakeups and redraws.
/// - On <=75Hz displays, syncs directly to vsync.
/// - Preserves elapsed time across pauses without jumping on resume.
class AmbientParticleClock with WidgetsBindingObserver {
  AmbientParticleClock({this.highRefreshOverride}) {
    final binding = WidgetsBinding.instance;
    _foreground = isForegroundLifecycle(binding.lifecycleState);
    binding.addObserver(this);
  }

  /// Target pacing interval on high-refresh-rate displays (>75Hz).
  /// Slightly below 16.67ms so the subsequent [scheduleFrameCallback] locks
  /// cleanly onto the 60fps vsync cadence (e.g. every 3rd vsync on 180Hz,
  /// every 2nd vsync on 120Hz).
  static const int highRefreshPaceMicros = 15500;

  /// Upper bound on a single frame delta so wake/stall gaps never jump.
  static const int _maxFrameDeltaMicros = 100000;

  final ValueNotifier<double> elapsed = ValueNotifier<double>(0.0);
  final bool? highRefreshOverride;

  bool _wanted = false;
  bool _foreground = true;
  bool _disposed = false;

  int? _frameCallbackId;
  Timer? _paceTimer;
  int? _lastNowMicros;
  int _elapsedMicros = 0;

  /// Whether a frame callback or pacing timer is currently active.
  bool get isRunning =>
      !_disposed && (_frameCallbackId != null || _paceTimer != null);

  /// Only `resumed` (or `null` before first lifecycle event) counts as active
  /// foreground; `inactive` (unfocused behind other windows), `hidden`,
  /// `paused`, and `detached` all pause ambient animations.
  static bool isForegroundLifecycle(AppLifecycleState? state) =>
      switch (state) {
        null || AppLifecycleState.resumed => true,
        AppLifecycleState.inactive ||
        AppLifecycleState.hidden ||
        AppLifecycleState.paused ||
        AppLifecycleState.detached => false,
      };

  bool get _shouldRun => !_disposed && _wanted && _foreground;

  bool get _isHighRefresh {
    if (highRefreshOverride case final forced?) return forced;
    try {
      for (final d in ui.PlatformDispatcher.instance.displays) {
        if (d.refreshRate > 75.0) return true;
      }
    } catch (_) {}
    return false;
  }

  void setActive(bool active) {
    if (_disposed || _wanted == active) return;
    _wanted = active;
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    final fg = isForegroundLifecycle(state);
    if (fg == _foreground) return;
    _foreground = fg;
    _sync();
  }

  void _sync() {
    if (_shouldRun) {
      if (!isRunning) _scheduleNextFrame();
    } else {
      _stopScheduling();
    }
  }

  void _stopScheduling() {
    _paceTimer?.cancel();
    _paceTimer = null;
    if (_frameCallbackId case final id?) {
      _frameCallbackId = null;
      SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    }
    _lastNowMicros = null;
  }

  void _scheduleNextFrame() {
    if (!_shouldRun || _frameCallbackId != null) return;
    _paceTimer?.cancel();
    _paceTimer = null;
    _frameCallbackId = SchedulerBinding.instance.scheduleFrameCallback(
      _onFrame,
    );
  }

  void _onFrame(Duration _) {
    _frameCallbackId = null;
    if (!_shouldRun) {
      _lastNowMicros = null;
      return;
    }

    final now = clock.now().microsecondsSinceEpoch;
    final prev = _lastNowMicros;
    _lastNowMicros = now;
    if (prev != null) {
      final delta = now - prev;
      if (delta > 0) {
        _elapsedMicros += delta > _maxFrameDeltaMicros
            ? _maxFrameDeltaMicros
            : delta;
        elapsed.value = _elapsedMicros / 1e6;
      }
    }

    if (!_shouldRun) return;
    if (_isHighRefresh) {
      _paceTimer = Timer(
        const Duration(microseconds: highRefreshPaceMicros),
        _onPaceTimer,
      );
    } else {
      _scheduleNextFrame();
    }
  }

  void _onPaceTimer() {
    _paceTimer = null;
    if (_shouldRun) _scheduleNextFrame();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _stopScheduling();
    WidgetsBinding.instance.removeObserver(this);
    elapsed.dispose();
  }
}
