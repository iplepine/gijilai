import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Android Restore Credentials 흐름. 새 기기 첫 실행에서 로그인 상태를 조용히 복원한다.
/// 어떤 실패도 로그인을 막거나 앱을 깨뜨리면 안 된다. 로그에는 coarse 결과만 남기고 내용은 남기지 않는다.

// 서버 RESTORE_RP_ID와 같아야 한다. 출시 후에는 바꿀 수 없다.
const _rpId = 'gijilai.com';

const restoreStateActive = 'active';
const restoreStateClearPending = 'clear_pending';

class RestoreMarker {
  const RestoreMarker({
    required this.state,
    required this.userId,
    required this.credentialId,
  });

  final String state;
  final String userId;
  final String credentialId;

  String toJson() => jsonEncode({
    'state': state,
    'userId': userId,
    'credentialId': credentialId,
  });

  /// 깨졌거나 알 수 없는 값은 마커 없음으로 본다.
  static RestoreMarker? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return null;
      final state = data['state'];
      if (state != restoreStateActive && state != restoreStateClearPending) {
        return null;
      }
      return RestoreMarker(
        state: state as String,
        userId: (data['userId'] ?? '').toString(),
        credentialId: (data['credentialId'] ?? '').toString(),
      );
    } catch (_) {
      return null;
    }
  }
}

/// 네이티브 Credential Manager 호출 결과. status: ok | none | error | unsupported
class RestoreBridgeResult {
  const RestoreBridgeResult(this.status, [this.json]);
  final String status;
  final String? json;
  bool get isOk => status == 'ok' && json != null;
}

abstract class RestoreBridge {
  Future<bool> isSupported();
  Future<void> allowHost(String host);
  Future<RestoreBridgeResult> create(String requestJson);
  Future<RestoreBridgeResult> get(String requestJson);
  Future<bool> clear();
  Future<String?> readMarker();
  Future<bool> writeMarker(String json);
  Future<bool> deleteMarker();
  Future<bool> setCookies(String url, List<String> setCookieHeaders);
  Future<String> getCookies(String url);
}

class MethodChannelRestoreBridge implements RestoreBridge {
  MethodChannelRestoreBridge([MethodChannel? channel])
    : _channel =
          channel ?? const MethodChannel('com.devho.gijilai/restore_credentials');

  final MethodChannel _channel;

  Future<T?> _call<T>(String method, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } catch (_) {
      return null;
    }
  }

  RestoreBridgeResult _result(Object? raw) {
    if (raw is Map) {
      final status = raw['status'];
      final json = raw['json'];
      return RestoreBridgeResult(
        status is String ? status : 'error',
        json is String ? json : null,
      );
    }
    return const RestoreBridgeResult('error');
  }

  @override
  Future<bool> isSupported() async =>
      (await _call<bool>('isSupported')) ?? false;

  @override
  Future<void> allowHost(String host) async {
    await _call<bool>('allowHost', {'host': host});
  }

  @override
  Future<RestoreBridgeResult> create(String requestJson) async =>
      _result(await _call<Object>('create', {'requestJson': requestJson}));

  @override
  Future<RestoreBridgeResult> get(String requestJson) async =>
      _result(await _call<Object>('get', {'requestJson': requestJson}));

  @override
  Future<bool> clear() async => (await _call<bool>('clear')) ?? false;

  @override
  Future<String?> readMarker() => _call<String>('readMarker');

  @override
  Future<bool> writeMarker(String json) async =>
      (await _call<bool>('writeMarker', {'json': json})) ?? false;

  @override
  Future<bool> deleteMarker() async =>
      (await _call<bool>('deleteMarker')) ?? false;

  @override
  Future<bool> setCookies(String url, List<String> setCookieHeaders) async =>
      (await _call<bool>('setCookies', {
        'url': url,
        'cookies': setCookieHeaders,
      })) ??
      false;

  @override
  Future<String> getCookies(String url) async =>
      (await _call<String>('getCookies', {'url': url})) ?? '';
}

class RestoreHttpResponse {
  const RestoreHttpResponse(
    this.statusCode,
    this.body, [
    this.setCookieHeaders = const [],
  ]);
  final int statusCode;
  final String body;

  /// 각 Set-Cookie 헤더를 쉼표로 합치지 않고 따로 보관한다.
  final List<String> setCookieHeaders;
}

abstract class RestoreHttp {
  Future<RestoreHttpResponse> postJson(
    Uri uri,
    Object body, {
    String? cookieHeader,
  });
}

class IoRestoreHttp implements RestoreHttp {
  IoRestoreHttp({this.timeout = const Duration(seconds: 5)});
  final Duration timeout;

  @override
  Future<RestoreHttpResponse> postJson(
    Uri uri,
    Object body, {
    String? cookieHeader,
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await client.postUrl(uri).timeout(timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (cookieHeader != null && cookieHeader.isNotEmpty) {
        request.headers.set(HttpHeaders.cookieHeader, cookieHeader);
      }
      request.add(utf8.encode(jsonEncode(body)));
      final response = await request.close().timeout(timeout);
      final text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);
      return RestoreHttpResponse(
        response.statusCode,
        text,
        List<String>.from(
          response.headers[HttpHeaders.setCookieHeader] ?? const <String>[],
        ),
      );
    } finally {
      client.close(force: true);
    }
  }
}

enum RestoreOutcome { restored, none, skipped, failed }

/// Supabase 인증 쿠키(sb-REF-auth-token, 청크면 .0/.1 …)가 있는지 본다.
bool hasSupabaseAuthCookie(String cookieHeader) {
  return RegExp(
    r'(^|;\s*)sb-[^=;\s]+-auth-token(\.\d+)?=[^;]',
  ).hasMatch(cookieHeader);
}

class RestoreCredentialService {
  RestoreCredentialService({
    required this.bridge,
    required this.http,
    required this.baseUri,
  });

  final RestoreBridge bridge;
  final RestoreHttp http;

  /// 서버와 쿠키의 기준 URL(앱의 targetUrl).
  final Uri baseUri;

  // 로그아웃/수동 로그인이 있으면 올려서 진행 중이던 복원·등록 결과를 버린다.
  int _generation = 0;
  bool _registering = false;

  Uri _endpoint(String name) => baseUri.replace(
    path: '/auth/restore/$name',
    query: null,
    fragment: null,
  );

  String get _cookieUrl => baseUri.replace(path: '/', query: null).toString();

  void _log(String outcome) => debugPrint('[restore] $outcome');

  /// 로그아웃이나 수동 로그인이 일어났음을 알린다. 진행 중인 복원 결과는 버려진다.
  void noteManualAuthChange() => _generation++;

  Future<bool> _supported() async {
    try {
      return await bridge.isSupported();
    } catch (_) {
      return false;
    }
  }

  // ───────── 앱 시작 시 복원 ─────────

  /// 첫 페이지를 열기 전에 호출한다. 전체 [timeout] 안에 끝나지 않으면 그대로 넘어간다.
  ///
  /// 쿠키가 이미 있어도 부른다. Auto Backup이 옛 기기의 WebView 쿠키를 복사해 오면 두 기기가
  /// 같은 refresh token을 쓰게 되므로, 옮겨 온 키가 있으면 이 기기만의 새 세션으로 바꾼다.
  Future<RestoreOutcome> tryRestoreOnStart({
    Duration timeout = const Duration(seconds: 6),
    String existingCookies = '',
  }) async {
    final attempt = _Attempt(_generation);
    try {
      return await _restore(attempt, existingCookies).timeout(
        timeout,
        onTimeout: () {
          attempt.cancelled = true;
          _log('failed(timeout)');
          return RestoreOutcome.failed;
        },
      );
    } catch (_) {
      attempt.cancelled = true;
      _log('failed');
      return RestoreOutcome.failed;
    }
  }

  Future<RestoreOutcome> _restore(_Attempt attempt, String existingCookies) async {
    if (!await _supported()) return RestoreOutcome.skipped;

    final marker = RestoreMarker.tryParse(await bridge.readMarker());
    if (marker != null) {
      if (marker.state == restoreStateClearPending) {
        // 로그아웃 정리가 끝나지 않았다. 끝내고 복원하지 않는다.
        await _finishClear();
      }
      // active: 이 기기에서 세션이 끝난 것이지 새 기기가 아니다. 복원하지 않는다.
      return RestoreOutcome.skipped;
    }

    // 키가 있는지 기기 안에서 먼저 본다(조회는 키를 소모하지 않는다). 대부분의 시작에는 키가
    // 없으므로 네트워크를 쓰지 않고 끝난다. 이 서명은 서버 챌린지가 아니라서 버린다.
    final probe = await bridge.get(_probeRequestJson());
    if (probe.status == 'none') {
      _log('none');
      return RestoreOutcome.none;
    }
    if (!probe.isOk) return RestoreOutcome.failed;

    final optionsRes = await http.postJson(_endpoint('login-options'), const {});
    if (optionsRes.statusCode != 200) return RestoreOutcome.failed;

    final got = await bridge.get(optionsRes.body);
    if (got.status == 'none') {
      _log('none');
      return RestoreOutcome.none;
    }
    if (!got.isOk) return RestoreOutcome.failed;

    final Object? assertion;
    try {
      assertion = jsonDecode(got.json!);
    } catch (_) {
      return RestoreOutcome.failed;
    }

    final verifyRes = await http.postJson(_endpoint('login-verify'), {
      'response': assertion,
    }, cookieHeader: existingCookies);
    if (verifyRes.statusCode == 401 && _errorCode(verifyRes.body) == 'RESTORE_KEY_INVALID') {
      await bridge.clear();
      _log('none(invalid key)');
      return RestoreOutcome.none;
    }
    if (verifyRes.statusCode != 200 || verifyRes.setCookieHeaders.isEmpty) {
      return RestoreOutcome.failed;
    }

    // 수동 로그인/로그아웃이 끼어들었거나 시간이 초과됐으면 결과를 버린다.
    if (attempt.cancelled || attempt.generation != _generation) {
      _log('discarded');
      return RestoreOutcome.skipped;
    }
    final applied = await bridge.setCookies(
      _cookieUrl,
      verifyRes.setCookieHeaders,
    );
    if (!applied) return RestoreOutcome.failed;
    _log('restored');
    return RestoreOutcome.restored;
  }

  String _probeRequestJson() {
    final random = Random.secure();
    final challenge = List<int>.generate(32, (_) => random.nextInt(256));
    return jsonEncode({
      'challenge': base64Url.encode(challenge).replaceAll('=', ''),
      'rpId': _rpId,
      'allowCredentials': const <Object>[],
      'userVerification': 'discouraged',
    });
  }

  String? _errorCode(String body) {
    try {
      final data = jsonDecode(body);
      return data is Map ? data['error'] as String? : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _finishClear() async {
    try {
      if (await bridge.clear()) await bridge.deleteMarker();
    } catch (_) {}
  }

  // ───────── 로그인 후 / 앱 시작 시 등록 ─────────

  /// 웹이 SESSION_ACTIVE를 알릴 때 호출. 활성 마커가 없으면 키를 만든다. 실패는 다음 시작에 재시도한다.
  Future<void> onSessionActive(String userId) async {
    if (userId.isEmpty || _registering) return;
    _registering = true;
    try {
      await _register(userId);
    } catch (_) {
      _log('failed(register)');
    } finally {
      _registering = false;
    }
  }

  Future<void> _register(String userId) async {
    if (!await _supported()) return;
    final generation = _generation;

    final marker = RestoreMarker.tryParse(await bridge.readMarker());
    if (marker != null) {
      if (marker.state == restoreStateActive && marker.userId == userId) {
        return;
      }
      // 이전 로그아웃 정리가 남았거나 다른 계정의 키다. 먼저 정리한다.
      if (!await bridge.clear()) return;
      await bridge.deleteMarker();
    }

    var cookies = await bridge.getCookies(_cookieUrl);
    if (!hasSupabaseAuthCookie(cookies)) return;

    final optionsRes = await http.postJson(
      _endpoint('register-options'),
      const {},
      cookieHeader: cookies,
    );
    await _applyCookies(optionsRes);
    if (optionsRes.statusCode != 200) return;
    final Object? options;
    try {
      final body = jsonDecode(optionsRes.body);
      options = body is Map ? body['options'] : null;
    } catch (_) {
      return;
    }
    if (options == null) return;

    final created = await bridge.create(jsonEncode(options));
    if (!created.isOk) return;

    if (generation != _generation) {
      // 만드는 중에 로그아웃됐다. 만든 키를 바로 버린다.
      await bridge.clear();
      return;
    }

    final Object? registration;
    try {
      registration = jsonDecode(created.json!);
    } catch (_) {
      return;
    }
    cookies = await bridge.getCookies(_cookieUrl);
    final verifyRes = await http.postJson(
      _endpoint('register-verify'),
      {'response': registration},
      cookieHeader: cookies,
    );
    await _applyCookies(verifyRes);
    if (verifyRes.statusCode != 200) return;

    if (generation != _generation) {
      await bridge.clear();
      return;
    }
    final credentialId = (registration is Map ? registration['id'] : null)
        ?.toString();
    if (credentialId == null || credentialId.isEmpty) return;
    await bridge.writeMarker(
      RestoreMarker(
        state: restoreStateActive,
        userId: userId,
        credentialId: credentialId,
      ).toJson(),
    );
    _log('registered');
  }

  // 서버가 토큰을 갱신해 내려준 쿠키는 WebView에 그대로 반영한다(갱신 토큰 불일치 방지).
  Future<void> _applyCookies(RestoreHttpResponse res) async {
    if (res.setCookieHeaders.isEmpty) return;
    await bridge.setCookies(_cookieUrl, res.setCookieHeaders);
  }

  // ───────── 로그아웃 / 탈퇴 ─────────

  /// 웹이 SESSION_ENDED를 알릴 때 호출. 사용자의 로그아웃을 지연시키지 않도록 호출 쪽은 await하지 않는다.
  Future<void> onSessionEnded() async {
    _generation++;
    try {
      if (!await _supported()) return;
      final existing = RestoreMarker.tryParse(await bridge.readMarker());
      // 가장 먼저 clear_pending을 적는다. 이후 어디서 끊겨도 다음 시작에서 복원하지 않고 정리를 마친다.
      await bridge.writeMarker(
        RestoreMarker(
          state: restoreStateClearPending,
          userId: existing?.userId ?? '',
          credentialId: existing?.credentialId ?? '',
        ).toJson(),
      );

      final credentialId = existing?.credentialId ?? '';
      if (credentialId.isNotEmpty) {
        try {
          final cookies = await bridge.getCookies(_cookieUrl);
          if (hasSupabaseAuthCookie(cookies)) {
            await http
                .postJson(_endpoint('revoke'), {
                  'credentialId': credentialId,
                }, cookieHeader: cookies)
                .timeout(const Duration(seconds: 4));
          }
        } catch (_) {
          // best-effort: 서버 키가 남아도 기기 키를 지우므로 복원에 쓸 수 없다.
        }
      }

      // 폐기를 기다리는 사이 다시 로그인해 새 키가 등록됐으면 그 키를 지우지 않는다.
      final latest = RestoreMarker.tryParse(await bridge.readMarker());
      if (latest?.state == restoreStateClearPending) await _finishClear();
    } catch (_) {
      _log('failed(clear)');
    }
  }
}

class _Attempt {
  _Attempt(this.generation);
  final int generation;
  bool cancelled = false;
}
