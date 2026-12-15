import 'dart:async';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/sponsor_block_servers.dart';
import 'package:PiliPlus/services/logger.dart';
import 'package:PiliPlus/utils/accounts/account_manager/account_mgr.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

/// 拉取/缓存空降服务器列表，并在当前服务器不可达时按列表换一台。
///
/// 列表来源依次是：内存、本地缓存、内置 assets、运行时
/// [SponsorBlockServers.primaryListUrl]，失败再试
/// [SponsorBlockServers.mirrorListUrl]。
/// 自动切换默认开启，可用设置里的开关关掉。关掉后超时与现在一样是 10 秒，
/// 开启时每台 4 秒连接 / 5 秒接收，读请求最多 3 台，避免一个请求把名单打完。
/// 失败的地址 10 分钟内不再排在前面，下一次请求会顺着名单继续。
abstract final class SponsorBlockClient {
  static const staleAfter = Duration(hours: 12);
  static const cooldown = Duration(minutes: 10);
  static const _attemptConnect = Duration(seconds: 4);
  static const _attemptReceive = Duration(seconds: 5);
  static const _singleConnect = Duration(seconds: 10);
  static const _singleReceive = Duration(seconds: 10);

  static final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: _attemptConnect,
      sendTimeout: _attemptConnect,
      receiveTimeout: _attemptReceive,
      responseType: ResponseType.plain,
      validateStatus: (status) => true,
      followRedirects: true,
      headers: const {
        'user-agent': 'Dart/3.6 (dart:io)',
        'accept-encoding': 'gzip',
      },
    ),
  );

  static SponsorBlockServerList _list = SponsorBlockServerList.empty;
  static String _source = 'none';
  static Future<void>? _loading;
  static Future<bool>? _refreshing;
  static Future<void> _queue = Future<void>.value();
  static final Map<String, DateTime> _downUntil = {};

  static SponsorBlockServerList get list => _list;
  static List<SponsorBlockServer> get servers => _list.servers;
  static String get source => _source;
  static bool get isLoaded => _source != 'none';

  static SponsorBlockServer? find(String url) => _list.find(url);

  static String get sourceLabel => switch (_source) {
    'asset' => '内置列表',
    'cache' => '本地缓存',
    'none' => '无',
    final url => Uri.tryParse(url)?.host ?? url,
  };

  static Future<void> ensureLoaded() {
    if (isLoaded) return Future.value();
    return _loading ??= _load().whenComplete(() => _loading = null);
  }

  static Future<bool> refreshIfStale() async {
    final ts = GStorage.localCache.get(
      LocalCacheKey.sponsorBlockServerListTime,
    );
    if (ts is int) {
      final at = DateTime.fromMillisecondsSinceEpoch(ts);
      if (DateTime.now().difference(at) < staleAfter) return false;
    }
    return refresh();
  }

  static Future<bool> refresh() {
    final existing = _refreshing;
    if (existing != null) return existing;
    final future = _refresh();
    _refreshing = future;
    return future.whenComplete(() {
      if (identical(_refreshing, future)) _refreshing = null;
    });
  }

  static Future<Response> get(
    String apiPath, {
    Map<String, dynamic>? queryParameters,
    required Options options,
  }) {
    return _exclusive(
      () => _send(
        method: 'GET',
        apiPath: apiPath,
        queryParameters: queryParameters,
        options: options,
        write: false,
      ),
    );
  }

  static Future<Response> post(
    String apiPath, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    required Options options,
  }) {
    return _exclusive(
      () => _send(
        method: 'POST',
        apiPath: apiPath,
        data: data,
        queryParameters: queryParameters,
        options: options,
        write: true,
      ),
    );
  }

  /// 设置页手动选择。非法地址返回 false，并 toast。
  static bool saveServer(String url, {bool userChosen = false}) {
    final normalized = SponsorBlockServers.normalize(url);
    if (normalized == null) {
      _toast('请输入有效的 http(s) 地址');
      return false;
    }
    final previous = SponsorBlockServers.normalize(Pref.blockServer);
    if (previous != normalized) {
      GStorage.setting.put(SettingBoxKey.blockServer, normalized);
      AccountManager.blockServer = normalized;
      if (userChosen) {
        logger.i('[SponsorBlock] selected $normalized');
      }
    }
    if (userChosen) _downUntil.clear();
    return true;
  }

  static Future<T> _exclusive<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _queue = _queue.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, s) {
        completer.completeError(e, s);
      }
    });
    return completer.future;
  }

  static Future<void> _load() async {
    final cached = GStorage.localCache.get(
      LocalCacheKey.sponsorBlockServerList,
    );
    if (cached is String) {
      final parsed = SponsorBlockServers.tryParse(cached);
      if (parsed != null) {
        _apply(parsed, 'cache');
        return;
      }
    }
    await _loadAsset();
  }

  static Future<void> _loadAsset() async {
    try {
      final raw = await rootBundle.loadString(SponsorBlockServers.assetPath);
      final parsed = SponsorBlockServers.tryParse(raw);
      if (parsed != null) {
        _apply(parsed, 'asset');
        return;
      }
    } catch (e, s) {
      logger.e(
        '[SponsorBlock] bundled server list failed',
        error: e,
        stackTrace: s,
      );
    }
    _list = SponsorBlockServerList.empty;
    _source = 'none';
  }

  static Future<bool> _refresh() async {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 8),
        receiveTimeout: const Duration(seconds: 8),
        responseType: ResponseType.plain,
        headers: {'user-agent': BrowserUa.pc},
        validateStatus: (status) =>
            status != null && status >= 200 && status < 300,
      ),
    );
    try {
      for (final url in const [
        SponsorBlockServers.primaryListUrl,
        SponsorBlockServers.mirrorListUrl,
      ]) {
        try {
          final res = await dio.get<String>(url);
          final body = res.data;
          final parsed = SponsorBlockServers.tryParse(body);
          if (parsed == null || body is! String || body.isEmpty) {
            logger.i('[SponsorBlock] server list rejected $url');
            continue;
          }
          if (parsed.schemaVersion != null && parsed.schemaVersion != 4) {
            logger.i(
              '[SponsorBlock] server list schema ${parsed.schemaVersion}, '
              'parsing servers anyway',
            );
          }
          _apply(parsed, url);
          await GStorage.localCache.put(
            LocalCacheKey.sponsorBlockServerList,
            body,
          );
          await GStorage.localCache.put(
            LocalCacheKey.sponsorBlockServerListTime,
            DateTime.now().millisecondsSinceEpoch,
          );
          return true;
        } catch (e) {
          logger.i('[SponsorBlock] server list fetch failed $url ($e)');
        }
      }
      return false;
    } finally {
      dio.close(force: true);
    }
  }

  static void _apply(SponsorBlockServerList list, String source) {
    _list = list;
    _source = source;
    logger.i(
      '[SponsorBlock] server list ${list.servers.length} '
      'source=$source schema=${list.schemaVersion} '
      'updated=${list.updatedAt}',
    );
  }

  static Future<Response> _send({
    required String method,
    required String apiPath,
    required Options options,
    required bool write,
    Map<String, dynamic>? queryParameters,
    Object? data,
  }) async {
    await ensureLoaded();
    unawaited(refreshIfStale());
    final saved =
        SponsorBlockServers.normalize(Pref.blockServer) ??
        HttpString.sponsorBlockBaseUrl;
    final enabled = Pref.blockServerFailover;
    final bases = SponsorBlockServers.plan(
      current: saved,
      servers: _list.servers,
      write: write,
      enabled: enabled,
      skip: enabled ? _activeSkips() : const {},
    );
    final connect = enabled ? _attemptConnect : _singleConnect;
    final receive = enabled ? _attemptReceive : _singleReceive;
    final result = await SponsorBlockServers.walk<Response>(
      bases: bases,
      send: (base) async {
        final res = await _requestOnce(
          method: method,
          baseUrl: base,
          apiPath: apiPath,
          options: options,
          queryParameters: queryParameters,
          data: data,
          connectTimeout: connect,
          receiveTimeout: receive,
        );
        if (_retryable(res, write: write)) {
          _downUntil[base] = DateTime.now().add(cooldown);
          logger.i(
            '[SponsorBlock] $method $apiPath failed '
            'status=${res.statusCode} server=$base',
          );
        } else {
          _downUntil.remove(base);
        }
        return res;
      },
      shouldRetry: (res) => _retryable(res, write: write),
      statusOf: (res) => res.statusCode,
    );
    final base = result.baseUrl;
    if (result.exhausted) {
      logger.w(
        '[SponsorBlock] $method $apiPath exhausted '
        'attempts=${result.attempts} last=$base '
        'status=${result.value.statusCode}',
      );
    } else if (base != saved) {
      saveServer(base);
      logger.i(
        '[SponsorBlock] switched $saved -> $base '
        '(previous status=${result.previousStatus})',
      );
      _toast('空降服务器已切换到 ${SponsorBlockServers.hostOf(base)}');
    }
    return result.value;
  }

  static bool _retryable(Response res, {required bool write}) {
    if (res.requestOptions.extra['sponsorBlockCancel'] == true) return false;
    return SponsorBlockServers.shouldRetry(
      statusCode: res.statusCode,
      write: write,
      requestMayHaveLanded:
          res.requestOptions.extra['sponsorBlockLanded'] == true,
    );
  }

  static Set<String> _activeSkips() {
    final now = DateTime.now();
    final skip = <String>{};
    final expired = <String>[];
    _downUntil.forEach((url, until) {
      if (until.isAfter(now)) {
        skip.add(url);
      } else {
        expired.add(url);
      }
    });
    for (final url in expired) {
      _downUntil.remove(url);
    }
    return skip;
  }

  static Future<Response> _requestOnce({
    required String method,
    required String baseUrl,
    required String apiPath,
    required Options options,
    required Duration connectTimeout,
    required Duration receiveTimeout,
    Map<String, dynamic>? queryParameters,
    Object? data,
  }) async {
    _dio.options
      ..connectTimeout = connectTimeout
      ..sendTimeout = connectTimeout
      ..receiveTimeout = receiveTimeout;
    final path = apiPath.startsWith('/') ? apiPath.substring(1) : apiPath;
    final url = '$baseUrl/api/$path';
    try {
      final response = await _dio.request<dynamic>(
        url,
        data: data,
        queryParameters: queryParameters,
        options: Options(
          method: method,
          headers: {
            'user-agent': 'Dart/3.6 (dart:io)',
            'accept-encoding': 'gzip',
            ...?options.headers,
          },
          responseType: ResponseType.plain,
          validateStatus: (status) => true,
          followRedirects: options.followRedirects ?? true,
          receiveTimeout: receiveTimeout,
          sendTimeout: connectTimeout,
        ),
      );
      return Response(
        requestOptions: response.requestOptions,
        statusCode: response.statusCode,
        statusMessage: response.statusMessage,
        headers: response.headers,
        data: SponsorBlockServers.decodeResponseBody(response.data),
      );
    } on DioException catch (e) {
      return _fromDioException(e);
    }
  }

  static Future<Response> _fromDioException(DioException e) async {
    final extra = e.requestOptions.extra;
    if (e.type == DioExceptionType.cancel) {
      extra['sponsorBlockCancel'] = true;
      return Response(
        requestOptions: e.requestOptions,
        statusCode: -1,
        data: {'message': '请求已被取消，请重新请求'},
      );
    }
    final status = e.response?.statusCode;
    if (status != null && status > 0) {
      return Response(
        requestOptions: e.requestOptions,
        statusCode: status,
        statusMessage: e.response?.statusMessage,
        data: SponsorBlockServers.decodeResponseBody(e.response?.data),
      );
    }
    extra['sponsorBlockLanded'] =
        e.type == DioExceptionType.sendTimeout ||
        e.type == DioExceptionType.receiveTimeout ||
        e.type == DioExceptionType.transformTimeout;
    String message;
    try {
      message = await AccountManager.dioError(e);
    } catch (_) {
      message = e.message ?? e.type.name;
    }
    return Response(
      requestOptions: e.requestOptions,
      statusCode: -1,
      data: {'message': message},
    );
  }

  static void _toast(String message) {
    try {
      SmartDialog.showToast(message);
    } catch (e) {
      logger.i('[SponsorBlock] toast failed: $e');
    }
  }
}
