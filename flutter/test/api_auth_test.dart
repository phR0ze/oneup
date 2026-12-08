import 'dart:convert';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oneup/providers/api.dart';
import 'package:oneup/ui/widgets/pairing.dart';

// Unsigned JWT with the given expiry offset; the client only reads `sub` and `exp`
String jwt(String name, Duration expiresIn, {int? sub}) {
  String b64(Map<String, dynamic> v) => base64Url.encode(utf8.encode(json.encode(v))).replaceAll('=', '');
  final exp = DateTime.now().add(expiresIn).millisecondsSinceEpoch ~/ 1000;
  return '${b64({'alg': 'HS512'})}.${b64({'sub': ?sub, 'name': name, 'exp': exp})}.sig';
}

/// Fake server: hands out device JWTs for a device token, rotating the token each time, and
/// records what each request carried
class FakeServer implements HttpClientAdapter {
  final requests = <(String, String?)>[];
  final extras = <String, Map<String, dynamic>>{};
  final bodies = <String, dynamic>{};
  bool deviceRemoved = false;
  int tokenCalls = 0;
  String currentToken = 'oneup_dev_test';
  bool cookieMode = false; // Browsers: token comes from the cookie, none in the reply
  Duration deviceJwtLife = const Duration(minutes: 15);
  String? rejectJwt; // Answer 401 to requests carrying this JWT once

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? body, Future<void>? cancel) async {
    final auth = options.headers['Authorization'] as String?;
    requests.add((options.path, auth));
    extras[options.path] = options.extra;
    bodies[options.path] = options.data;

    ResponseBody json(int status, Object data) => ResponseBody.fromString(jsonEncode(data), status,
      headers: {Headers.contentTypeHeader: [Headers.jsonContentType]});

    switch (options.path) {
      case '/api/devices/token':
        tokenCalls++;
        if (deviceRemoved || (!cookieMode && auth != 'Bearer $currentToken')) {
          return json(401, {'message': 'Device is not paired'});
        }
        currentToken = 'oneup_dev_next$tokenCalls';
        return json(200, {
          'access_token': jwt('device$tokenCalls', deviceJwtLife),
          'token_type': 'Bearer',
          if (!cookieMode) 'device_token': currentToken,
        });
      case '/api/login':
        return json(200, {'access_token': jwt('admin', const Duration(minutes: 15), sub: 7), 'token_type': 'Bearer'});
      case '/api/health':
        return json(200, {'message': 'OneUp API Services', 'auth_required': true, 'setup_required': true});
      case '/api/setup':
        return json(201, {
          if (!cookieMode) 'device_token': 'oneup_dev_setup',
          'device': {'id': 1, 'name': 'Linux', 'last_seen_at': null,
            'created_at': '2026-01-01T00:00:00Z', 'updated_at': '2026-01-01T00:00:00Z'},
        });
      default:
        if (rejectJwt != null && auth == 'Bearer $rejectJwt') {
          rejectJwt = null;
          return json(401, {'message': 'Access denied: invalid or expired token'});
        }
        return json(200, []);
    }
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late FakeServer server;
  late Api api;
  var removed = 0;
  final saved = <String>[];

  setUp(() {
    server = FakeServer();
    removed = 0;
    saved.clear();
    api = Api(baseUrl: 'https://oneup.example.com', deviceToken: 'oneup_dev_test')
      ..httpClientAdapter = server
      ..onDeviceRemoved = (() => removed++)
      ..onDeviceTokenRotated = (token) async => saved.add(token);
  });

  test('fetches a device JWT once and reuses it', () async {
    await api.getRoles();
    await api.getRoles();
    expect(server.tokenCalls, 1);
    expect(server.requests.where((r) => r.$1 == '/api/roles').every((r) => r.$2!.startsWith('Bearer ey')), isTrue);
  });

  test('concurrent requests share one token refresh', () async {
    await Future.wait([api.getRoles(), api.getUsers(), api.getCategories()]);
    expect(server.tokenCalls, 1);
  });

  test('renews a device JWT that is about to expire', () async {
    server.deviceJwtLife = const Duration(seconds: 30);
    await api.getRoles();
    await api.getRoles();
    expect(server.tokenCalls, 2);
  });

  test('retries once with a fresh JWT on a 401', () async {
    await api.getRoles();
    server.rejectJwt = server.requests.last.$2!.substring('Bearer '.length);
    final res = await api.getRoles();
    expect(res.isError, isFalse);
    expect(server.tokenCalls, 2);
  });

  test('reports a removed device and forgets its token', () async {
    server.deviceRemoved = true;
    final res = await api.getRoles();
    expect(res.isError, isTrue);
    expect(removed, 1);
    expect(api.isPaired, isFalse);
  });

  test('admin session is used after login, but login itself carries the device JWT', () async {
    final res = await api.login(handle: 'admin', password: 'secret');
    expect(res.isError, isFalse);
    expect(api.isAdminAuthorized(), isTrue);
    final login = server.requests.firstWhere((r) => r.$1 == '/api/login');
    expect(login.$2, isNotNull);

    await api.getDevices();
    final devices = server.requests.lastWhere((r) => r.$1 == '/api/devices');
    final payload = utf8.decode(base64Url.decode(base64Url.normalize(devices.$2!.split('.')[1])));
    expect(payload, contains('"admin"'));

    expect(api.adminUserId, 7);

    api.deauthorize();
    expect(api.isAdminAuthorized(), isFalse);
    expect(api.adminUserId, isNull);
  });

  test('reports whether the server waits to be set up', () async {
    final info = await api.serverInfo();
    expect(info.authRequired, isTrue);
    expect(info.setupRequired, isTrue);
  });

  test('setup sends the key and account without credentials and returns the pairing', () async {
    final fresh = Api(baseUrl: 'https://oneup.example.com')..httpClientAdapter = server;
    final res = await fresh.setup(setupKey: 'AAAA-BBBB', username: 'owner',
      password: 'password123', deviceName: 'Linux');
    expect(res.isError, isFalse);
    expect(res.data, ('oneup_dev_setup', 'Linux'));
    expect(server.requests.single, ('/api/setup', null));
    expect(server.bodies['/api/setup'], {'setup_key': 'AAAA-BBBB', 'username': 'owner',
      'password': 'password123', 'device_name': 'Linux', 'cookie': false});
  });

  test('unpaired apps send no credentials', () async {
    api.deviceToken = null;
    await api.getRoles();
    expect(server.requests.single.$2, isNull);
  });

  test('saves each rotated device token and uses it next time', () async {
    server.deviceJwtLife = const Duration(seconds: 30); // Forces an exchange per request
    await api.getRoles();
    await api.getRoles();
    expect(saved, ['oneup_dev_next1', 'oneup_dev_next2']);
    final exchanges = server.requests.where((r) => r.$1 == '/api/devices/token').map((r) => r.$2);
    expect(exchanges, ['Bearer oneup_dev_test', 'Bearer oneup_dev_next1']);
  });

  test('keeps the old token when saving the new one fails', () async {
    api.onDeviceTokenRotated = (_) async => throw Exception('keystore unavailable');
    await expectLater(api.getRoles(), throwsA(isA<DioException>()));
    expect(api.isPaired, isTrue);

    // The next exchange presents the old token again, which the real server accepts as a retry
    // since its replacement was never used
    api.onDeviceTokenRotated = (token) async => saved.add(token);
    server.currentToken = 'oneup_dev_test';
    await api.getRoles();
    expect(saved, ['oneup_dev_next2']);
  });

  test('browsers exchange the HttpOnly cookie without holding a token', () async {
    server.cookieMode = true;
    api = Api(baseUrl: 'https://oneup.example.com', cookieAuth: true)
      ..httpClientAdapter = server
      ..onDeviceTokenRotated = (token) async => saved.add(token);
    expect(api.isPaired, isTrue);

    final res = await api.getRoles();
    expect(res.isError, isFalse);
    final exchange = server.requests.firstWhere((r) => r.$1 == '/api/devices/token');
    expect(exchange.$2, isNull);
    expect(server.extras['/api/devices/token']?['withCredentials'], isTrue);
    expect(saved, isEmpty);
    expect(server.requests.last.$2, startsWith('Bearer ey'));
  });

  test('pairing QR codes round-trip', () {
    final uri = pairingUri('https://oneup.example.com', 'K7QX-M2PD');
    expect(parsePairingUri(uri), ('https://oneup.example.com', 'K7QX-M2PD'));
    expect(parsePairingUri('https://example.com'), isNull);
    expect(parsePairingUri('oneup://pair?server=https://oneup.example.com'), isNull);
    expect(parsePairingUri(setupUri('K7QX-M2PD')), isNull);
  });

  test('server host shown before trusting a scanned server', () {
    expect(serverHost('https://oneup.example.com'), 'oneup.example.com');
    expect(serverHost('http://192.168.1.10:8080'), '192.168.1.10:8080');
    expect(serverHost('https://oneup.example.com@evil.example.net/path'), 'evil.example.net');
    expect(serverHost('not a url'), isNull);
    expect(serverHost(''), isNull);
  });

  test('setup QR codes round trip and match the server log', () {
    // The server logs exactly this link (state::setup_uri)
    expect(setupUri('P4PE-AXN9-59VJ-5TD7-DCZX-DJM0'), 'oneup://setup?key=P4PE-AXN9-59VJ-5TD7-DCZX-DJM0');
    expect(parseSetupUri('oneup://setup?key=P4PE-AXN9-59VJ-5TD7-DCZX-DJM0'), 'P4PE-AXN9-59VJ-5TD7-DCZX-DJM0');
    expect(parseSetupUri('oneup://setup'), isNull);
    expect(parseSetupUri(pairingUri('https://oneup.example.com', 'K7QX-M2PD')), isNull);
  });
}
