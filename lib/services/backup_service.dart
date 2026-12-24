import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/sources/local_store.dart';
import 'settings_service.dart';

/// Portable `.json` backup of everything the user owns.
///
/// The payload is versioned and additive: unknown keys are ignored on import,
/// so a backup taken by an older build still restores what it can instead of
/// failing outright.
class BackupService {
  BackupService({
    required LocalStore store,
    required SettingsService settings,
  })  : _store = store,
        _settings = settings;

  final LocalStore _store;
  final SettingsService _settings;

  static const int schemaVersion = 1;
  static const String _settingsKey = 'musify.settings.v1';
  static const MethodChannel _backupChannel =
      MethodChannel('com.slok0066.musify/backup');
  static const String backupFolderName = 'Musify';

  /// Writes a backup file to both `Download/Musify/` and `Download/` (plus an
  /// app-private copy under `MusifyBackups/` returned for reliable sharing).
  Future<String?> exportToFile() async {
    try {
      final payload = {
        ..._store.exportAll(),
        'version': schemaVersion,
        'settings': _settings.value.toMap(),
        'exportedAt': DateTime.now().toIso8601String(),
      };

      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .split('.')
          .first;
      final fileName = 'musify-backup-$stamp.json';
      final jsonString = const JsonEncoder.withIndent('  ').convert(payload);

      final docsDir = await getApplicationDocumentsDirectory();
      final appBackupDir = Directory(
        '${docsDir.path}${Platform.pathSeparator}MusifyBackups',
      );
      if (!await appBackupDir.exists()) {
        await appBackupDir.create(recursive: true);
      }
      final docsFile = File(
        '${appBackupDir.path}${Platform.pathSeparator}$fileName',
      );
      await docsFile.writeAsString(jsonString, flush: true);

      var savedPublic = false;
      if (Platform.isAndroid) {
        try {
          savedPublic = await _backupChannel.invokeMethod<bool>(
                'saveToDownloads',
                {
                  'fileName': fileName,
                  'folderName': backupFolderName,
                  'content': jsonString,
                },
              ) ??
              false;
        } catch (e) {
          debugPrint('MediaStore backup save skipped: $e');
        }
      }

      if (!savedPublic) {
        final targetRoot = await _fallbackDownloadRoot();
        if (targetRoot != null) {
          final folder = Directory(
            '${targetRoot.path}${Platform.pathSeparator}$backupFolderName',
          );
          if (!await folder.exists()) {
            await folder.create(recursive: true);
          }
          await File('${folder.path}${Platform.pathSeparator}$fileName')
              .writeAsString(jsonString, flush: true);
          await File('${targetRoot.path}${Platform.pathSeparator}$fileName')
              .writeAsString(jsonString, flush: true);
        }
      }

      return docsFile.path;
    } catch (e) {
      debugPrint('Backup export failed: $e');
      return null;
    }
  }

  Future<Directory?> _fallbackDownloadRoot() async {
    if (Platform.isAndroid) {
      for (final path in const [
        '/storage/emulated/0/Download',
        '/storage/emulated/0/Downloads',
      ]) {
        final dir = Directory(path);
        if (await dir.exists()) return dir;
      }
    }
    return getDownloadsDirectory();
  }

  /// Encodes a backup as a string (used when sharing instead of saving).
  Future<String?> exportToJson() async {
    try {
      final payload = {
        ..._store.exportAll(),
        'version': schemaVersion,
        'settings': _settings.value.toMap(),
      };
      return const JsonEncoder.withIndent('  ').convert(payload);
    } catch (e) {
      debugPrint('Backup export failed: $e');
      return null;
    }
  }

  /// Restores from a file path. Returns a human-readable outcome.
  Future<BackupResult> importFromFile(String path) async {
    final file = File(path);
    try {
      if (!await file.exists()) {
        return const BackupResult(success: false, message: 'File not found');
      }
      final raw = await file.readAsString();
      return await importFromJson(raw);
    } catch (e) {
      debugPrint('Backup import failed: $e');
      return BackupResult(success: false, message: 'Unreadable backup: $e');
    }
  }

  Future<BackupResult> importFromJson(String raw) async {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return const BackupResult(success: false, message: 'Not a Musify backup');
      }
      final payload = decoded.cast<String, dynamic>();

      if (!payload.containsKey('liked') &&
          !payload.containsKey('playlists') &&
          !payload.containsKey('settings')) {
        return const BackupResult(
          success: false,
          message: 'Not a Musify backup',
        );
      }

      await _store.importAll(payload);

      final settings = payload['settings'];
      if (settings is Map) {
        // Restored through the shared key so a fresh launch reads the same
        // values the engine already has in memory.
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_settingsKey, jsonEncode(settings));
        _settings.update(MusifySettings.fromMap(settings.cast<String, dynamic>()));
      }

      final liked = (payload['liked'] as List?)?.length ?? 0;
      final playlists = (payload['playlists'] as List?)?.length ?? 0;
      return BackupResult(
        success: true,
        message: 'Restored $liked liked songs and $playlists playlists',
      );
    } catch (e) {
      debugPrint('Backup import failed: $e');
      return BackupResult(success: false, message: 'Corrupt backup: $e');
    }
  }
}

class BackupResult {
  const BackupResult({required this.success, required this.message});

  final bool success;
  final String message;
}
