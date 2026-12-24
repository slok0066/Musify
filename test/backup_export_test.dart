import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify/data/sources/local_store.dart';
import 'package:musify/services/backup_service.dart';
import 'package:musify/services/settings_service.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _TempPathProvider extends PathProviderPlatform {
  _TempPathProvider(this.docsPath, this.downloadsPath);

  final String docsPath;
  final String downloadsPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => docsPath;

  @override
  Future<String?> getDownloadsPath() async => downloadsPath;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('exportToFile creates Musify folder and saves to both folder and Downloads root', () async {
    final tempRoot = await Directory.systemTemp.createTemp('musify_backup_test_');
    final docsDir = await Directory('${tempRoot.path}/docs').create();
    final downloadsDir = await Directory('${tempRoot.path}/downloads').create();
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPathProvider(docsDir.path, downloadsDir.path);
    addTearDown(() async {
      PathProviderPlatform.instance = previous;
      if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
    });

    final backup = BackupService(
      store: LocalStore(),
      settings: SettingsService(),
    );

    final returnedPath = await backup.exportToFile();
    expect(returnedPath, isNotNull);
    final fileName = returnedPath!.split(Platform.pathSeparator).last;

    final inAppCopy = File('${docsDir.path}${Platform.pathSeparator}MusifyBackups${Platform.pathSeparator}$fileName');
    final inFolderCopy = File('${downloadsDir.path}${Platform.pathSeparator}Musify${Platform.pathSeparator}$fileName');
    final inDownloadsRoot = File('${downloadsDir.path}${Platform.pathSeparator}$fileName');

    expect(await inAppCopy.exists(), isTrue);
    expect(await inFolderCopy.exists(), isTrue);
    expect(await inDownloadsRoot.exists(), isTrue);

    final parsed = jsonDecode(await inFolderCopy.readAsString()) as Map<String, dynamic>;
    expect(parsed['version'], BackupService.schemaVersion);
    expect(parsed.containsKey('settings'), isTrue);
  });
}
