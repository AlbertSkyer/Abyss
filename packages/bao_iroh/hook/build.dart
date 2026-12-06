import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_rust/native_toolchain_rust.dart';

import 'prebuilt.dart';

/// Builds rust/ (iroh, and the C interface lib/src/ffi.dart binds) for
/// the app's platform, for an app and for `dart test` alike. rustup has to
/// be there: it fetches the version rust/rust-toolchain.toml names. The
/// web has none.
///
/// CI may provide a library at `build/prebuilt/<target>/`. Only use it if
/// its source manifest matches this checkout; otherwise build with Cargo.
void main(List<String> arguments) async {
  await build(arguments, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    final root = Directory.fromUri(input.packageRoot);
    final sources = rustBuildInputs(root);
    output.dependencies.addAll(sources.map((file) => file.uri));
    final prebuilt = _prebuilt(input, output, root, sources);
    if (prebuilt != null) {
      output.assets.code.add(
        CodeAsset(
          package: input.packageName,
          name: 'src/ffi.dart',
          linkMode: DynamicLoadingBundled(),
          file: prebuilt.uri,
        ),
      );
      return;
    }
    await const RustBuilder(assetName: 'src/ffi.dart')
        .run(input: input, output: output);
  });
}

File? _prebuilt(
  BuildInput input,
  BuildOutputBuilder output,
  Directory root,
  List<File> sources,
) {
  final code = input.config.code;
  if (code.linkModePreference == LinkModePreference.static ||
      code.linkModePreference == LinkModePreference.preferStatic) {
    return null;
  }
  final triple = switch ((code.targetOS, code.targetArchitecture)) {
    (OS.android, Architecture.arm64) => 'aarch64-linux-android',
    (OS.android, Architecture.arm) => 'armv7-linux-androideabi',
    (OS.android, Architecture.x64) => 'x86_64-linux-android',
    (OS.iOS, Architecture.arm64) when code.iOS.targetSdk == IOSSdk.iPhoneOS =>
      'aarch64-apple-ios',
    (OS.iOS, Architecture.arm64)
        when code.iOS.targetSdk == IOSSdk.iPhoneSimulator =>
      'aarch64-apple-ios-sim',
    (OS.iOS, Architecture.x64) => 'x86_64-apple-ios',
    (OS.macOS, Architecture.arm64) => 'aarch64-apple-darwin',
    (OS.macOS, Architecture.x64) => 'x86_64-apple-darwin',
    (OS.windows, Architecture.arm64) => 'aarch64-pc-windows-msvc',
    (OS.windows, Architecture.x64) => 'x86_64-pc-windows-msvc',
    (OS.linux, Architecture.arm64) => 'aarch64-unknown-linux-gnu',
    (OS.linux, Architecture.x64) => 'x86_64-unknown-linux-gnu',
    _ => null,
  };
  if (triple == null) return null;
  final name = code.targetOS.libraryFileName(
    'bao_iroh',
    DynamicLoadingBundled(),
  );
  final dir = input.packageRoot.resolve('build/prebuilt/$triple/');
  final file = File.fromUri(dir.resolve(name));
  final stamp = File.fromUri(dir.resolve('checksums.sha256'));
  // Watch the cache files when present without making an absent optional
  // cache an always-dirty input to Flutter's build system.
  output.dependencies.addAll([
    if (file.existsSync()) file.uri,
    if (stamp.existsSync()) stamp.uri,
  ]);
  return prebuiltMatches(root, sources, file, stamp) ? file : null;
}
