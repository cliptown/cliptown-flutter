import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../src/clip_store.dart';
import '../encrypted_clip_repository.dart';
import 'legacy_vault_import.dart';
import 'local_clip_database.dart';

/// `<Application Support>/ClipTown`, the directory holding local history.
///
/// macOS sandboxed builds resolve this inside the app container
/// (`~/Library/Containers/com.cliptown.cliptownApp/Data/Library/Application
/// Support/com.cliptown.cliptownApp/ClipTown`); `cliptown-storage-doctor`
/// searches the same locations.
Future<String> clipTownDataDirectory() async {
  final support = await getApplicationSupportDirectory();
  final directory = Directory(
    '${support.path}${Platform.pathSeparator}ClipTown',
  );
  await directory.create(recursive: true);
  return directory.path;
}

/// Imports legacy encrypted history after the UI is up, then refreshes the
/// store. Never throws; capture is never blocked on it.
Future<LegacyImportResult> importLegacyHistoryInBackground({
  required ClipStore store,
  required LocalClipDatabase database,
  required String directory,
  VaultSecretStore? secretStore,
  Duration delay = const Duration(seconds: 2),
  bool force = false,
}) async {
  final importer = LegacyVaultImporter(
    directory: directory,
    target: database,
    secretStore: secretStore ?? FlutterSecureVaultSecretStore(),
    budget: store.storageBudget,
  );
  if (!importer.hasLegacyData) {
    return const LegacyImportResult(LegacyImportStatus.none);
  }
  // Let the window appear first, so a one-time macOS Keychain prompt shows up
  // over a running app rather than a blank launch.
  await Future<void>.delayed(delay);
  try {
    final result = await importer.run(force: force);
    if (result.status == LegacyImportStatus.imported) {
      await store.reload(statusMessage: result.userMessage);
    } else if (result.userMessage case final message?) {
      store.setStatusMessage(message);
    }
    return result;
  } on Object {
    return const LegacyImportResult(LegacyImportStatus.failed);
  }
}
