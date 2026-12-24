import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/core/build_info.dart';
import 'package:musify/services/update_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('UpdateService configures and dedupes update notification channel',
      () async {
    final calls = <MethodCall>[];
    const channel = MethodChannel('com.slok0066.musify/update_notification');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'consumePendingOpen') return true;
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final service = UpdateService(Dio());
    await service.initNotifications();
    const info = AppUpdateInfo(
      version: '9.0.0',
      buildNumber: kAppBuild + 1,
      releaseNotes: 'Test',
      downloadUrl: 'https://example.com/app.apk',
    );
    await service.notifyUpdate(info);
    // Second non-forced notify in the same session should be deduped.
    await service.notifyUpdate(info);
    expect(await service.consumePendingNotificationTap(), isTrue);

    expect(calls.where((c) => c.method == 'configure').length, 1);
    expect(calls.where((c) => c.method == 'show').length, 1);
    expect(calls.where((c) => c.method == 'consumePendingOpen').length, 1);
  });
}
