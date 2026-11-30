import 'dart:io';

import 'package:baocode/browser/extension_store.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/build_macos.dart' show writeEditionXcconfig;

void main() {
  test('writeEditionXcconfig writes Abyss overrides and cleans up for BaoCode', () {
    final temp = Directory.systemTemp.createTempSync('abyss-macos-xcconfig-');
    addTearDown(() => temp.deleteSync(recursive: true));

    writeEditionXcconfig(temp, abyss: true);
    final file = File('${temp.path}/macos/Runner/Configs/Edition.xcconfig');
    expect(file.existsSync(), isTrue);
    final content = file.readAsStringSync();
    expect(content, contains('APP_PRODUCT_NAME = Abyss'));
    expect(content, contains('PRODUCT_NAME = Abyss'));
    expect(content, contains('APP_BUNDLE_IDENTIFIER = dev.abyss.desktop'));
    expect(content, contains('PRODUCT_BUNDLE_IDENTIFIER = dev.abyss.desktop'));
    expect(content, contains('APP_URL_SCHEME = abyss'));
    expect(content, contains('APP_ICON_NAME = AppIcon-Abyss'));
    expect(content, contains('APP_BROWSER_HOST = abyss-browser-host'));
    expect(content, contains('APP_BROWSER_SOCKET = abyss-browser.sock'));
    expect(content, contains('OTHER_SWIFT_FLAGS = \$(inherited) -DABYSS'));

    writeEditionXcconfig(temp, abyss: false);
    expect(file.existsSync(), isFalse);
  });

  test('macOS Abyss icon asset catalog is complete', () {
    const dir = 'macos/Runner/Assets.xcassets/AppIcon-Abyss.appiconset';
    expect(File('$dir/Contents.json').existsSync(), isTrue);
    for (final size in [16, 32, 64, 128, 256, 512, 1024]) {
      expect(
        File('$dir/app_icon_$size.png').existsSync(),
        isTrue,
        reason: 'Missing app_icon_$size.png',
      );
    }
  });

  test('macOS native configs and targets are edition-parameterized', () {
    final appInfo = File('macos/Runner/Configs/AppInfo.xcconfig').readAsStringSync();
    expect(appInfo, contains('#include? "Edition.xcconfig"'));
    expect(appInfo, contains('APP_ICON_NAME = AppIcon'));
    expect(appInfo, contains('APP_BROWSER_HOST = baocode-browser-host'));

    final finderXcconfig = File(
      'macos/FinderExtension/FinderExtension.xcconfig',
    ).readAsStringSync();
    expect(finderXcconfig, contains('#include? "../Runner/Configs/Edition.xcconfig"'));

    final runnerPlist = File('macos/Runner/Info.plist').readAsStringSync();
    expect(runnerPlist, contains(r'$(APP_URL_SCHEME)'));
    expect(runnerPlist, contains(r'$(PRODUCT_BUNDLE_IDENTIFIER)'));
    expect(runnerPlist, contains(r'$(PRODUCT_NAME)'));

    final finderPlist = File(
      'macos/FinderExtension/Info.plist',
    ).readAsStringSync();
    expect(finderPlist, contains(r'$(APP_PRODUCT_NAME)'));
    expect(finderPlist, contains(r'$(PRODUCT_COPYRIGHT)'));

    final pbxproj = File(
      'macos/Runner.xcodeproj/project.pbxproj',
    ).readAsStringSync();
    expect(pbxproj, contains(r'ASSETCATALOG_COMPILER_APPICON_NAME = "$(APP_ICON_NAME)";'));
    expect(
      pbxproj,
      contains(r'PRODUCT_BUNDLE_IDENTIFIER = "$(APP_BUNDLE_IDENTIFIER).FinderExtension";'),
    );
    expect(
      pbxproj,
      contains(r'"$(TARGET_BUILD_DIR)/$(EXECUTABLE_FOLDER_PATH)/$(APP_BROWSER_HOST)"'),
    );
    expect(pbxproj, isNot(contains('dev.baocode.desktop.FinderExtension')));

    final buildHost = File('macos/BrowserBridge/build_host.sh').readAsStringSync();
    expect(buildHost, contains('APP_BROWSER_HOST'));
    expect(buildHost, contains('APP_BROWSER_SOCKET'));
    expect(buildHost, contains('BROWSER_SOCKET_NAME'));

    final hostC = File('macos/BrowserBridge/host.c').readAsStringSync();
    expect(hostC, contains('BROWSER_SOCKET_NAME'));
  });

  test('macOS Swift sources gate Abyss identity with #if ABYSS', () {
    for (final path in [
      'macos/FinderExtension/FinderSync.swift',
      'macos/Runner/AppDelegate.swift',
      'macos/Runner/AppWindows.swift',
      'macos/Runner/MainFlutterWindow.swift',
      'macos/Runner/HangWatchdog.swift',
    ]) {
      final text = File(path).readAsStringSync();
      expect(text, contains('#if ABYSS'), reason: '$path missing #if ABYSS');
    }
  });

  test('Dart macOS edition and extension paths support Abyss', () {
    if (Platform.isMacOS) {
      expect(AppEdition.hasBrowserExtension, isTrue);
      expect(
        ExtensionStore.unpackedPath,
        endsWith('Resources/browser_extension/unpacked'),
      );
    }
  });
}
