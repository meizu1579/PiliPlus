import 'dart:convert';
import 'dart:io';
import 'dart:ui' show DartPluginRegistrant;

import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/permission_handler.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:dio/dio.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:get/get.dart';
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

/// Realtime mode: a foreground service polls every minute by default
/// (customisable 1-30 minutes in dynamics settings).
/// Costs a persistent notification and more battery than the
/// 15-minute WorkManager baseline; toggled in dynamics settings.
class _RealtimeTaskHandler extends TaskHandler {
  bool _running = false;

  Future<void> _check() async {
    if (_running) return;
    _running = true;
    try {
      await PushNotificationService.runCheck();
      // The persistent realtime notification also shows the specific
      // UP/message instead of staying on the generic "检查中" text.
      final last = PushNotificationService.lastShown;
      if (last != null) {
        await FlutterForegroundTask.updateService(
          notificationTitle: last.$1,
          notificationText: last.$2,
        );
      }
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
  /// Custom realtime polling interval in minutes (default 1).
  static int get intervalMinutes {
    final v = GStorage.setting.get(SettingBoxKey.pushRealtimeIntervalMin);
    if (v is int && v >= 1 && v <= 30) return v;
    return 1;
  }

  static Future<void> startRealtime() async {
    if (!Platform.isAndroid) return;
    final interval = intervalMinutes;
    FlutterForegroundTask.initCommunicationPort();
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'piliplus_realtime_push',
        channelName: '实时推送',
        channelDescription: '实时模式运行中，每$interval分钟检查动态与消息',
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.repeat(interval * 60000),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
    // Stop+start (not restart) so a changed custom interval and the
    // notification text definitely take effect.
    if (await FlutterForegroundTask.isRunningService) {
      await FlutterForegroundTask.stopService();
    }
    await FlutterForegroundTask.startService(
      serviceId: 257,
      notificationTitle: 'PiliPlus 实时推送运行中',
      notificationText: '每$interval分钟检查关注动态与消息未读',
      callback: pushRealtimeCallback,
    );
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
      // Notification taps must land on the specific dynamic/message,
      // not just open the app. Register the tap handler in the main
      // isolate and consume the payload when a tap cold-started us.
      final plugin = FlutterLocalNotificationsPlugin();
      await _initPlugin(plugin);
      final launch = await plugin.getNotificationAppLaunchDetails();
      if (launch?.didNotificationLaunchApp ?? false) {
        _handlePayload(launch!.notificationResponse?.payload);
      }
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

  static int _notificationSeq = 0;

  /// Most recent specific notification, mirrored onto the persistent
  /// realtime-mode notification.
  static (String, String)? lastShown;

  static Future<void> _initPlugin(
    FlutterLocalNotificationsPlugin plugin,
  ) async {
    await plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('ic_notification_icon'),
      ),
      onDidReceiveNotificationResponse: (response) =>
          _handlePayload(response.payload),
    );
  }

  /// Route a notification tap to its target: `dyn:<id>` opens that
  /// exact dynamic, `dynlist` the dynamics tab, `msg:<kind>` the
  /// matching message page. Retries briefly on cold start until the
  /// navigator exists; in a background isolate it simply gives up
  /// (the tap intent is delivered to the main isolate).
  static Future<void> _handlePayload(
    String? payload, [
    int attempt = 0,
  ]) async {
    if (payload == null || payload.isEmpty) return;
    if (Get.key.currentState == null) {
      if (attempt >= 20) return;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      return _handlePayload(payload, attempt + 1);
    }
    try {
      if (payload.startsWith('dyn:')) {
        final id = payload.substring(4);
        if (id.isNotEmpty) await PageUtils.pushDynFromId(id: id);
      } else if (payload == 'dynlist') {
        await Get.toNamed('/dynamics');
      } else if (payload.startsWith('msg:')) {
        const routes = {
          'reply': '/replyMe',
          'at': '/atMe',
          'like': '/likeMe',
          'sys_msg': '/sysMsg',
        };
        final route = routes[payload.substring(4)];
        if (route != null) await Get.toNamed(route);
      }
    } catch (_) {}
  }

  static Future<void> _show(
    String title,
    String body, {
    String? payload,
  }) async {
    lastShown = (title, body);
    final plugin = FlutterLocalNotificationsPlugin();
    await _initPlugin(plugin);
    // Unique id per notification: several new dynamics/messages found in
    // one round must stack, not overwrite each other.
    _notificationSeq = (_notificationSeq + 1) % 1000;
    final id =
        (DateTime.now().millisecondsSinceEpoch ~/ 1000 % 100000) * 1000 +
        _notificationSeq;
    await plugin.show(
      id: id,
      title: title,
      body: body,
      payload: payload,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          _channelName,
          importance: Importance.high,
          priority: Priority.high,
          // Unique group per notification: Android must not fold
          // several UP/message notifications into one bundle.
          groupKey: 'piliplus_$id',
          setAsGroupSummary: false,
          // Expanded view shows the full UP/message text, not one line.
          styleInformation: BigTextStyleInformation(body),
        ),
      ),
    );
  }

  static Map<String, dynamic> _map(dynamic v) =>
      v is Map ? v.cast<String, dynamic>() : const {};

  static String _str(dynamic v) => v is String ? v.trim() : '';

  static String _clip(String text, [int max = 300]) {
    final t = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return t.length <= max ? t : '${t.substring(0, max)}…';
  }

  /// Specific text for one dynamic: which UP, what kind, and the actual
  /// title/body — never just "共 N 条新动态".
  static (String, String) _dynamicText(Map<String, dynamic> item) {
    final modules = _map(item['modules']);
    final author = _str(_map(modules['module_author'])['name']);
    final name = author.isEmpty ? '关注的UP' : author;
    final dynamic = _map(modules['module_dynamic']);
    final major = _map(dynamic['major']);
    final desc = _str(_map(dynamic['desc'])['text']);
    final opus = _map(major['opus']);
    final opusText = [
      _str(opus['title']),
      _str(_map(opus['summary'])['text']),
    ].where((e) => e.isNotEmpty).join(' ');
    var liveTitle = _str(_map(major['live'])['title']);
    if (liveTitle.isEmpty) {
      try {
        final content = jsonDecode(_str(_map(major['live_rcmd'])['content']));
        liveTitle = _str(_map(_map(content)['live_play_info'])['title']);
      } catch (_) {}
    }
    final orig = _map(item['orig']);
    final origText = orig.isEmpty ? '' : _dynamicText(orig).$2;
    final content = [
      _str(_map(major['archive'])['title']),
      _str(_map(major['ugc_season'])['title']),
      _str(_map(major['pgc'])['title']),
      _str(_map(major['courses'])['title']),
      opusText,
      liveTitle,
      _str(_map(major['common'])['title']),
      _str(_map(major['music'])['title']),
      _str(_map(major['medialist'])['title']),
      desc,
      origText,
    ].firstWhere((e) => e.isNotEmpty, orElse: () => '');
    final kind = switch (_str(item['type'])) {
      'DYNAMIC_TYPE_AV' || 'DYNAMIC_TYPE_UGC_SEASON' => '投稿了视频',
      'DYNAMIC_TYPE_DRAW' => '发了图文动态',
      'DYNAMIC_TYPE_ARTICLE' => '发了专栏',
      'DYNAMIC_TYPE_FORWARD' => '转发了动态',
      'DYNAMIC_TYPE_LIVE' || 'DYNAMIC_TYPE_LIVE_RCMD' => '开播了',
      'DYNAMIC_TYPE_PGC' || 'DYNAMIC_TYPE_PGC_UNION' => '番剧更新',
      'DYNAMIC_TYPE_MUSIC' => '发了音乐',
      _ => '发了新动态',
    };
    // Body carries the specific content; if the UP also wrote text
    // alongside a video/article title, keep both.
    final body = [
      content,
      if (desc.isNotEmpty && desc != content) desc,
    ].where((e) => e.isNotEmpty).join('\n');
    return ('$name $kind', body.isEmpty ? '点击打开 PiliPlus 查看' : _clip(body));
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
    return _map(data['data']);
  }

  /// Like [_get] but for endpoints whose `data` is a list (system msgs).
  static Future<dynamic> _getRaw(Dio dio, String url, String cookie) async {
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
    return data['data'];
  }

  /// Fetch the newest [count] entries of one message category and show
  /// each with the specific sender and content. Returns false when the
  /// detail fetch failed so the caller can fall back to a count summary.
  static Future<bool> _showMessageDetails(
    Dio dio,
    String cookie,
    String kind,
    int count,
  ) async {
    const base = 'platform=web&build=0&mobi_app=web&web_location=333.40164';
    try {
      var shown = 0;
      if (kind == 'sys_msg') {
        final list = await _getRaw(
          dio,
          'https://message.bilibili.com/x/sys-msg/query_notify_list'
          '?cursor=0&page_size=20&mobi_app=web&build=0&web_location=333.40164',
          cookie,
        );
        for (final raw in (list as List? ?? []).take(count > 20 ? 20 : count)) {
          final item = _map(raw);
          var content = _str(item['content']);
          try {
            final decoded = jsonDecode(content);
            if (decoded is Map && decoded['web'] is String) {
              content = decoded['web'] as String;
            }
          } catch (_) {}
          final title = _str(item['title']);
          await _show(
            title.isEmpty ? 'B站系统消息' : title,
            _clip(content.isEmpty ? '点击查看系统消息' : content),
            payload: 'msg:sys_msg',
          );
          shown++;
        }
        return shown > 0;
      }
      final data = await _get(
        dio,
        'https://api.bilibili.com/x/msgfeed/$kind?$base',
        cookie,
      );
      final items = kind == 'like'
          ? (_map(data['latest'])['items'] as List? ?? [])
          : (data['items'] as List? ?? []);
      for (final raw in items.take(count > 20 ? 20 : count)) {
        final item = _map(raw);
        final content = _map(item['item']);
        final String sender;
        final String title;
        final String body;
        if (kind == 'like') {
          final users = (item['users'] as List? ?? [])
              .map((e) => _str(_map(e)['nickname']))
              .where((e) => e.isNotEmpty)
              .toList();
          sender = users.isEmpty ? '有人' : users.first;
          title = users.length > 1
              ? '$sender 等${users.length}人点赞了你'
              : '$sender 点赞了你';
          body = _str(content['title']);
        } else {
          sender = _str(_map(item['user'])['nickname']);
          title = kind == 'reply'
              ? '${sender.isEmpty ? '有人' : sender} 回复了你'
              : '${sender.isEmpty ? '有人' : sender} @了你';
          body = _str(content['source_content']);
        }
        await _show(
          title,
          _clip(body.isEmpty ? '点击查看消息' : body),
          payload: 'msg:$kind',
        );
        shown++;
      }
      return shown > 0;
    } catch (_) {
      return false;
    }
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
        // One separate notification per dynamic — never folded into a
        // single summary. Each names the specific UP and shows the
        // specific title/body. (Cap only guards a huge backlog.)
        for (final item in fresh.take(20).toList().reversed) {
          final (title, body) = _dynamicText(item);
          final dynId = item['id_str']?.toString() ?? '';
          await _show(
            title,
            body,
            payload: dynId.isEmpty ? 'dynlist' : 'dyn:$dynId',
          );
        }
        if (fresh.length > 20) {
          final rest = fresh.skip(20).map((e) => _dynamicText(e).$1).join('、');
          await _show('还有 ${fresh.length - 20} 条新动态', rest, payload: 'dynlist');
        }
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
        for (final e in labels.entries) {
          final delta = cur[e.key]! - ((old[e.key] as num?)?.toInt() ?? 0);
          if (delta <= 0) continue;
          // Specific sender + content per message; count summary only
          // as a fallback when the detail endpoint fails.
          final shown = await _showMessageDetails(dio, cookie, e.key, delta);
          if (!shown) {
            await _show(
              'B站${e.value}消息',
              '新增 $delta 条，点击查看',
              payload: 'msg:${e.key}',
            );
          } else if (delta > 20) {
            await _show(
              '还有 ${delta - 20} 条${e.value}消息',
              '点击查看全部',
              payload: 'msg:${e.key}',
            );
          }
        }
      }
    } catch (_) {}

    await _writeState(state);
  }
}
