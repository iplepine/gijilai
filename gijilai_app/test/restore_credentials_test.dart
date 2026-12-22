import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gijilai_app/restore_credentials.dart';

class FakeBridge implements RestoreBridge {
  bool supported = true;
  String? marker;
  bool clearOk = true;
  bool hasKey = false;
  String cookies = '';
  String getStatus = 'ok';
  final List<String> calls = [];
  final List<List<String>> setCookieCalls = [];

  @override
  Future<bool> isSupported() async => supported;
  @override
  Future<void> allowHost(String host) async {}
  @override
  Future<RestoreBridgeResult> create(String requestJson) async {
    calls.add('create');
    hasKey = true;
    return RestoreBridgeResult('ok', jsonEncode({'id': 'cred-1', 'type': 'public-key'}));
  }

  @override
  Future<RestoreBridgeResult> get(String requestJson) async {
    calls.add('get');
    if (getStatus != 'ok') return RestoreBridgeResult(getStatus);
    return RestoreBridgeResult('ok', jsonEncode({'id': 'cred-1'}));
  }

  @override
  Future<bool> clear() async {
    calls.add('clear');
    if (clearOk) hasKey = false;
    return clearOk;
  }

  @override
  Future<String?> readMarker() async => marker;
  @override
  Future<bool> writeMarker(String json) async {
    calls.add('writeMarker');
    marker = json;
    return true;
  }

  @override
  Future<bool> deleteMarker() async {
    calls.add('deleteMarker');
    marker = null;
    return true;
  }

  @override
  Future<bool> setCookies(String url, List<String> headers) async {
    setCookieCalls.add(headers);
    return true;
  }

  @override
  Future<String> getCookies(String url) async => cookies;
}

class FakeHttp implements RestoreHttp {
  final Map<String, RestoreHttpResponse Function(Object body)> routes = {};
  final List<String> paths = [];
  final List<String?> cookieHeaders = [];

  @override
  Future<RestoreHttpResponse> postJson(Uri uri, Object body, {String? cookieHeader}) async {
    final name = uri.pathSegments.last;
    paths.add(name);
    cookieHeaders.add(cookieHeader);
    final handler = routes[name];
    if (handler == null) return const RestoreHttpResponse(500, '{}');
    return handler(body);
  }
}

RestoreCredentialService build(FakeBridge b, FakeHttp h) => RestoreCredentialService(
  bridge: b,
  http: h,
  baseUri: Uri.parse('https://gijilai.com/'),
);

void wireLogin(FakeHttp h) {
  h.routes['login-options'] = (_) => const RestoreHttpResponse(200, '{"challenge":"c","rpId":"gijilai.com"}');
  h.routes['login-verify'] = (_) => const RestoreHttpResponse(200, '{"success":true}', [
    'sb-x-auth-token=abc; Max-Age=400; Path=/; Secure',
    'sb-x-auth-token.1=def; Max-Age=400; Path=/; Secure',
  ]);
}

void wireRegister(FakeHttp h) {
  h.routes['register-options'] = (_) => const RestoreHttpResponse(200, '{"options":{"challenge":"c"}}');
  h.routes['register-verify'] = (_) => const RestoreHttpResponse(200, '{"success":true}');
}

String activeMarker(String user) =>
    RestoreMarker(state: restoreStateActive, userId: user, credentialId: 'cred-1').toJson();

void main() {
  group('hasSupabaseAuthCookie', () {
    test('detects plain and chunked auth cookies only', () {
      expect(hasSupabaseAuthCookie('a=1; sb-abc-auth-token=xyz'), isTrue);
      expect(hasSupabaseAuthCookie('sb-abc-auth-token.0=xyz; sb-abc-auth-token.1=q'), isTrue);
      expect(hasSupabaseAuthCookie('sb-abc-auth-token-code-verifier=xyz'), isFalse);
      expect(hasSupabaseAuthCookie('theme=dark'), isFalse);
      expect(hasSupabaseAuthCookie(''), isFalse);
    });
  });

  group('marker', () {
    test('round trips and rejects junk', () {
      final m = RestoreMarker.tryParse(activeMarker('u1'))!;
      expect(m.state, restoreStateActive);
      expect(m.userId, 'u1');
      expect(RestoreMarker.tryParse('not json'), isNull);
      expect(RestoreMarker.tryParse('{"state":"weird"}'), isNull);
      expect(RestoreMarker.tryParse(null), isNull);
    });
  });

  group('restore on start', () {
    test('no marker: restores and applies each Set-Cookie header separately', () async {
      final b = FakeBridge();
      final h = FakeHttp()..routes.addAll({});
      wireLogin(h);
      final out = await build(b, h).tryRestoreOnStart();
      expect(out, RestoreOutcome.restored);
      expect(b.setCookieCalls.single.length, 2);
      expect(h.paths, ['login-options', 'login-verify']);
    });

    test('active marker means session ended on this device: no restore', () async {
      final b = FakeBridge()..marker = activeMarker('u1');
      final h = FakeHttp();
      wireLogin(h);
      expect(await build(b, h).tryRestoreOnStart(), RestoreOutcome.skipped);
      expect(h.paths, isEmpty);
      expect(b.calls, isNot(contains('get')));
    });

    test('clear_pending finishes the clear and does not restore', () async {
      final b = FakeBridge()
        ..hasKey = true
        ..marker = RestoreMarker(state: restoreStateClearPending, userId: 'u1', credentialId: 'c').toJson();
      final h = FakeHttp();
      wireLogin(h);
      expect(await build(b, h).tryRestoreOnStart(), RestoreOutcome.skipped);
      expect(b.hasKey, isFalse);
      expect(b.marker, isNull);
      expect(h.paths, isEmpty);
    });

    test('clear_pending stays if clear fails', () async {
      final b = FakeBridge()
        ..clearOk = false
        ..marker = RestoreMarker(state: restoreStateClearPending, userId: '', credentialId: '').toJson();
      await build(b, FakeHttp()).tryRestoreOnStart();
      expect(RestoreMarker.tryParse(b.marker)?.state, restoreStateClearPending);
    });

    test('no key on device -> none, no cookies', () async {
      final b = FakeBridge()..getStatus = 'none';
      final h = FakeHttp();
      wireLogin(h);
      expect(await build(b, h).tryRestoreOnStart(), RestoreOutcome.none);
      expect(b.setCookieCalls, isEmpty);
    });

    test('RESTORE_KEY_INVALID clears the key; other failures keep it', () async {
      final b = FakeBridge()..hasKey = true;
      final h = FakeHttp();
      wireLogin(h);
      h.routes['login-verify'] = (_) => const RestoreHttpResponse(401, '{"error":"RESTORE_KEY_INVALID"}');
      expect(await build(b, h).tryRestoreOnStart(), RestoreOutcome.none);
      expect(b.hasKey, isFalse);

      final b2 = FakeBridge()..hasKey = true;
      h.routes['login-verify'] = (_) => const RestoreHttpResponse(400, '{"error":"RESTORE_REQUEST_INVALID"}');
      expect(await build(b2, h).tryRestoreOnStart(), RestoreOutcome.failed);
      h.routes['login-verify'] = (_) => const RestoreHttpResponse(503, '{}');
      expect(await build(b2, h).tryRestoreOnStart(), RestoreOutcome.failed);
      expect(b2.hasKey, isTrue);
    });

    test('sign-out / manual login during restore discards the result', () async {
      final b = FakeBridge();
      final h = FakeHttp();
      final service = build(b, h);
      wireLogin(h);
      h.routes['login-verify'] = (_) {
        service.noteManualAuthChange();
        return const RestoreHttpResponse(200, '{}', ['sb-x-auth-token=abc; Path=/']);
      };
      expect(await service.tryRestoreOnStart(), RestoreOutcome.skipped);
      expect(b.setCookieCalls, isEmpty);
    });

    test('no key on device: no network call', () async {
      final bridge = FakeBridge()..getStatus = 'none';
      final http = FakeHttp();
      final service = RestoreCredentialService(
        bridge: bridge,
        http: http,
        baseUri: Uri.parse('https://gijilai.com/'),
      );
      expect(
        await service.tryRestoreOnStart(existingCookies: 'sb-x-auth-token=1'),
        RestoreOutcome.none,
      );
      expect(http.paths, isEmpty);
    });

    test('unsupported device does nothing', () async {
      final b = FakeBridge()..supported = false;
      final h = FakeHttp();
      expect(await build(b, h).tryRestoreOnStart(), RestoreOutcome.skipped);
      expect(h.paths, isEmpty);
    });

    test('network failure returns failed instead of throwing', () async {
      final b = FakeBridge();
      final h = FakeHttp(); // no routes -> 500
      expect(await build(b, h).tryRestoreOnStart(), RestoreOutcome.failed);
    });
  });

  group('registration', () {
    test('creates a key and writes an active marker when none exists', () async {
      final b = FakeBridge()..cookies = 'sb-x-auth-token=abc';
      final h = FakeHttp();
      wireRegister(h);
      await build(b, h).onSessionActive('u1');
      final m = RestoreMarker.tryParse(b.marker)!;
      expect(m.state, restoreStateActive);
      expect(m.userId, 'u1');
      expect(m.credentialId, 'cred-1');
      expect(h.cookieHeaders.first, 'sb-x-auth-token=abc');
    });

    test('active marker for the same user: nothing to do', () async {
      final b = FakeBridge()
        ..cookies = 'sb-x-auth-token=abc'
        ..marker = activeMarker('u1');
      final h = FakeHttp();
      wireRegister(h);
      await build(b, h).onSessionActive('u1');
      expect(h.paths, isEmpty);
    });

    test('does nothing without a session cookie', () async {
      final b = FakeBridge();
      final h = FakeHttp();
      wireRegister(h);
      await build(b, h).onSessionActive('u1');
      expect(h.paths, isEmpty);
      expect(b.marker, isNull);
    });

    test('failure keeps no marker so the next start retries', () async {
      final b = FakeBridge()..cookies = 'sb-x-auth-token=abc';
      final h = FakeHttp();
      wireRegister(h);
      h.routes['register-verify'] = (_) => const RestoreHttpResponse(500, '{}');
      final s = build(b, h);
      await s.onSessionActive('u1');
      expect(b.marker, isNull);
      h.routes['register-verify'] = (_) => const RestoreHttpResponse(200, '{}');
      await s.onSessionActive('u1');
      expect(RestoreMarker.tryParse(b.marker)?.state, restoreStateActive);
    });

    test('two overlapping runs do not both register', () async {
      final b = FakeBridge()..cookies = 'sb-x-auth-token=abc';
      final h = FakeHttp();
      wireRegister(h);
      final s = build(b, h);
      await Future.wait([s.onSessionActive('u1'), s.onSessionActive('u1')]);
      expect(h.paths.where((p) => p == 'register-options').length, 1);
    });

    test('sign-out while creating discards the new key', () async {
      final b = FakeBridge()..cookies = 'sb-x-auth-token=abc';
      final h = FakeHttp();
      wireRegister(h);
      final s = build(b, h);
      h.routes['register-options'] = (_) {
        s.noteManualAuthChange();
        return const RestoreHttpResponse(200, '{"options":{"challenge":"c"}}');
      };
      await s.onSessionActive('u1');
      expect(b.hasKey, isFalse);
      expect(b.marker, isNull);
    });
  });

  group('sign-out', () {
    test('writes clear_pending first, revokes, clears, then deletes the marker', () async {
      final b = FakeBridge()
        ..hasKey = true
        ..cookies = 'sb-x-auth-token=abc'
        ..marker = activeMarker('u1');
      final h = FakeHttp();
      h.routes['revoke'] = (body) {
        expect((body as Map)['credentialId'], 'cred-1');
        return const RestoreHttpResponse(200, '{}');
      };
      await build(b, h).onSessionEnded();
      expect(b.calls.first, 'writeMarker');
      expect(b.calls, containsAllInOrder(['writeMarker', 'clear', 'deleteMarker']));
      expect(h.paths, ['revoke']);
      expect(b.marker, isNull);
    });

    test('does not clear a new key registered while the revoke was pending', () async {
      final b = FakeBridge()
        ..hasKey = true
        ..cookies = 'sb-x-auth-token=abc'
        ..marker = activeMarker('u1');
      final h = FakeHttp();
      h.routes['revoke'] = (_) {
        b.marker = activeMarker('u2');
        return const RestoreHttpResponse(200, '{}');
      };
      await build(b, h).onSessionEnded();
      expect(b.hasKey, isTrue);
      expect(b.marker, activeMarker('u2'));
    });

    test('keeps clear_pending when clear fails, and revoke failure does not matter', () async {
      final b = FakeBridge()
        ..clearOk = false
        ..cookies = 'sb-x-auth-token=abc'
        ..marker = activeMarker('u1');
      final h = FakeHttp(); // revoke -> 500
      await build(b, h).onSessionEnded();
      expect(RestoreMarker.tryParse(b.marker)?.state, restoreStateClearPending);
      // 다음 시작에서도 복원하지 않는다.
      wireLogin(h);
      expect(await build(b, h).tryRestoreOnStart(), RestoreOutcome.skipped);
      expect(h.paths.where((p) => p.startsWith('login')), isEmpty);
    });
  });
}
