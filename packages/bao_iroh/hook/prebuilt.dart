import 'dart:io';

import 'package:crypto/crypto.dart';

/// Rust inputs covered by the prebuilt cache, excluding Cargo's output tree.
List<File> rustBuildInputs(Directory package) {
  final rust = Directory.fromUri(package.uri.resolve('rust/'));
  return [
    for (final entry in rust.listSync(followLinks: false))
      if (entry is File)
        entry
      else if (entry is Directory && entry.uri != rust.uri.resolve('target/'))
        ...entry
            .listSync(recursive: true, followLinks: false)
            .whereType<File>(),
  ];
}

/// The producer stamps the sources and the binary, not their timestamps.
/// Missing or mismatching stamps (including legacy prebuilts) are cache misses.
bool prebuiltMatches(
  Directory package,
  List<File> sources,
  File binary,
  File stamp,
) {
  if (!stamp.existsSync() || !binary.existsSync()) return false;
  final prefixLength = package.uri.pathSegments.length - 1;
  final actual = [
    for (final file in [...sources, binary])
      '${sha256.convert(file.readAsBytesSync())} *'
          '${file.uri.pathSegments.skip(prefixLength).join('/')}',
  ]..sort();
  final expected = stamp.readAsLinesSync()..sort();
  if (actual.length != expected.length) return false;
  for (var i = 0; i < actual.length; i++) {
    if (actual[i] != expected[i]) return false;
  }
  return true;
}
