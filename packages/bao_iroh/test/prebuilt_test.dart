import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../hook/prebuilt.dart';

void main() {
  test('prebuilt requires a matching source and binary manifest', () {
    final package = Directory.systemTemp.createTempSync('bao-iroh-prebuilt-');
    addTearDown(() => package.deleteSync(recursive: true));

    File write(String relative, String contents) =>
        File.fromUri(package.uri.resolve(relative))
          ..createSync(recursive: true)
          ..writeAsStringSync(contents);

    final source = write('rust/src/lib.rs', 'new source');
    write('rust/target/release/ignored', 'build output');
    const binaryPath = 'build/prebuilt/target/bao_iroh.dll';
    final binary = write(binaryPath, 'new binary');
    final stamp = File.fromUri(
      package.uri.resolve('build/prebuilt/target/checksums.sha256'),
    );
    String entry(File file, String path) =>
        '${sha256.convert(file.readAsBytesSync())} *$path';
    bool usable() =>
        prebuiltMatches(package, rustBuildInputs(package), binary, stamp);

    expect(usable(), isFalse, reason: 'legacy cache has no stamp');
    stamp.writeAsStringSync(
      '${entry(source, 'rust/src/lib.rs')}\n${entry(binary, binaryPath)}\n',
    );
    expect(usable(), isTrue);

    binary.writeAsStringSync('old binary');
    expect(usable(), isFalse, reason: 'stale binary with a current stamp');
    binary.writeAsStringSync('new binary');

    final added = write('rust/Cargo.lock', 'new dependency');
    expect(usable(), isFalse, reason: 'a Rust input was added');
    added.deleteSync();
    source.writeAsStringSync('changed source');
    expect(usable(), isFalse, reason: 'a Rust input was changed');
  });
}
