import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io' show Directory, File;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/data_dir.dart';

/// Which background artwork preset is displayed under the Obsidian Shaula theme.
enum ShaulaArtworkMode {
  /// Transparent official standing art anchored on the right third.
  standing,

  /// Full-bleed official Season 4 solo watchtower visual with dark scrim.
  kv4,

  /// User-selected local image file with dark scrim.
  custom,
}

/// Live, persisted visual customization state for the Obsidian Shaula theme.
///
/// Only listened to when [ThemeSurfaceStyle.obsidianShaula] is active, keeping
/// all other themes at zero overhead.
class ShaulaThemeController extends ChangeNotifier {
  ShaulaThemeController._();

  static const standingAsset = 'assets/themes/shaula_standing.webp';
  static const kv4Asset = 'assets/themes/shaula_kv4.webp';

  static final ShaulaThemeController _instance = ShaulaThemeController._();
  static ShaulaThemeController get instance {
    _instance._ensureLoaded();
    return _instance;
  }

  bool _loaded = false;
  ShaulaArtworkMode _artworkMode = ShaulaArtworkMode.standing;
  double _artworkOpacity = 0.78;
  double _glassClarity = 0.72;
  String? _customArtworkPath;
  bool _particlesEnabled = true;
  bool _runningBeamEnabled = true;
  bool _companionEnabled = true;
  bool _companionSpeechExpanded = true;

  ShaulaArtworkMode get artworkMode => _artworkMode;
  double get artworkOpacity => _artworkOpacity;
  double get glassClarity => _glassClarity;
  String? get customArtworkPath => _customArtworkPath;
  bool get particlesEnabled => _particlesEnabled;
  bool get runningBeamEnabled => _runningBeamEnabled;
  bool get companionEnabled => _companionEnabled;
  bool get companionSpeechExpanded => _companionSpeechExpanded;

  File get _prefsFile =>
      File(p.join(DataDirectory.current.stateDir, 'shaula_theme.json'));

  void _ensureLoaded() {
    if (_loaded) return;
    _loaded = true;
    try {
      final file = _prefsFile;
      if (!file.existsSync()) return;
      final raw = jsonDecode(file.readAsStringSync());
      if (raw is! Map<String, dynamic>) return;
      final modeName = raw['artworkMode'];
      if (modeName is String) {
        for (final mode in ShaulaArtworkMode.values) {
          if (mode.name == modeName) {
            _artworkMode = mode;
            break;
          }
        }
      }
      if (raw['artworkOpacity'] case final num v) {
        _artworkOpacity = v.toDouble().clamp(0.0, 1.0);
      }
      if (raw['glassClarity'] case final num v) {
        _glassClarity = v.toDouble().clamp(0.0, 1.0);
      }
      if (raw['customArtworkPath'] case final String path
          when path.isNotEmpty) {
        _customArtworkPath = path;
      }
      if (raw['particlesEnabled'] case final bool v) _particlesEnabled = v;
      if (raw['runningBeamEnabled'] case final bool v) _runningBeamEnabled = v;
      if (raw['companionEnabled'] case final bool v) _companionEnabled = v;
      if (raw['companionSpeechExpanded'] case final bool v) {
        _companionSpeechExpanded = v;
      }
      if (_artworkMode == ShaulaArtworkMode.custom &&
          (_customArtworkPath == null ||
              !File(_customArtworkPath!).existsSync())) {
        _artworkMode = ShaulaArtworkMode.standing;
      }
    } catch (_) {
      // Corrupt or unreadable state file falls back cleanly to defaults.
    }
  }

  void _save() {
    try {
      final dir = Directory(DataDirectory.current.stateDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      _prefsFile.writeAsStringSync(
        jsonEncode({
          'artworkMode': _artworkMode.name,
          'artworkOpacity': _artworkOpacity,
          'glassClarity': _glassClarity,
          'customArtworkPath': _customArtworkPath,
          'particlesEnabled': _particlesEnabled,
          'runningBeamEnabled': _runningBeamEnabled,
          'companionEnabled': _companionEnabled,
          'companionSpeechExpanded': _companionSpeechExpanded,
        }),
      );
    } catch (_) {
      // Ignore disk errors in restricted/read-only environments.
    }
  }

  void setArtworkMode(ShaulaArtworkMode mode) {
    _ensureLoaded();
    if (_artworkMode == mode) return;
    _artworkMode = mode;
    _save();
    notifyListeners();
  }

  void setArtworkOpacity(double value) {
    _ensureLoaded();
    final clamped = value.clamp(0.0, 1.0);
    if ((_artworkOpacity - clamped).abs() < 0.001) return;
    _artworkOpacity = clamped;
    _save();
    notifyListeners();
  }

  void setGlassClarity(double value) {
    _ensureLoaded();
    final clamped = value.clamp(0.0, 1.0);
    if ((_glassClarity - clamped).abs() < 0.001) return;
    _glassClarity = clamped;
    _save();
    notifyListeners();
  }

  void setCustomArtworkPath(String path) {
    _ensureLoaded();
    _customArtworkPath = path;
    _artworkMode = ShaulaArtworkMode.custom;
    _save();
    notifyListeners();
  }

  void setParticlesEnabled(bool value) {
    _ensureLoaded();
    if (_particlesEnabled == value) return;
    _particlesEnabled = value;
    _save();
    notifyListeners();
  }

  void setRunningBeamEnabled(bool value) {
    _ensureLoaded();
    if (_runningBeamEnabled == value) return;
    _runningBeamEnabled = value;
    _save();
    notifyListeners();
  }

  void setCompanionEnabled(bool value) {
    _ensureLoaded();
    if (_companionEnabled == value) return;
    _companionEnabled = value;
    _save();
    notifyListeners();
  }

  void toggleCompanionSpeech() {
    _ensureLoaded();
    _companionSpeechExpanded = !_companionSpeechExpanded;
    _save();
    notifyListeners();
  }

  @visibleForTesting
  void resetForTest() {
    _loaded = true;
    _artworkMode = ShaulaArtworkMode.standing;
    _artworkOpacity = 0.78;
    _glassClarity = 0.72;
    _customArtworkPath = null;
    _particlesEnabled = true;
    _runningBeamEnabled = true;
    _companionEnabled = true;
    _companionSpeechExpanded = true;
    notifyListeners();
  }
}
