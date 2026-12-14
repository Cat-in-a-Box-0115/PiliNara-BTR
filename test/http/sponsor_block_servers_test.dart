import 'dart:io';

import 'package:PiliPlus/http/sponsor_block_servers.dart';
import 'package:flutter_test/flutter_test.dart';

SponsorBlockServer server(
  String url, {
  String mode = 'read-write',
  String role = 'mirror',
  String region = 'JP',
}) {
  return SponsorBlockServer(
    url: url,
    owner: 'owner',
    role: role,
    region: region,
    mode: mode,
  );
}

void main() {
  group('normalize', () {
    test('strips slash, default port, query, and host case', () {
      expect(
        SponsorBlockServers.normalize('https://BSB.0doo.dev/'),
        'https://bsb.0doo.dev',
      );
      expect(
        SponsorBlockServers.normalize('https://example.com:443/sb/?q=1#f'),
        'https://example.com/sb',
      );
      expect(
        SponsorBlockServers.normalize('http://example.com:8080/api'),
        'http://example.com:8080/api',
      );
    });

    test('rejects missing host, other schemes, and embedded user info', () {
      expect(SponsorBlockServers.normalize(''), null);
      expect(SponsorBlockServers.normalize('not a url'), null);
      expect(SponsorBlockServers.normalize('ftp://example.com'), null);
      expect(
        SponsorBlockServers.normalize('https://user:pass@example.com'),
        null,
      );
    });
  });

  group('tryParse', () {
    test('keeps valid servers and drops bad or duplicate urls', () {
      final list = SponsorBlockServers.tryParse({
        'schemaVersion': '4',
        'updatedAt': '2026-12-12',
        'servers': [
          {
            'url': 'https://bsb.0doo.dev/',
            'owner': 'first',
            'role': 'mirror',
            'region': 'SG',
            'mode': 'upstream-first',
            'provider': {'name': 'relay', 'url': 'https://example.com'},
          },
          {
            'url': 'https://bsb.0doo.dev',
            'owner': 'second',
            'role': 'mirror',
            'mode': 'read-write',
          },
          {'url': 'ftp://nope.example'},
          {'url': 'http://plain.example'},
          {'owner': 'missing'},
          'nope',
          {
            'url': 'https://ok.example',
            'role': 'primary',
            'region': 'JP',
            'mode': 'read-write',
          },
        ],
      });
      expect(list, isNotNull);
      expect(list!.schemaVersion, 4);
      expect(list.updatedAt, '2026-12-12');
      expect(list.servers.map((item) => item.url), [
        'https://bsb.0doo.dev',
        'https://ok.example',
      ]);
      expect(list.servers.first.owner, 'first');
      expect(list.servers.first.mode, 'upstream-first');
      expect(list.servers.first.acceptsWrites, isTrue);
      expect(list.servers.first.regionLabel, '新加坡');
      expect(list.servers.first.roleLabel, '镜像');
      expect(list.servers.first.providerName, 'relay');
      expect(list.find('https://OK.example/'), isNotNull);
    });

    test('returns null for empty or unreadable payloads', () {
      expect(SponsorBlockServers.tryParse(''), null);
      expect(SponsorBlockServers.tryParse('{'), null);
      expect(SponsorBlockServers.tryParse({'servers': []}), null);
      expect(
        SponsorBlockServers.tryParse({
          'servers': [
            {'url': 'notaurl'},
          ],
        }),
        null,
      );
    });

    test('bundled snapshot parses the community list', () async {
      final raw = await File(
        'assets/sponsor_block/servers.v4.json',
      ).readAsString();
      final list = SponsorBlockServers.tryParse(raw);
      expect(list, isNotNull);
      expect(list!.schemaVersion, 4);
      expect(list.updatedAt, '2026-12-12');
      expect(list.servers, hasLength(14));
      expect(list.servers.first.url, 'https://bsb.prts.cc');
      expect(list.servers.first.roleLabel, '主站');
      expect(list.servers.first.regionLabel, '新加坡');
      expect(list.servers.first.modeLabel, '可读写');
      final mirror = list.find('https://bsb.nkbe.top/');
      expect(mirror?.role, 'mirror');
      expect(mirror?.mode, 'upstream-first');
      expect(mirror?.acceptsWrites, isTrue);
      expect(mirror?.regionLabel, '台湾');
    });
  });

  group('decodeResponseBody', () {
    test('keeps uptime text and decodes json collections', () {
      expect(SponsorBlockServers.decodeResponseBody('12345'), '12345');
      expect(SponsorBlockServers.decodeResponseBody('  未找到 '), '  未找到 ');
      expect(SponsorBlockServers.decodeResponseBody('[{"a":1}]'), [
        {'a': 1},
      ]);
      expect(SponsorBlockServers.decodeResponseBody('{"ytbID":"abc"}'), {
        'ytbID': 'abc',
      });
      expect(SponsorBlockServers.decodeResponseBody('{nope'), '{nope');
      expect(SponsorBlockServers.decodeResponseBody(7), 7);
    });
  });

  group('shouldRetry', () {
    test('reads retry transport failures and 5xx, not 404 or other 4xx', () {
      bool read(int? status) => SponsorBlockServers.shouldRetry(
        statusCode: status,
        write: false,
      );
      expect(read(null), isTrue);
      expect(read(-1), isTrue);
      expect(read(408), isTrue);
      expect(read(500), isTrue);
      expect(read(503), isTrue);
      expect(read(200), isFalse);
      expect(read(301), isFalse);
      expect(read(400), isFalse);
      expect(read(403), isFalse);
      expect(read(404), isFalse);
      expect(read(409), isFalse);
      expect(read(429), isFalse);
    });

    test('writes only retry when the request likely never landed', () {
      bool write(int? status, {bool landed = false}) =>
          SponsorBlockServers.shouldRetry(
            statusCode: status,
            write: true,
            requestMayHaveLanded: landed,
          );
      expect(write(-1), isTrue);
      expect(write(null), isTrue);
      expect(write(-1, landed: true), isFalse);
      expect(write(502), isTrue);
      expect(write(503), isTrue);
      expect(write(504), isTrue);
      expect(write(500), isFalse);
      expect(write(408), isFalse);
      expect(write(404), isFalse);
      expect(write(429), isFalse);
      expect(write(200), isFalse);
    });
  });

  group('plan', () {
    final servers = [
      server('https://a.example', role: 'primary'),
      server('https://b.example'),
      server('https://c.example', mode: 'readonly'),
      server('https://d.example', mode: 'upstream-first'),
    ];

    test('starts at the current server and caps the read list', () {
      expect(
        SponsorBlockServers.plan(
          current: 'https://b.example',
          servers: servers,
          write: false,
          enabled: true,
        ),
        [
          'https://b.example',
          'https://c.example',
          'https://d.example',
        ],
      );
    });

    test('wraps to the front of the list', () {
      expect(
        SponsorBlockServers.plan(
          current: 'https://D.example/',
          servers: servers,
          write: false,
          enabled: true,
        ),
        [
          'https://d.example',
          'https://a.example',
          'https://b.example',
        ],
      );
    });

    test('tries a custom url first, then the list', () {
      expect(
        SponsorBlockServers.plan(
          current: 'https://custom.example',
          servers: servers,
          write: false,
          enabled: true,
        ),
        [
          'https://custom.example',
          'https://a.example',
          'https://b.example',
        ],
      );
    });

    test('write plan skips servers that do not accept writes', () {
      expect(
        SponsorBlockServers.plan(
          current: 'https://b.example',
          servers: servers,
          write: true,
          enabled: true,
        ),
        [
          'https://b.example',
          'https://d.example',
        ],
      );
    });

    test('still tries the current server once when every candidate is cooling down', () {
      expect(
        SponsorBlockServers.plan(
          current: 'https://b.example',
          servers: servers,
          write: false,
          enabled: true,
          skip: {
            'https://a.example',
            'https://b.example',
            'https://c.example',
            'https://d.example',
          },
        ),
        ['https://b.example'],
      );
    });

    test('skips cooled servers and continues in list order', () {
      expect(
        SponsorBlockServers.plan(
          current: 'https://a.example',
          servers: servers,
          write: false,
          enabled: true,
          skip: {'https://a.example', 'https://b.example'},
        ),
        [
          'https://c.example',
          'https://d.example',
        ],
      );
    });

    test('disabled failover stays on the current server', () {
      expect(
        SponsorBlockServers.plan(
          current: 'https://custom.example/sb/',
          servers: servers,
          write: false,
          enabled: false,
        ),
        ['https://custom.example/sb'],
      );
    });
  });

  group('walk', () {
    test('404 does not try the next server', () async {
      final calls = <String>[];
      final result = await SponsorBlockServers.walk<int>(
        bases: const ['https://a.example', 'https://b.example'],
        send: (base) async {
          calls.add(base);
          return base == 'https://a.example' ? 404 : 200;
        },
        shouldRetry: (status) => SponsorBlockServers.shouldRetry(
          statusCode: status,
          write: false,
        ),
        statusOf: (status) => status,
      );
      expect(calls, ['https://a.example']);
      expect(result.value, 404);
      expect(result.baseUrl, 'https://a.example');
      expect(result.exhausted, isFalse);
      expect(result.attempts, 1);
    });

    test('500 then 200 moves to the next server', () async {
      final calls = <String>[];
      final result = await SponsorBlockServers.walk<int>(
        bases: const ['https://a.example', 'https://b.example'],
        send: (base) async {
          calls.add(base);
          return base == 'https://a.example' ? 500 : 200;
        },
        shouldRetry: (status) => SponsorBlockServers.shouldRetry(
          statusCode: status,
          write: false,
        ),
        statusOf: (status) => status,
      );
      expect(calls, ['https://a.example', 'https://b.example']);
      expect(result.value, 200);
      expect(result.baseUrl, 'https://b.example');
      expect(result.exhausted, isFalse);
      expect(result.previousStatus, 500);
      expect(result.attempts, 2);
    });

    test('stops when every read attempt is a 5xx', () async {
      final result = await SponsorBlockServers.walk<int>(
        bases: const [
          'https://a.example',
          'https://b.example',
          'https://c.example',
        ],
        send: (base) async => 503,
        shouldRetry: (status) => SponsorBlockServers.shouldRetry(
          statusCode: status,
          write: false,
        ),
      );
      expect(result.exhausted, isTrue);
      expect(result.baseUrl, 'https://c.example');
      expect(result.attempts, 3);
    });

    test('write 500 does not try another server', () async {
      final calls = <String>[];
      final result = await SponsorBlockServers.walk<int>(
        bases: const ['https://a.example', 'https://b.example'],
        send: (base) async {
          calls.add(base);
          return 500;
        },
        shouldRetry: (status) => SponsorBlockServers.shouldRetry(
          statusCode: status,
          write: true,
        ),
      );
      expect(calls, ['https://a.example']);
      expect(result.exhausted, isFalse);
      expect(result.value, 500);
    });

    test('write transport failure can try one write-capable server', () async {
      final calls = <String>[];
      final result = await SponsorBlockServers.walk<int>(
        bases: const ['https://a.example', 'https://d.example'],
        send: (base) async {
          calls.add(base);
          return base == 'https://a.example' ? -1 : 200;
        },
        shouldRetry: (status) => SponsorBlockServers.shouldRetry(
          statusCode: status,
          write: true,
        ),
        statusOf: (status) => status,
      );
      expect(calls, ['https://a.example', 'https://d.example']);
      expect(result.value, 200);
      expect(result.previousStatus, -1);
      expect(result.exhausted, isFalse);
    });
  });
}
