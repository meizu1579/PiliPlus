import 'dart:convert';
import 'dart:io';
import 'dart:ui' show DartPluginRegistrant;

import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/permission_handler.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:dio/dio.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:workmanager/workmanager.dart';

/// Background polling + local notifications for followed-UP dynamics
/// and message unread counts.
///
/// Official Bilibili push only reaches the official client, so this
/// polls the same cookie-authenticated endpoints the app already uses
/// (`/x/polymer/web-dynamic/v1/feed/all`, `/x/msgfeed/unread`) from a
/// WorkManager periodic task (Android minimum interval: 15 minutes)
/// and shows a local notification when something new appears.
///
/// The main isolate refreshes a small JSON file in the app support
/// directory with the current cookie header on every launch; the
/// background isolate reads that file (it cannot safely open the
/// app's Hive boxes) and keeps its seen-ids / unread baseline there.
/// The cookie is already stored unencrypted in Hive, so this file
/// does not widen the exposure, but treat app backups as credentials.
const _taskName = 'piliplus-push-check';
const _stateFileName = 'push_notification_state.json';
const _channelId = 'piliplus_updates';
const _channelName = '动态与消息提醒';

@pragma('vm:entry-point')
void pushCallbackDispatcher() {
  DartPluginRegistrant.ensureInitialized();
  Workmanager().executeTask((task, inputData) async {
    try {
      await PushNotificationService.runCheck();
    } catch (_) {
      // Never fail the task: a retry storm helps nobody and the next
      // periodic run will check again.
    }
    return true;
  });
}

@pragma('vm:entry-point')
void pushRealtimeCallback() {
  FlutterForegroundTask.setTaskHandler(_RealtimeTaskHandler());
}

/// Realtime mode: a foreground service polls every 2 minutes.
/// Costs a persistent notification and more battery than the
/// 15-minute WorkManager baseline; toggled in dynamics settings.
class _RealtimeTaskHandler extends TaskHandler {
  bool _running = false;

  Future<void> _check() async {
    if (_running) return;
    _running = true;
    try {
      await PushNotificationService.runCheck();
    } catch (_) {
    } finally {
      _running = false;
    }
  }

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) => _check();

  @override
  void onRepeatEvent(DateTime timestamp) => _check();

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}

abstract final class PushNotificationService {
  static Future<void> startRealtime() async {
    if (!Platform.isAndroid) return;
    FlutterForegroundTask.initCommunicationPort();
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'piliplus_realtime_push',
        channelName: '实时推送',
        channelDescription: '实时模式运行中，每2分钟检查动态与消息',
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.repeat(120000),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
    if (await FlutterForegroundTask.isRunningService) {
      await FlutterForegroundTask.restartService();
    } else {
      await FlutterForegroundTask.startService(
        serviceId: 257,
        notificationTitle: 'PiliPlus 实时推送运行中',
        notificationText: '每2分钟检查关注动态与消息未读',
        callback: pushRealtimeCallback,
      );
    }
  }

  static Future<void> stopRealtime() async {
    if (!Platform.isAndroid) return;
    await FlutterForegroundTask.stopService();
  }

  static Future<File> _stateFile() async {
    final dir = await getApplicationSupportDirectory();
    return File(path.join(dir.path, _stateFileName));
  }

  static Future<Map<String, dynamic>> _readState() async {
    try {
      final file = await _stateFile();
      if (await file.exists()) {
        return jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      }
    } catch (_) {}
    return {};
  }

  static Future<void> _writeState(Map<String, dynamic> state) async {
    final file = await _stateFile();
    await file.writeAsString(jsonEncode(state));
  }

  /// Call once from main() on Android, after accounts are loaded.
  static Future<void> init() async {
    if (!Platform.isAndroid) return;
    try {
      await Permission.notification.request();
      // Refresh the cookie the background isolate will use.
      final cookies = await Accounts.main.cookieJar.loadForRequest(
        Uri.parse('https://api.bilibili.com'),
      );
      final state = await _readState();
      state['cookie'] = cookies
          .map((c) => '${c.name}=${c.value}')
          .join('; ');
      await _writeState(state);

      await Workmanager().initialize(pushCallbackDispatcher);
      await Workmanager().registerPeriodicTask(
        _taskName,
        _taskName,
        frequency: const Duration(minutes: 15),
        constraints: Constraints(networkType: NetworkType.connected),
        existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
      );
      if (GStorage.setting.get(SettingBoxKey.pushRealtimeMode) == true) {
        await startRealtime();
      }
    } catch (_) {
      // Push is best-effort; never block app startup on it.
    }
  }

  static Future<void> _show(String title, String body) async {
    final plugin = FlutterLocalNotificationsPlugin();
    await plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('ic_notification_icon'),
      ),
    );
    await plugin.show(
      id: DateTime.now().millisecondsSinceEpoch ~/ 1000 % 100000,
      title: title,
      body: body,
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          _channelName,
          importance: Importance.high,
          priority: Priority.high,
        ),
      ),
    );
  }

  static Future<Map<String, dynamic>> _get(
    Dio dio,
    String url,
    String cookie,
  ) async {
    final res = await dio.get<Map<String, dynamic>>(
      url,
      options: Options(
        headers: {
          'Cookie': cookie,
          'Referer': 'https://www.bilibili.com/',
          'User-Agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
              'AppleWebKit/537.36 Chrome/120.0 Safari/537.36',
        },
      ),
    );
    final data = res.data ?? {};
    if (data['code'] != 0) {
      throw StateError('$url code=${data['code']} ${data['message']}');
    }
    return (data['data'] as Map?)?.cast<String, dynamic>() ?? {};
  }

  /// One polling round. Also usable from the main isolate for testing.
  static Future<void> runCheck() async {
    final state = await _readState();
    final cookie = state['cookie'] as String? ?? '';
    if (!cookie.contains('SESSDATA')) return; // not logged in
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 15),
      ),
    );

    // --- followed-UP dynamics ---
    try {
      final data = await _get(
        dio,
        'https://api.bilibili.com/x/polymer/web-dynamic/v1/feed/all'
        '?type=all&page=1&features=itemOpusStyle',
        cookie,
      );
      final items = (data['items'] as List?) ?? [];
      final baseline = !state.containsKey('seen');
      final seen = ((state['seen'] as List?) ?? []).cast<String>().toSet();
      final fresh = <Map<String, dynamic>>[];
      for (final raw in items) {
        final item = (raw as Map).cast<String, dynamic>();
        final modules = (item['modules'] as Map?) ?? {};
        final tag =
            ((modules['module_tag'] as Map?)?['text'] as String?) ?? '';
        if (tag.contains('置顶')) continue;
        final id = item['id_str'] as String?;
        if (id != null && seen.add(id)) fresh.add(item);
      }
      state['seen'] = seen.toList().take(500).toList();
      if (!baseline && fresh.isNotEmpty) {
        final names = <String>[];
        for (final item in fresh.reversed) {
          final author =
              (((item['modules'] as Map?)?['module_author'] as Map?)?['name']
                  as String?) ??
              'UP';
          if (!names.contains(author)) names.add(author);
        }
        await _show(
          names.length == 1
              ? '${names.first} 发新动态了'
              : '${names.take(2).join('、')} 等${names.length}位UP发新动态',
          '共 ${fresh.length} 条新动态，点击打开 PiliPlus 查看',
        );
      }
    } catch (_) {}

    // --- message unread ---
    try {
      final data = await _get(
        dio,
        'https://api.bilibili.com/x/msgfeed/unread'
        '?build=0&mobi_app=web&web_location=333.1365',
        cookie,
      );
      final cur = {
        for (final k in ['at', 'reply', 'like', 'sys_msg'])
          k: (data[k] as num?)?.toInt() ?? 0,
      };
      final old = (state['unread'] as Map?)?.cast<String, dynamic>();
      state['unread'] = cur;
      if (old != null) {
        const labels = {'reply': '回复', 'at': '@', 'like': '点赞', 'sys_msg': '系统'};
        final parts = [
          for (final e in labels.entries)
            if (cur[e.key]! > ((old[e.key] as num?)?.toInt() ?? 0))
              '${e.value}+${cur[e.key]! - ((old[e.key] as num?)?.toInt() ?? 0)}',
        ];
        if (parts.isNotEmpty) {
          await _show('B站消息未读', parts.join('，'));
        }
      }
    } catch (_) {}

    await _writeState(state);
  }
}
