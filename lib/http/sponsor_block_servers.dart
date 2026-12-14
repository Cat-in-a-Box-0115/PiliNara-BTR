import 'dart:convert';

/// 空降服务器列表解析，以及一次请求里按顺序换服务器的纯逻辑。
///
/// 读请求（拉片段、用户信息、状态、端口查询）遇到这些情况才换下一台：
/// 网络错误、TLS 失败、连接超时、408、任意 5xx。
/// 404 和其他 4xx 不换：404 表示这部视频没有片段，服务器本身是通的。
///
/// 写请求（提交片段、投票、已观看、端口绑定）更保守，避免重复提交：
/// 只在请求多半没被服务器收下时再试（连接失败、TLS、连接超时，
/// 以及网关 502/503/504）。收到 500，或发送/响应超时，不再写第二台。
/// 后备服务器只选用 `read-write` 和 `upstream-first`
/// （后者会把写操作转到 upstreamUrl）。一次写操作最多再试 1 台。
///
/// 用户 ID 存在本机，原样发给当前服务器。独立的 read-write 库不共享统计；
/// upstream-first 镜像如果转到同一上游，统计跟上游走。
abstract final class SponsorBlockServers {
  static const maxReadAttempts = 3;
  static const maxWriteAttempts = 2;

  static const primaryListUrl =
      'https://nkbe.top/bilisponsorblock/servers.v4.json';
  static const mirrorListUrl =
      'https://raw.githubusercontent.com/BilibiliSponsorBlock/server_list/main/data/servers.json';
  static const assetPath = 'assets/sponsor_block/servers.v4.json';

  static const _regionLabels = <String, String>{
    'SG': '新加坡',
    'TW': '台湾',
    'HK': '香港',
    'JP': '日本',
    'US': '美国',
    'CN': '中国大陆',
    'CN-GZ': '广州',
    'CN-SH': '上海',
    'CN-BJ': '北京',
  };

  /// 去掉末尾斜杠、默认端口、查询串，主机名小写。非法地址返回 null。
  static String? normalize(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    if (uri.userInfo.isNotEmpty) return null;
    final defaultPort = uri.scheme == 'https' ? 443 : 80;
    final port = uri.hasPort && uri.port != defaultPort ? ':${uri.port}' : '';
    var host = uri.host.toLowerCase();
    if (host.contains(':')) host = '[$host]';
    var path = uri.path;
    if (path == '/') path = '';
    while (path.endsWith('/') && path.length > 1) {
      path = path.substring(0, path.length - 1);
    }
    return '${uri.scheme}://$host$port$path';
  }

  static String hostOf(String url) => Uri.tryParse(url)?.host ?? url;

  static String? _string(Object? value) => value is String ? value : null;

  static String _text(Object? value) => _string(value) ?? '';

  static int? _int(Object? value) => switch (value) {
    int v => v,
    String v => int.tryParse(v),
    _ => null,
  };

  static SponsorBlockServerList? tryParse(Object? source) {
    Object? json = source;
    if (source is String) {
      if (source.trim().isEmpty) return null;
      try {
        json = jsonDecode(source);
      } catch (_) {
        return null;
      }
    }
    if (json is! Map) return null;
    final rawServers = json['servers'];
    if (rawServers is! List) return null;
    final servers = <SponsorBlockServer>[];
    final seen = <String>{};
    for (final item in rawServers) {
      final server = SponsorBlockServer._fromJson(item);
      if (server == null || !seen.add(server.url)) continue;
      servers.add(server);
    }
    if (servers.isEmpty) return null;
    return SponsorBlockServerList(
      schemaVersion: _int(json['schemaVersion']),
      updatedAt: _string(json['updatedAt']),
      servers: List.unmodifiable(servers),
    );
  }

  /// 数字和普通文本保持字符串（uptime 接口返回纯数字文本）。
  /// 只解码 JSON 数组和对象。
  static Object? decodeResponseBody(Object? data) {
    if (data is! String) return data;
    final trimmed = data.trim();
    if (trimmed.isEmpty) return data;
    final first = trimmed.codeUnitAt(0);
    if (first != 0x7b && first != 0x5b) return data;
    try {
      return jsonDecode(trimmed);
    } catch (_) {
      return data;
    }
  }

  /// 传输失败（没有 HTTP 状态，或状态 <= 0）以及需要换服务器的 HTTP 状态。
  ///
  /// [requestMayHaveLanded] 为 true 表示发送/响应超时：写操作不再试下一台。
  static bool shouldRetry({
    required int? statusCode,
    required bool write,
    bool requestMayHaveLanded = false,
  }) {
    if (statusCode == null || statusCode <= 0) {
      if (write && requestMayHaveLanded) return false;
      return true;
    }
    if (statusCode == 408) return !write;
    if (write) {
      return statusCode == 502 || statusCode == 503 || statusCode == 504;
    }
    return statusCode >= 500 && statusCode < 600;
  }

  /// 当前地址排第一，然后按列表顺序向后绕回。
  /// [enabled] 为 false 时只返回当前地址。
  /// [skip] 里的地址先跳过；全部都在跳过名单里时仍返回当前地址，避免一次请求都不发。
  static List<String> plan({
    required String current,
    required List<SponsorBlockServer> servers,
    required bool write,
    required bool enabled,
    Set<String> skip = const {},
    int? maxAttempts,
  }) {
    final currentUrl = normalize(current) ?? current.trim();
    if (!enabled) return [currentUrl];
    final cap = maxAttempts ?? (write ? maxWriteAttempts : maxReadAttempts);
    if (cap <= 0) return [currentUrl];

    final filtered = <String>[
      for (final server in servers)
        if (!write || server.acceptsWrites) server.url,
    ];
    final ring = <String>[];
    final seen = <String>{};
    void add(String url) {
      if (url.isEmpty || !seen.add(url)) return;
      ring.add(url);
    }

    final index = filtered.indexOf(currentUrl);
    if (index == -1) {
      add(currentUrl);
      for (final url in filtered) {
        add(url);
      }
    } else {
      for (var i = 0; i < filtered.length; i++) {
        add(filtered[(index + i) % filtered.length]);
      }
    }

    final usable = [
      for (final url in ring)
        if (!skip.contains(url)) url,
    ];
    if (usable.isEmpty) return [currentUrl];
    if (usable.length <= cap) return usable;
    return usable.sublist(0, cap);
  }

  static Future<SponsorBlockWalkResult<T>> walk<T>({
    required List<String> bases,
    required Future<T> Function(String baseUrl) send,
    required bool Function(T value) shouldRetry,
    int? Function(T value)? statusOf,
  }) async {
    if (bases.isEmpty) {
      throw ArgumentError.value(bases, 'bases', 'must not be empty');
    }
    int? previousStatus;
    for (var i = 0; i < bases.length; i++) {
      final value = await send(bases[i]);
      final retry = shouldRetry(value);
      if (!retry || i == bases.length - 1) {
        return SponsorBlockWalkResult(
          value: value,
          baseUrl: bases[i],
          exhausted: retry,
          attempts: i + 1,
          previousStatus: previousStatus,
        );
      }
      previousStatus = statusOf?.call(value);
    }
    throw StateError('unreachable');
  }
}

class SponsorBlockServerList {
  const SponsorBlockServerList({
    required this.schemaVersion,
    required this.updatedAt,
    required this.servers,
  });

  final int? schemaVersion;
  final String? updatedAt;
  final List<SponsorBlockServer> servers;

  static const empty = SponsorBlockServerList(
    schemaVersion: null,
    updatedAt: null,
    servers: [],
  );

  SponsorBlockServer? find(String url) {
    final normalized = SponsorBlockServers.normalize(url);
    if (normalized == null) return null;
    for (final server in servers) {
      if (server.url == normalized) return server;
    }
    return null;
  }
}

class SponsorBlockServer {
  const SponsorBlockServer({
    required this.url,
    required this.owner,
    required this.role,
    required this.region,
    required this.mode,
    this.upstreamUrl,
    this.ipStack,
    this.providerName,
    this.providerUrl,
  });

  final String url;
  final String owner;
  final String role;
  final String region;
  final String mode;
  final String? upstreamUrl;
  final String? ipStack;
  final String? providerName;
  final String? providerUrl;

  /// read-write 自己落库；upstream-first 把写请求转到上游。
  bool get acceptsWrites => mode == 'read-write' || mode == 'upstream-first';

  String get roleLabel => switch (role) {
    'primary' => '主站',
    'mirror' => '镜像',
    '' => '未知',
    _ => role,
  };

  String get regionLabel {
    if (region.isEmpty) return '';
    return SponsorBlockServers._regionLabels[region] ?? region;
  }

  String get modeLabel => switch (mode) {
    'read-write' => '可读写',
    'upstream-first' => '优先上游',
    '' => '',
    _ => mode,
  };

  String get summary {
    final parts = <String>[
      roleLabel,
      if (regionLabel.isNotEmpty) regionLabel,
      if (owner.isNotEmpty) owner,
      if (modeLabel.isNotEmpty) modeLabel,
    ];
    return parts.join(' · ');
  }

  static SponsorBlockServer? _fromJson(Object? json) {
    if (json is! Map) return null;
    final url = SponsorBlockServers.normalize(
      SponsorBlockServers._text(json['url']),
    );
    // 列表来自网络，只接受 https。自定义地址仍可由用户填写 http。
    if (url == null || !url.startsWith('https://')) return null;
    final provider = json['provider'];
    String? providerName;
    String? providerUrl;
    if (provider is Map) {
      final name = SponsorBlockServers._string(provider['name']);
      final page = SponsorBlockServers._string(provider['url']);
      if (name != null && name.isNotEmpty) providerName = name;
      if (page != null && page.isNotEmpty) providerUrl = page;
    }
    final upstream = SponsorBlockServers.normalize(
      SponsorBlockServers._text(json['upstreamUrl']),
    );
    final ipStack = SponsorBlockServers._string(json['ipStack']);
    return SponsorBlockServer(
      url: url,
      owner: SponsorBlockServers._text(json['owner']),
      role: SponsorBlockServers._text(json['role']),
      region: SponsorBlockServers._text(json['region']),
      mode: SponsorBlockServers._text(json['mode']),
      upstreamUrl: upstream,
      ipStack: (ipStack == null || ipStack.isEmpty) ? null : ipStack,
      providerName: providerName,
      providerUrl: providerUrl,
    );
  }
}

class SponsorBlockWalkResult<T> {
  const SponsorBlockWalkResult({
    required this.value,
    required this.baseUrl,
    required this.exhausted,
    required this.attempts,
    required this.previousStatus,
  });

  final T value;
  final String baseUrl;

  /// 返回值本身仍是可切换的失败（名单用尽）。
  final bool exhausted;
  final int attempts;
  final int? previousStatus;
}
