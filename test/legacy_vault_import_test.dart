import 'dart:io';

import 'package:cliptown_app/history/clip_item.dart';
import 'package:cliptown_app/history/encrypted_clip_repository.dart';
import 'package:cliptown_app/history/sqlite_clip_repository.dart';
import 'package:cliptown_app/history/storage/eviction_planner.dart';
import 'package:cliptown_app/history/storage/legacy_vault_import.dart';
import 'package:cliptown_app/history/storage/local_clip_database.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemorySecretStore implements VaultSecretStore {
  final Map<String, String> values = <String, String>{};
  int reads = 0;

  @override
  Future<void> delete(String key) async => values.remove(key);

  @override
  Future<String?> read(String key) async {
    reads += 1;
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

ClipItem _clip(int i) {
  final at = DateTime.utc(2026, 1, 1).add(Duration(minutes: i));
  return ClipItem(
    id: 'legacy-$i',
    kind: ClipKind.text,
    title: 'Legacy $i',
    text: 'legacy text $i',
    createdAt: at,
    lastUsedAt: at,
    pinned: i == 0,
  );
}

void main() {
  late Directory dir;
  late _MemorySecretStore secrets;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('cliptown-legacy');
    secrets = _MemorySecretStore();
  });
  tearDown(() => dir.delete(recursive: true));

  Future<void> writeLegacy(int count) async {
    final legacy = SqliteClipRepository(
      path: '${dir.path}/$legacySqliteFileName',
      secretStore: secrets,
      generateLegacyEmbeddings: false,
    );
    await legacy.save(<ClipItem>[for (var i = 0; i < count; i++) _clip(i)]);
  }

  test(
    'imports every row newest first across pages and keeps the file',
    () async {
      await writeLegacy(450);
      final target = LocalClipDatabase.memory();
      final result = await LegacyVaultImporter(
        directory: dir.path,
        target: target,
        secretStore: secrets,
        budget: const StorageBudget(maxItems: 10000),
      ).run();
      expect(result.status, LegacyImportStatus.imported);
      expect(result.imported, 450);
      final loaded = await target.load();
      expect(loaded.length, 450);
      expect(loaded.first.id, 'legacy-0', reason: 'pinned first');
      expect(loaded[1].id, 'legacy-449');
      expect(File('${dir.path}/$legacySqliteFileName').existsSync(), isFalse);
      expect(
        File('${dir.path}/$legacySqliteFileName$importedSuffix').existsSync(),
        isTrue,
      );
      // A second run finds nothing to do and never touches the Keychain.
      final readsBefore = secrets.reads;
      final again = await LegacyVaultImporter(
        directory: dir.path,
        target: target,
        secretStore: secrets,
        budget: const StorageBudget(),
      ).run();
      expect(again.status, LegacyImportStatus.none);
      expect(secrets.reads, readsBefore);
    },
  );

  test(
    'import stops at the item budget, keeping the newest and pinned',
    () async {
      await writeLegacy(50);
      final target = LocalClipDatabase.memory();
      final result = await LegacyVaultImporter(
        directory: dir.path,
        target: target,
        secretStore: secrets,
        budget: const StorageBudget(maxItems: 10),
      ).run();
      expect(result.imported, 11, reason: "10 newest unpinned + 1 pinned");
      final ids = (await target.load()).map((clip) => clip.id).toList();
      expect(ids, contains('legacy-0'));
      expect(ids, contains('legacy-49'));
      expect(ids, isNot(contains('legacy-20')));
    },
  );

  test(
    'missing key leaves the file untouched and gives up after 3 launches',
    () async {
      await writeLegacy(5);
      secrets.values.clear();
      final target = LocalClipDatabase.memory();
      LegacyVaultImporter importer() => LegacyVaultImporter(
        directory: dir.path,
        target: target,
        secretStore: secrets,
        budget: const StorageBudget(),
      );
      for (var i = 0; i < maxImportAttempts; i++) {
        expect(
          (await importer().run()).status,
          LegacyImportStatus.keyUnavailable,
        );
      }
      final reads = secrets.reads;
      final final_ = await importer().run();
      expect(final_.status, LegacyImportStatus.gaveUp);
      expect(final_.userMessage, isNotNull);
      expect(secrets.reads, reads, reason: 'no more Keychain prompts');
      expect(File('${dir.path}/$legacySqliteFileName').existsSync(), isTrue);
      expect(await target.load(), isEmpty);
    },
  );
}
