import 'dart:convert';
import 'dart:io';

import 'package:cliptown_app/history/storage/local_clip_database.dart';
import 'package:cliptown_app/history/storage/storage_lifetime_lock.dart';
import 'package:flutter_test/flutter_test.dart';

import 'local_clip_database_test.dart' show textClip;

void main() {
  final executable = Platform.environment['CLIPTOWN_STORAGE_CLI'];
  test('real Rust CLI excludes active Flutter database and reacquires after close', () async {
    // Explicit qualification test: CI must supply the built CLI. A missing
    // executable in ordinary unit runs is not a cross-language pass.
    if (executable == null) {
      fail('CLIPTOWN_STORAGE_CLI must identify the built Rust executable');
    }
    expect(File(executable).existsSync(), isTrue);
    final dir = await Directory.systemTemp.createTemp('cliptown-interop');
    addTearDown(() => dir.delete(recursive: true));
    final database = LocalClipDatabase(
      '${dir.path}${Platform.pathSeparator}$localClipDatabaseFileName',
    );
    addTearDown(database.close);
    Future<ProcessResult> probe() => Process.run(
      executable,
      ['lock-check', '--dir', dir.path],
    ).timeout(const Duration(seconds: 15));

    await database.save([textClip('interop', 'synthetic lock test')]);
    final sentinel = File(
      '${dir.path}${Platform.pathSeparator}$storageLifetimeLockName',
    );
    expect(sentinel.existsSync(), isTrue);
    final busy = await probe();
    expect(busy.exitCode, 5, reason: '${busy.stdout}\n${busy.stderr}');
    expect(busy.stderr.toString(), contains('storage lifetime lock unavailable'));
    expect((await database.load()).single.id, 'interop');

    await database.close();
    final free = await probe();
    expect(free.exitCode, 0, reason: '${free.stdout}\n${free.stderr}');
    final result = jsonDecode(free.stdout as String) as Map<String, Object?>;
    expect(result['acquired_during_probe'], isTrue);
    expect(result['mutation_enabled'], isFalse);
    expect(sentinel.existsSync(), isTrue);
    final reopened = LocalClipDatabase(database.path);
    addTearDown(reopened.close);
    expect((await reopened.load()).single.id, 'interop');
    expect((await probe()).exitCode, 5);
  }, skip: executable == null ? 'requires separately built Rust CLI' : false);
}
