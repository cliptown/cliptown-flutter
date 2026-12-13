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
    try {
      await legacy.save(<ClipItem>[for (var i = 0; i < count; i++) _clip(i)]);
    } finally {
      await legacy.close();
    }
  }

  test(
    'imports every row newest first across pages and keeps the file',
    () async {
      await writeLegacy(450);
      final original = File('${dir.path}/$legacySqliteFileName');
      final originalBytes = original.readAsBytesSync();
      final target = LocalClipDatabase.memory();
      addTearDown(target.close);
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
      expect(original.existsSync(), isTrue);
      expect(original.readAsBytesSync(), originalBytes);
      expect(
        File('${dir.path}/$legacySqliteFileName$importedSuffix').existsSync(),
        isFalse,
      );
      expect(target.meta('legacy_import_status'), 'staged_unverified');
      // A second automatic run does not repeat the staging pass or prompt.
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
      final original = File('${dir.path}/$legacySqliteFileName');
      final originalBytes = original.readAsBytesSync();
      final target = LocalClipDatabase.memory();
      addTearDown(target.close);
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
      expect(result.skipped, 39);
      expect(original.readAsBytesSync(), originalBytes);
      expect(
        File('${dir.path}/$legacySqliteFileName$importedSuffix').existsSync(),
        isFalse,
      );
      expect(result.userMessage, contains('migration is not verified'));
      // Explicit retry with a larger budget can recover previously skipped rows.
      final retry = await LegacyVaultImporter(
        directory: dir.path,
        target: target,
        secretStore: secrets,
        budget: const StorageBudget(maxItems: 100),
      ).run(force: true);
      expect(retry.imported, 39);
      expect(await target.load(), hasLength(50));
      expect(original.readAsBytesSync(), originalBytes);
    },
  );

  test('same ID with changed metadata never overwrites the local row', () async {
    await writeLegacy(3);
    final target = LocalClipDatabase.memory();
    addTearDown(target.close);
    final local = _clip(1).copyWith(pinned: true, title: 'Local edit');
    await target.save([local]);
    final result = await LegacyVaultImporter(
      directory: dir.path,
      target: target,
      secretStore: secrets,
      budget: const StorageBudget(maxItems: 100),
    ).run();
    expect(result.status, LegacyImportStatus.imported);
    expect(result.imported, 2);
    expect(result.conflicts, 1);
    expect((await target.findById(local.id))!.toJson(), local.toJson());
    expect(await target.load(), hasLength(3));
    expect(File('${dir.path}/$legacySqliteFileName').existsSync(), isTrue);
  });

  test('identical payload under distinct IDs preserves distinct metadata', () async {
    final target = LocalClipDatabase.memory();
    addTearDown(target.close);
    final a = _clip(1);
    final b = ClipItem(
      id: 'different-id',
      kind: a.kind,
      title: a.title,
      text: a.text,
      createdAt: a.createdAt,
      lastUsedAt: a.lastUsedAt,
      pinned: true,
    );
    const budget = StorageBudget(maxItems: 100);
    expect(target.stageLegacyClip(a, budget), LegacyStageOutcome.copied);
    expect(target.stageLegacyClip(b, budget), LegacyStageOutcome.copied);
    expect(target.stageLegacyClip(b, budget), LegacyStageOutcome.alreadyPresent);
    expect((await target.findById(b.id))!.toJson(), b.toJson());
    final precise = ClipItem(
      id: 'precise',
      kind: ClipKind.text,
      title: 'Precise',
      text: 'precise',
      createdAt: a.createdAt.add(const Duration(microseconds: 1)),
      lastUsedAt: a.lastUsedAt,
    );
    expect(target.stageLegacyClip(precise, budget), LegacyStageOutcome.unrepresentable);
    expect(await target.findById(precise.id), isNull);
    expect(await target.load(), hasLength(2));
  });

  test(
    'a declined Keychain prompt is not repeated on the next launch',
    () async {
      await writeLegacy(5);
      final savedKeys = Map<String, String>.of(secrets.values);
      secrets.values.clear();
      final target = LocalClipDatabase.memory();
      LegacyVaultImporter importer() => LegacyVaultImporter(
        directory: dir.path,
        target: target,
        secretStore: secrets,
        budget: const StorageBudget(),
      );
      expect(
        (await importer().run()).status,
        LegacyImportStatus.keyUnavailable,
      );
      final reads = secrets.reads;
      final final_ = await importer().run();
      expect(final_.status, LegacyImportStatus.gaveUp);
      expect(final_.userMessage, isNotNull);
      expect(secrets.reads, reads, reason: 'no more Keychain prompts');
      expect(File('${dir.path}/$legacySqliteFileName').existsSync(), isTrue);
      expect(await target.load(), isEmpty);

      // Settings > Retry import asks again, and succeeds once allowed.
      secrets.values.addAll(savedKeys);
      final retried = await importer().run(force: true);
      expect(retried.status, LegacyImportStatus.imported);
      expect(await target.load(), hasLength(5));
    },
  );
}
