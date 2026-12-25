import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io' show Directory, File;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/data_dir.dart';

/// Which Made in Abyss epic scenery preset is displayed under Obsidian Abyss.
enum AbyssArtworkMode {
  /// Layer 4 Goblet of Giants: colossal misty cavern with tiny lone figure.
  goblet,

  /// Full aerial view of Orth encircling the bottomless Abyss chasm at sunset.
  chasm,

  /// 21:9 Orth cliff & waterfalls overlooking the Great Pit.
  orth,

  /// Cliffside wooden lookout balcony gazing out over the Abyss chasm.
  lyza,

  /// User-selected local image file.
  custom,
}

/// Live, persisted visual customization state for the Obsidian Abyss theme.
///
/// Only listened to when [ThemeSurfaceStyle.obsidianAbyss] is active, keeping
/// all other themes at zero overhead.
class AbyssThemeController extends ChangeNotifier {
  AbyssThemeController._();

  static const gobletAsset = 'assets/themes/abyss_goblet.jpg';
  static const chasmAsset = 'assets/themes/abyss_chasm.jpg';
  static const orthAsset = 'assets/themes/abyss_orth.jpg';
  static const lyzaAsset = 'assets/themes/abyss_lyza.jpg';

  static final AbyssThemeController _instance = AbyssThemeController._();
  static AbyssThemeController get instance {
    _instance._ensureLoaded();
    return _instance;
  }

  bool _loaded = false;
  AbyssArtworkMode _artworkMode = AbyssArtworkMode.goblet;
  double _artworkOpacity = 0.86;
  double _glassClarity = 0.78;
  String? _customArtworkPath;
  bool _particlesEnabled = true;
  bool _runningBeamEnabled = true;
  bool _depthMeterEnabled = true;
  bool _depthLogExpanded = true;

  AbyssArtworkMode get artworkMode => _artworkMode;
  double get artworkOpacity => _artworkOpacity;
  double get glassClarity => _glassClarity;
  String? get customArtworkPath => _customArtworkPath;
  bool get particlesEnabled => _particlesEnabled;
  bool get runningBeamEnabled => _runningBeamEnabled;
  bool get depthMeterEnabled => _depthMeterEnabled;
  bool get depthLogExpanded => _depthLogExpanded;

  String get activeBuiltInAsset => switch (_artworkMode) {
    AbyssArtworkMode.goblet => gobletAsset,
    AbyssArtworkMode.chasm => chasmAsset,
    AbyssArtworkMode.orth => orthAsset,
    AbyssArtworkMode.lyza => lyzaAsset,
    AbyssArtworkMode.custom => gobletAsset,
  };

  File get _prefsFile =>
      File(p.join(DataDirectory.current.stateDir, 'abyss_theme.json'));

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
        for (final mode in AbyssArtworkMode.values) {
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
      if (raw['depthMeterEnabled'] case final bool v) _depthMeterEnabled = v;
      if (raw['depthLogExpanded'] case final bool v) _depthLogExpanded = v;
      if (_artworkMode == AbyssArtworkMode.custom &&
          (_customArtworkPath == null ||
              !File(_customArtworkPath!).existsSync())) {
        _artworkMode = AbyssArtworkMode.goblet;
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
          'depthMeterEnabled': _depthMeterEnabled,
          'depthLogExpanded': _depthLogExpanded,
        }),
      );
    } catch (_) {
      // Ignore disk errors in restricted/read-only environments.
    }
  }

  void setArtworkMode(AbyssArtworkMode mode) {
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
    _artworkMode = AbyssArtworkMode.custom;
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

  void setDepthMeterEnabled(bool value) {
    _ensureLoaded();
    if (_depthMeterEnabled == value) return;
    _depthMeterEnabled = value;
    _save();
    notifyListeners();
  }

  void toggleDepthLogExpanded() {
    _ensureLoaded();
    _depthLogExpanded = !_depthLogExpanded;
    _save();
    notifyListeners();
  }

  @visibleForTesting
  void resetForTest() {
    _loaded = true;
    _artworkMode = AbyssArtworkMode.goblet;
    _artworkOpacity = 0.86;
    _glassClarity = 0.78;
    _customArtworkPath = null;
    _particlesEnabled = true;
    _runningBeamEnabled = true;
    _depthMeterEnabled = true;
    _depthLogExpanded = true;
    notifyListeners();
  }
}
