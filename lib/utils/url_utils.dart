import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/search.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/id_utils.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

abstract final class UrlUtils {
  // 302重定向路由截取
  static Future<String?> parseRedirectUrl(String url) async {
    String? redirectUrl;
    try {
      final response = await Request.dio.head(
        url,
        options: Options(
          followRedirects: false,
          validateStatus: (status) => 200 <= status! && status < 400,
          extra: {'account': AnonymousAccount()},
        ),
      );
      redirectUrl = response.headers['location']?.firstOrNull;
      if (kDebugMode) debugPrint('redirectUrl: $redirectUrl');
      if (redirectUrl != null && !redirectUrl.startsWith('http')) {
        redirectUrl = Uri.parse(url).resolve(redirectUrl).toString();
      }
    } catch (_) {}
    return redirectUrl;
  }

  /// Share landing pages (e.g. o.lianhual.cn) return 200 HTML that
  /// pushes downloading the official app, with the real bilibili
  /// target embedded in the page. Fetch the HTML and extract the
  /// first bilibili / b23.tv URL so it can be routed in-app.
  static Future<String?> parseShareLandingUrl(String url) async {
    try {
      final response = await Request.dio.get<String>(
        url,
        options: Options(
          responseType: ResponseType.plain,
          extra: {'account': AnonymousAccount()},
        ),
      );
      final html = response.data;
      if (html == null || html.isEmpty) return null;
      final unescaped = html
          .replaceAll(r'\/', '/')
          .replaceAll('&amp;', '&')
          .replaceAll(r'\u0026', '&');
      final match = RegExp(
        r'https?://(?:[a-zA-Z0-9-]+\.)?(?:bilibili\.(?:com|cn|tv)|b23\.tv)/[^\s"'
        "'"
        r'<>\\]+',
      ).firstMatch(unescaped);
      final target = match?.group(0);
      if (kDebugMode) debugPrint('shareLandingUrl: $target');
      return target;
    } catch (_) {
      return null;
    }
  }

  // 匹配url路由跳转
  static Future<void> matchUrlPush(
    String pathSegment,
    String redirectUrl,
  ) async {
    final matchRes = IdUtils.matchAvorBv(input: pathSegment);
    if (matchRes.isNotEmpty) {
      final aid = matchRes.av;
      final bvid = matchRes.bv;
      final res = await SearchHttp.ab2cWithDimension(aid: aid, bvid: bvid);
      final cid = res?.cid;
      if (cid != null) {
        PageUtils.toVideoPage(
          aid: aid,
          bvid: bvid,
          cid: cid,
          dimension: res!.dimension,
          // title: res.title,
        );
      }
    } else {
      if (redirectUrl.isNotEmpty) {
        PageUtils.handleWebview(redirectUrl);
      } else {
        SmartDialog.showToast('matchUrlPush: $pathSegment');
      }
    }
  }
}
