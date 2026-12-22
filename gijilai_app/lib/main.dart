import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui';

import 'package:app_links/app_links.dart';
import 'package:crypto/crypto.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:kakao_flutter_sdk_share/kakao_flutter_sdk_share.dart'
    as kakao_share;
import 'package:kakao_flutter_sdk_user/kakao_flutter_sdk_user.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:timezone/timezone.dart' as tz;
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'firebase_options.dart';
import 'iap/iap_product_selection.dart';
import 'iap/iap_retry_policy.dart';
import 'restore_credentials.dart';

enum _IapDeliveryResult { delivered, failed, retryable, authRequired, deferred }

class _AndroidIntentUri {
  const _AndroidIntentUri({
    required this.launchUri,
    required this.browserFallbackUri,
    required this.packageName,
  });

  final Uri? launchUri;
  final Uri? browserFallbackUri;
  final String? packageName;
}

class _RequiredAppUpdate {
  const _RequiredAppUpdate({
    required this.platform,
    required this.currentBuildNumber,
    required this.minSupportedBuild,
    required this.storeUrl,
    required this.title,
    required this.message,
  });

  final String platform;
  final int currentBuildNumber;
  final int minSupportedBuild;
  final String storeUrl;
  final String title;
  final String message;
}

class NativeCapabilityRegistry {
  const NativeCapabilityRegistry();

  static const int contractVersion = 2;
  static const bool supportsHaptics = true;
  static bool get supportsVoiceInput => Platform.isAndroid;
  static bool get supportsKakaoLogin => Platform.isAndroid || Platform.isIOS;
  static bool get supportsKakaoNativeAuth =>
      Platform.isAndroid || Platform.isIOS;
  static bool get supportsAppleNativeAuth => Platform.isIOS;
  static bool get supportsGoogleLogin =>
      (Platform.isAndroid || Platform.isIOS) && _googleWebClientId.isNotEmpty;
  static bool get supportsGoogleNativeAuth => supportsGoogleLogin;

  static const Map<String, bool> supportedScreens = {
    'login': true,
    'payment': false,
    'subscription': false,
    'notifications': false,
    'profile': false,
  };

  static Map<String, bool> get nativeAuthProviders => {
    'kakao': supportsKakaoNativeAuth,
    'apple': supportsAppleNativeAuth,
    'google': supportsGoogleNativeAuth,
  };

  bool supportsScreen(String screenKey) {
    return supportedScreens[screenKey] ?? false;
  }

  bool supportsNativeAuthProvider(String provider) {
    return nativeAuthProviders[provider] ?? false;
  }

  bool supportsLoginProvider(String provider) {
    return switch (provider) {
      'kakao' => supportsKakaoLogin,
      'apple' => Platform.isIOS || Platform.isAndroid,
      'google' => supportsGoogleLogin,
      _ => false,
    };
  }

  /// [harmonyReportPurchase]는 스토어가 궁합 리포트 단품을 실제로 돌려줄 때만 true다.
  /// 상품이 없거나(미등록·심사 전) 조회에 실패하면 웹은 잠금을 켜지 않는다.
  String toJavaScriptObjectLiteral({bool harmonyReportPurchase = false}) {
    final screens = supportedScreens.entries
        .map((entry) => "'${entry.key}': ${entry.value}")
        .join(', ');
    final authProviders = nativeAuthProviders.entries
        .map((entry) => "'${entry.key}': ${entry.value}")
        .join(', ');
    return '''
      {
        contractVersion: $contractVersion,
        haptics: $supportsHaptics,
        voiceInput: $supportsVoiceInput,
        harmonyReportPurchase: $harmonyReportPurchase,
        supportedScreens: { $screens },
        nativeAuthProviders: { $authProviders }
      }
    ''';
  }
}

const String _googleWebClientId = String.fromEnvironment(
  'GOOGLE_WEB_CLIENT_ID',
  defaultValue:
      '247682708380-ibd5vrskhud6dhqf3jca9v9hp1dadad0.apps.googleusercontent.com',
);
const String _googleIosClientId = String.fromEnvironment(
  'GOOGLE_IOS_CLIENT_ID',
  defaultValue:
      '247682708380-fhagldmd4r7s32efqp466ifc8prk8u6k.apps.googleusercontent.com',
);
const bool _enableIosIapFallback = bool.fromEnvironment(
  'GIJILAI_ENABLE_IOS_IAP_FALLBACK',
);

// FCM 백그라운드 핸들러(top-level 필수). notification 페이로드는 백그라운드에서
// 시스템이 자동 표시하므로 별도 처리는 하지 않는다.
@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {}

Future<void> main() async {
  await runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      KakaoSdk.init(
        nativeAppKey: '8d63a45bb147379940cda43c72e841d6',
        customScheme: 'kakao8d63a45bb147379940cda43c72e841d6',
      );
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );

      FirebaseMessaging.onBackgroundMessage(
        _firebaseMessagingBackgroundHandler,
      );

      await FirebaseCrashlytics.instance.setCrashlyticsCollectionEnabled(
        !kDebugMode,
      );
      await FirebaseCrashlytics.instance.setCustomKey(
        'app_platform',
        defaultTargetPlatform.name,
      );
      await FirebaseCrashlytics.instance.setCustomKey(
        'webview_target',
        MainWebView.targetUrl,
      );

      await _configureDebugStoreKit();

      FlutterError.onError =
          FirebaseCrashlytics.instance.recordFlutterFatalError;
      PlatformDispatcher.instance.onError = (error, stack) {
        FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
        return true;
      };

      runApp(const GijilaiApp());
    },
    (error, stack) {
      FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
    },
  );
}

Future<void> _configureDebugStoreKit() async {
  if (!Platform.isIOS || kReleaseMode || !_enableIosIapFallback) return;

  try {
    // ignore: deprecated_member_use
    await InAppPurchaseStoreKitPlatform.enableStoreKit1();
    InAppPurchaseStoreKitPlatform.registerPlatform();
    debugPrint('IAP debug: StoreKit 1 platform registered for simulator tests');
  } catch (e) {
    debugPrint('IAP debug StoreKit configuration failed: $e');
    await FirebaseCrashlytics.instance.recordError(
      e,
      StackTrace.current,
      reason: 'IAP debug StoreKit configuration failed',
    );
  }
}

class GijilaiApp extends StatelessWidget {
  const GijilaiApp({super.key});

  @override
  Widget build(BuildContext context) {
    const overlayStyle = SystemUiOverlayStyle(
      statusBarIconBrightness: Brightness.dark,
      statusBarBrightness: Brightness.light,
      systemNavigationBarIconBrightness: Brightness.dark,
      systemNavigationBarContrastEnforced: false,
    );

    return MaterialApp(
      title: '기질아이',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2F4F3E)),
        useMaterial3: true,
      ),
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: overlayStyle,
        child: ColoredBox(
          color: const Color(0xFFF9F8F6),
          child: child ?? const SizedBox.shrink(),
        ),
      ),
      home: const MainWebView(),
      debugShowCheckedModeBanner: false,
    );
  }
}

class MainWebView extends StatefulWidget {
  const MainWebView({super.key});

  static const targetUrl = String.fromEnvironment(
    'GIJILAI_WEB_URL',
    defaultValue: 'https://gijilai.com/',
  );

  @override
  State<MainWebView> createState() => _MainWebViewState();
}

class _MainWebViewState extends State<MainWebView> with WidgetsBindingObserver {
  static const _permissionsChannel = MethodChannel(
    'com.devho.gijilai/permissions',
  );
  static const _iosSubscriptionProductId = 'gijilai_premium_montly';
  static const _androidSubscriptionProductId = 'monthly_premium';
  // 궁합 리포트 단품(소모성) — 두 스토어 같은 ID. 웹 `HARMONY_REPORT_IAP_PRODUCT_ID`와 맞춘다.
  static const _harmonyReportProductId = 'gijilai_harmony_report';
  static const _harmonyReportProduct = 'harmony_report';
  static const _practiceReminderNotificationId = 1001;
  static const _practiceReminderTestNotificationId = 1002;
  static const _practiceReminderEnabledKey = 'practice_reminder_enabled';
  static const _practiceReminderTimeKey = 'practice_reminder_time';
  static const _practiceReminderTitleKey = 'practice_reminder_title';
  static const _practiceReminderBodyKey = 'practice_reminder_body';
  static const _practiceReminderPayloadKey = 'practice_reminder_payload';
  static const _tutorialCompletedKey = 'gijilai_tutorial_completed_v1';
  static const _nativeCapabilities = NativeCapabilityRegistry();

  WebViewController? _controller;
  // Android 전용: 새 기기 로그인 복원(Restore Credentials). iOS에서는 만들지 않는다.
  final RestoreCredentialService? _restoreService = Platform.isAndroid
      ? RestoreCredentialService(
          bridge: MethodChannelRestoreBridge(),
          http: IoRestoreHttp(),
          baseUri: Uri.parse(MainWebView.targetUrl),
        )
      : null;
  PackageInfo? _packageInfo;
  StreamSubscription<List<PurchaseDetails>>? _purchaseSubscription;
  StreamSubscription<Uri>? _appLinkSubscription;
  final InAppPurchase _iap = InAppPurchase.instance;
  final AppLinks _appLinks = AppLinks();
  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();
  Uri? _pendingAuthCallbackUri;
  Uri? _pendingAppOpenUri;
  _RequiredAppUpdate? _requiredAppUpdate;
  final List<PurchaseDetails> _pendingIapDeliveries = <PurchaseDetails>[];
  String? _pendingLoginRedirectPath;
  DateTime? _lastBackPressedAt;
  bool _showNativeLogin = false;
  bool _isWebEmailLoginVisible = false;
  bool _canUseKakaoLogin =
      !Platform.isAndroid && NativeCapabilityRegistry.supportsKakaoLogin;
  bool _isNativeDialogVisible = false;
  bool _authInProgress = false;
  bool _externalAuthInProgress = false;
  bool _postNativeAuthNavigationInProgress = false;
  bool _isCompletingNativeAuth = false;
  bool _hasRenderedFirstPage = false;
  bool _isWebPageLoading = false;
  bool _iapLaunchInProgress = false;
  // 궁합 리포트 단품을 사려는 아이. 스토어 거래에도 계정 토큰으로 실리지만,
  // 서버가 토큰을 못 읽는 경우를 대비해 진행 중인 구매에 한해 함께 보낸다.
  String? _pendingHarmonyChildId;
  bool _harmonyReportProductAvailable = false;
  bool _iapDeliveryInProgress = false;
  bool _iapDeliveryWaitingForAuth = false;
  bool _iapUserRestoreInProgress = false;
  final Map<String, int> _iapDeliveryAttempts = <String, int>{};
  Timer? _iapDeliveryRetryTimer;
  Timer? _iapUserRestoreFeedbackTimer;
  bool _nativeVoiceInputInProgress = false;
  bool _isInitializingWebView = false;
  bool _isCheckingRequiredUpdate = false;
  bool _tutorialStateLoaded = false;
  bool _showTutorial = false;
  Timer? _nativeAuthWatchdogTimer;
  AppLifecycleState _appLifecycleState = AppLifecycleState.resumed;
  bool _pendingAuthLoadingResetOnResume = false;
  int _webPageLoadProgress = 0;

  String get _subscriptionProductId => Platform.isIOS
      ? _iosSubscriptionProductId
      : _androidSubscriptionProductId;
  bool get _useIosDebugPurchaseFallback =>
      Platform.isIOS && !kReleaseMode && _enableIosIapFallback;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initAppLinks());
    unawaited(_initIAP());
    unawaited(_initLocalNotifications());
    unawaited(_setupFcm());
    unawaited(_initWebView());
    unawaited(_restoreTutorialState());
  }

  Future<void> _restoreTutorialState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final completed = prefs.getBool(_tutorialCompletedKey) ?? false;
      if (!mounted) return;
      setState(() {
        _tutorialStateLoaded = true;
        _showTutorial = !completed;
      });
    } catch (e, stack) {
      debugPrint('Tutorial state restore error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          stack,
          reason: 'Tutorial state restore error',
        ),
      );
      if (!mounted) return;
      setState(() {
        _tutorialStateLoaded = true;
      });
    }
  }

  Future<void> _completeTutorial() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_tutorialCompletedKey, true);
    } catch (e, stack) {
      debugPrint('Tutorial state save error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          stack,
          reason: 'Tutorial state save error',
        ),
      );
    }

    if (!mounted) return;
    setState(() {
      _showTutorial = false;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appLifecycleState = state;
    if (state != AppLifecycleState.resumed) {
      return;
    }

    if (_pendingAuthLoadingResetOnResume) {
      _pendingAuthLoadingResetOnResume = false;
      unawaited(_notifyWebAuthLoadingDone());
    }

    if (_externalAuthInProgress) {
      unawaited(_resetAuthLoadingAfterCancelledHandoff());
    }

    if (_requiredAppUpdate != null) {
      unawaited(_refreshRequiredUpdateStatus());
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    unawaited(_syncWebAppContext());
  }

  Future<void> _initAppLinks() async {
    try {
      final initialUri = await _appLinks.getInitialLink();
      if (initialUri != null) {
        _handleIncomingAppUri(initialUri);
      }

      _appLinkSubscription = _appLinks.uriLinkStream.listen(
        (uri) => unawaited(_handleIncomingAppUri(uri)),
        onError: (error) {
          debugPrint('App link stream error: $error');
          unawaited(
            FirebaseCrashlytics.instance.recordError(
              error,
              StackTrace.current,
              reason: 'App link stream error',
            ),
          );
        },
      );
    } catch (e) {
      debugPrint('App links init error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'App links init error',
        ),
      );
    }
  }

  Future<void> _initLocalNotifications() async {
    try {
      tz.initializeTimeZones();
      final timeZoneName =
          (await FlutterTimezone.getLocalTimezone()).identifier;
      tz.setLocalLocation(tz.getLocation(timeZoneName));

      const android = AndroidInitializationSettings('@mipmap/ic_launcher');
      const ios = DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      );
      const settings = InitializationSettings(android: android, iOS: ios);

      await _localNotifications.initialize(
        settings,
        onDidReceiveNotificationResponse: _handleNotificationResponse,
      );

      // 공동양육자 푸시(FCM)용 안드로이드 알림 채널. fcm.ts의 channel_id 'coparent'와 일치해야 한다.
      final androidPlugin = _localNotifications
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      await androidPlugin?.createNotificationChannel(
        const AndroidNotificationChannel(
          'coparent',
          '공동양육자 알림',
          description: '공동양육자가 상담을 남기면 알려드려요.',
          importance: Importance.high,
        ),
      );

      final launchDetails = await _localNotifications
          .getNotificationAppLaunchDetails();
      final launchPayload = launchDetails?.notificationResponse?.payload;
      if (launchDetails?.didNotificationLaunchApp == true &&
          launchPayload?.isNotEmpty == true) {
        unawaited(_openWebPath(launchPayload!));
      }
      await _restorePracticeReminder();
    } catch (e) {
      debugPrint('Local notifications init error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'Local notifications init error',
        ),
      );
    }
  }

  void _handleNotificationResponse(NotificationResponse response) {
    final payload = response.payload;
    if (payload == null || payload.isEmpty) return;
    unawaited(_openWebPath(payload));
  }

  Future<void> _openWebPath(String rawPath) async {
    final uri = Uri(
      scheme: 'gijilai',
      host: 'open',
      queryParameters: {'path': rawPath},
    );
    _pendingAppOpenUri = uri;
    await _consumePendingAppOpenUri();
  }

  // ===== FCM (원격 푸시) =====
  // 네이티브가 토큰을 얻어 WebView(세션 보유)로 넘기면 웹이 /api/notifications/token 에 등록한다.
  String? _fcmToken;

  Future<void> _setupFcm() async {
    try {
      final messaging = FirebaseMessaging.instance;
      await messaging.requestPermission();
      // iOS 포그라운드에서도 배너 표시
      await messaging.setForegroundNotificationPresentationOptions(
        alert: true,
        badge: true,
        sound: true,
      );

      final token = await messaging.getToken();
      if (token != null && token.isNotEmpty) {
        _fcmToken = token;
        unawaited(_pushFcmTokenToWeb());
      }
      messaging.onTokenRefresh.listen((newToken) {
        _fcmToken = newToken;
        unawaited(_pushFcmTokenToWeb());
      });

      // 포그라운드 수신 → 로컬 알림으로 표시(안드로이드는 자동 표시 안 됨)
      FirebaseMessaging.onMessage.listen(_showFcmForegroundNotification);
      // 백그라운드에서 알림 탭 → 딥링크 이동
      FirebaseMessaging.onMessageOpenedApp.listen(_handleFcmMessageTap);
      // 종료 상태에서 알림 탭으로 앱이 열린 경우
      final initial = await messaging.getInitialMessage();
      if (initial != null) _handleFcmMessageTap(initial);
    } catch (e) {
      debugPrint('FCM setup error: $e');
    }
  }

  Future<void> _pushFcmTokenToWeb() async {
    final controller = _controller;
    final token = _fcmToken;
    if (controller == null || token == null || token.isEmpty) return;
    final platform = Platform.isIOS ? 'ios' : 'android';
    final payload = jsonEncode({'token': token, 'platform': platform});
    try {
      await controller.runJavaScript('''
        window.__gijilaiFcmToken = $payload;
        window.dispatchEvent(new CustomEvent('gijilai:fcmToken', { detail: window.__gijilaiFcmToken }));
      ''');
    } catch (e) {
      debugPrint('FCM token bridge error: $e');
    }
  }

  String? _fcmDeepLink(RemoteMessage message) {
    final url = message.data['url'];
    if (url is String && url.isNotEmpty) return url;
    final sessionId = message.data['sessionId'];
    if (sessionId is String && sessionId.isNotEmpty) {
      return '/consultations/$sessionId';
    }
    return null;
  }

  void _handleFcmMessageTap(RemoteMessage message) {
    final path = _fcmDeepLink(message);
    if (path != null) unawaited(_openWebPath(path));
  }

  Future<void> _showFcmForegroundNotification(RemoteMessage message) async {
    final notification = message.notification;
    if (notification == null) return;
    try {
      await _localNotifications.show(
        notification.hashCode,
        notification.title,
        notification.body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'coparent',
            '공동양육자 알림',
            channelDescription: '공동양육자가 상담을 남기면 알려드려요.',
            importance: Importance.high,
            priority: Priority.high,
          ),
          iOS: DarwinNotificationDetails(),
        ),
        payload: _fcmDeepLink(message),
      );
    } catch (e) {
      debugPrint('FCM foreground notification error: $e');
    }
  }

  Uri _appVersionPolicyUri({required String platform, required int build}) {
    final targetUri = Uri.parse(MainWebView.targetUrl);
    return targetUri.replace(
      path: '/api/app-version',
      queryParameters: {'platform': platform, 'build': build.toString()},
      fragment: null,
    );
  }

  int? _jsonInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  String? _jsonString(Object? value) {
    if (value == null) return null;
    final text = value.toString().trim();
    return text.isEmpty ? null : text;
  }

  String _platformKey() {
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    return 'other';
  }

  Future<_RequiredAppUpdate?> _fetchRequiredAppUpdate() async {
    final platform = _platformKey();
    if (platform != 'android' && platform != 'ios') return null;

    final packageInfo = _packageInfo ??= await PackageInfo.fromPlatform();
    final currentBuildNumber = int.tryParse(packageInfo.buildNumber);
    if (currentBuildNumber == null) {
      debugPrint('App update check skipped: invalid build number');
      return null;
    }

    final uri = _appVersionPolicyUri(
      platform: platform,
      build: currentBuildNumber,
    );
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);

    try {
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 4));
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');

      final response = await request.close().timeout(
        const Duration(seconds: 6),
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        debugPrint('App update check skipped: HTTP ${response.statusCode}');
        return null;
      }

      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 4));
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) return null;

      final policy = decoded[platform];
      if (policy is! Map<String, dynamic>) return null;

      final minSupportedBuild = _jsonInt(policy['minSupportedBuild']) ?? 0;
      if (currentBuildNumber >= minSupportedBuild) return null;

      final fallbackStoreUrl = Platform.isAndroid
          ? 'https://play.google.com/store/apps/details?id=${packageInfo.packageName}'
          : 'https://apps.apple.com/app/id6761619239';

      return _RequiredAppUpdate(
        platform: platform,
        currentBuildNumber: currentBuildNumber,
        minSupportedBuild: minSupportedBuild,
        storeUrl: _jsonString(policy['storeUrl']) ?? fallbackStoreUrl,
        title: _jsonString(policy['title']) ?? '앱 업데이트가 필요해요',
        message:
            _jsonString(policy['message']) ?? '안정적인 이용을 위해 최신 버전으로 업데이트해주세요.',
      );
    } catch (e, stack) {
      debugPrint('App update check failed: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          stack,
          reason: 'App update check failed',
        ),
      );
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _refreshRequiredUpdateStatus() async {
    if (_isCheckingRequiredUpdate) return;

    if (mounted) {
      setState(() {
        _isCheckingRequiredUpdate = true;
      });
    }

    final requiredUpdate = await _fetchRequiredAppUpdate();
    if (!mounted) return;

    setState(() {
      _requiredAppUpdate = requiredUpdate;
      _isCheckingRequiredUpdate = false;
    });

    if (requiredUpdate == null && _controller == null) {
      unawaited(_initWebView());
    }
  }

  Future<void> _openRequiredUpdateStore() async {
    final requiredUpdate = _requiredAppUpdate;
    if (requiredUpdate == null) return;

    try {
      if (Platform.isAndroid) {
        final packageInfo = _packageInfo ??= await PackageInfo.fromPlatform();
        final marketUri = Uri.parse(
          'market://details?id=${packageInfo.packageName}',
        );
        if (await _tryLaunchExternalUri(marketUri)) return;
      }

      final storeUri = Uri.tryParse(requiredUpdate.storeUrl);
      if (storeUri == null) {
        throw Exception('Invalid store URL: ${requiredUpdate.storeUrl}');
      }

      final launched = await launchUrl(
        storeUri,
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        throw Exception('Unable to launch store URL: $storeUri');
      }
    } catch (e, stack) {
      debugPrint('App store launch failed: $e');
      _showSnackBar('스토어를 열 수 없습니다', isError: true);
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          stack,
          reason: 'App store launch failed',
        ),
      );
    }
  }

  Future<void> _initWebView() async {
    if (_isInitializingWebView || _controller != null) return;
    _isInitializingWebView = true;

    try {
      final requiredUpdate = await _fetchRequiredAppUpdate();
      if (!mounted) return;

      if (requiredUpdate != null) {
        setState(() {
          _requiredAppUpdate = requiredUpdate;
        });
        return;
      }

      setState(() {
        _requiredAppUpdate = null;
      });

      final controller =
          WebViewController(
              onPermissionRequest: (request) =>
                  unawaited(_handleWebViewPermissionRequest(request)),
            )
            ..setJavaScriptMode(JavaScriptMode.unrestricted)
            ..setBackgroundColor(const Color(0xFFF9F8F6));

      // 기본 UA를 유지하면서 gijilai_app 식별자 추가 (navigator.language 등 보존)
      final defaultUA = await controller.getUserAgent() ?? '';
      await controller.setUserAgent('$defaultUA gijilai_app');
      await controller.setOnJavaScriptAlertDialog(_showJavaScriptAlertDialog);
      await controller.setOnJavaScriptConfirmDialog(
        _showJavaScriptConfirmDialog,
      );
      await controller.setOnJavaScriptTextInputDialog(
        _showJavaScriptTextInputDialog,
      );

      controller
        ..setNavigationDelegate(
          NavigationDelegate(
            onNavigationRequest: _handleNavigationRequest,
            onPageStarted: _handlePageStarted,
            onProgress: _handleLoadProgress,
            onPageFinished: _handlePageFinished,
            onWebResourceError: (WebResourceError error) {
              debugPrint('WebView error: ${error.description}');
              if (mounted) {
                setState(() {
                  _isWebPageLoading = false;
                  _webPageLoadProgress = 0;
                });
              }
              unawaited(
                FirebaseCrashlytics.instance.recordError(
                  Exception('WebView error: ${error.description}'),
                  StackTrace.current,
                  reason:
                      'WebView failed to load ${error.url ?? MainWebView.targetUrl}',
                ),
              );
            },
          ),
        )
        ..addJavaScriptChannel(
          'PaymentBridge',
          onMessageReceived: _onPaymentMessage,
        )
        ..addJavaScriptChannel(
          'ReminderBridge',
          onMessageReceived: _onReminderMessage,
        )
        ..addJavaScriptChannel(
          'HapticBridge',
          onMessageReceived: _onHapticMessage,
        )
        ..addJavaScriptChannel(
          'VoiceInputBridge',
          onMessageReceived: _onVoiceInputMessage,
        )
        ..addJavaScriptChannel(
          'RouteBridge',
          onMessageReceived: _onRouteMessage,
        )
        ..addJavaScriptChannel('AuthBridge', onMessageReceived: _onAuthMessage)
        ..addJavaScriptChannel(
          'KakaoShareBridge',
          onMessageReceived: _onKakaoShareMessage,
        )
        ..addJavaScriptChannel(
          'ShareBridge',
          onMessageReceived: _onShareMessage,
        );

      await _restoreSessionBeforeFirstLoad();
      if (!mounted) return;
      unawaited(controller.loadRequest(Uri.parse(MainWebView.targetUrl)));

      setState(() {
        _controller = controller;
      });
      await _consumePendingAuthCallback();
      await _consumePendingAppOpenUri();
    } finally {
      _isInitializingWebView = false;
    }
  }

  // 옮겨 온 복원 키가 있으면 최대 6초 동안 새 세션을 받아온다. 실패해도 평소처럼 로드한다.
  Future<void> _restoreSessionBeforeFirstLoad() async {
    final service = _restoreService;
    if (service == null || _pendingAuthCallbackUri != null) return;
    try {
      final targetUri = Uri.parse(MainWebView.targetUrl);
      if (targetUri.scheme != 'https') return;
      await service.bridge.allowHost(targetUri.host);
      final cookies = await service.bridge.getCookies(
        targetUri.replace(path: '/', query: null).toString(),
      );
      await service.tryRestoreOnStart(existingCookies: cookies);
    } catch (e) {
      debugPrint('[restore] start failed');
    }
  }

  // 웹이 보낸 SESSION_ACTIVE / SESSION_ENDED. 앱 도메인 페이지에서 온 것만 받는다.
  Future<void> _handleSessionBridgeMessage(String type, Object? userId) async {
    final service = _restoreService;
    final controller = _controller;
    if (service == null || controller == null) return;
    final current = Uri.tryParse(await controller.currentUrl() ?? '');
    if (current == null ||
        current.scheme != 'https' ||
        current.host != Uri.parse(MainWebView.targetUrl).host) {
      return;
    }
    if (type == 'SESSION_ACTIVE' && userId is String) {
      await service.onSessionActive(userId);
    } else if (type == 'SESSION_ENDED') {
      await service.onSessionEnded();
    }
  }

  Future<void> _handleWebViewPermissionRequest(
    WebViewPermissionRequest request,
  ) async {
    try {
      final isMicrophoneOnly =
          request.types.length == 1 &&
          request.types.contains(WebViewPermissionResourceType.microphone);

      if (!isMicrophoneOnly) {
        await request.deny();
        return;
      }

      final isGranted = await _requestMicrophonePermission();
      if (!isGranted) {
        await request.deny();
        return;
      }

      await request.grant();
    } catch (e, stack) {
      debugPrint('WebView permission request error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          stack,
          reason: 'WebView permission request error',
        ),
      );
      try {
        await request.deny();
      } catch (_) {
        // The platform permission request may already be completed.
      }
    }
  }

  Future<bool> _requestMicrophonePermission() async {
    if (!Platform.isAndroid) return true;

    try {
      return await _permissionsChannel.invokeMethod<bool>(
            'requestMicrophone',
          ) ??
          false;
    } on PlatformException catch (e, stack) {
      debugPrint('Microphone permission request error: ${e.message}');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          stack,
          reason: 'Microphone permission request error',
        ),
      );
      return false;
    }
  }

  void _onVoiceInputMessage(JavaScriptMessage message) {
    try {
      final data = jsonDecode(message.message) as Map<String, dynamic>;
      if (data['type'] != 'VOICE_INPUT_REQUEST') return;

      unawaited(
        _startNativeVoiceInput(
          requestId: data['requestId']?.toString(),
          languageTag: data['languageTag']?.toString(),
        ),
      );
    } catch (e, stack) {
      debugPrint('VoiceInputBridge parse error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          stack,
          reason: 'VoiceInputBridge parse error',
        ),
      );
    }
  }

  Future<void> _startNativeVoiceInput({
    required String? requestId,
    required String? languageTag,
  }) async {
    if (!Platform.isAndroid) {
      await _dispatchNativeVoiceInputResult(
        requestId: requestId,
        status: 'error',
        code: 'service-not-allowed',
      );
      return;
    }

    if (_nativeVoiceInputInProgress) {
      await _dispatchNativeVoiceInputResult(
        requestId: requestId,
        status: 'error',
        code: 'aborted',
      );
      return;
    }

    _nativeVoiceInputInProgress = true;
    try {
      final isGranted = await _requestMicrophonePermission();
      if (!isGranted) {
        await _dispatchNativeVoiceInputResult(
          requestId: requestId,
          status: 'error',
          code: 'not-allowed',
        );
        return;
      }

      final result = await _permissionsChannel.invokeMapMethod<String, dynamic>(
        'startVoiceInput',
        {'languageTag': languageTag ?? 'ko-KR'},
      );
      final status = result?['status']?.toString() ?? 'error';
      final transcript = result?['transcript']?.toString() ?? '';

      if (status == 'ok' && transcript.trim().isNotEmpty) {
        await _dispatchNativeVoiceInputResult(
          requestId: requestId,
          status: 'ok',
          transcript: transcript,
        );
        return;
      }

      await _dispatchNativeVoiceInputResult(
        requestId: requestId,
        status: status == 'cancelled' ? 'cancelled' : 'error',
        code: status == 'cancelled' ? null : 'no-speech',
      );
    } on PlatformException catch (e, stack) {
      debugPrint('Native voice input error: ${e.code} ${e.message}');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          stack,
          reason: 'Native voice input error',
        ),
      );
      await _dispatchNativeVoiceInputResult(
        requestId: requestId,
        status: 'error',
        code: _voiceInputErrorCodeForPlatformException(e),
      );
    } catch (e, stack) {
      debugPrint('Native voice input error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          stack,
          reason: 'Native voice input error',
        ),
      );
      await _dispatchNativeVoiceInputResult(
        requestId: requestId,
        status: 'error',
        code: 'unknown',
      );
    } finally {
      _nativeVoiceInputInProgress = false;
    }
  }

  String _voiceInputErrorCodeForPlatformException(PlatformException e) {
    switch (e.code) {
      case 'microphone_permission_denied':
        return 'not-allowed';
      case 'speech_recognizer_unavailable':
        return 'service-not-allowed';
      case 'voice_input_in_progress':
        return 'aborted';
      default:
        return 'unknown';
    }
  }

  Future<void> _dispatchNativeVoiceInputResult({
    required String? requestId,
    required String status,
    String? transcript,
    String? code,
  }) async {
    final controller = _controller;
    if (controller == null) return;

    final payload = jsonEncode({
      'requestId': requestId,
      'status': status,
      if (transcript != null) 'transcript': transcript,
      if (code != null) 'code': code,
    });

    await controller.runJavaScript('''
      window.dispatchEvent(new CustomEvent('gijilai:nativeVoiceInputResult', {
        detail: $payload
      }));
    ''');
  }

  Future<void> _showJavaScriptAlertDialog(
    JavaScriptAlertDialogRequest request,
  ) async {
    if (!mounted) return;
    await _showAppAlertDialog(message: request.message);
  }

  Future<bool> _showJavaScriptConfirmDialog(
    JavaScriptConfirmDialogRequest request,
  ) async {
    if (!mounted) return false;
    return await _showAppConfirmDialog(message: request.message);
  }

  Future<String> _showJavaScriptTextInputDialog(
    JavaScriptTextInputDialogRequest request,
  ) async {
    if (!mounted) return request.defaultText ?? '';
    return await _showAppTextInputDialog(
      message: request.message,
      defaultText: request.defaultText,
    );
  }

  Future<void> _showAppAlertDialog({required String message}) async {
    await _withWebInputBlocked(
      () => showDialog<void>(
        context: context,
        barrierColor: Colors.black.withValues(alpha: 0.42),
        barrierDismissible: false,
        builder: (dialogContext) => _AppWebDialog(
          message: message,
          actions: [
            _AppDialogButton(
              label: '확인',
              isPrimary: true,
              onPressed: () => Navigator.of(dialogContext).pop(),
            ),
          ],
        ),
      ),
    );
  }

  Future<bool> _showAppConfirmDialog({required String message}) async {
    final result = await _withWebInputBlocked(
      () => showDialog<bool>(
        context: context,
        barrierColor: Colors.black.withValues(alpha: 0.42),
        barrierDismissible: false,
        builder: (dialogContext) => _AppWebDialog(
          message: message,
          actions: [
            _AppDialogButton(
              label: '취소',
              onPressed: () => Navigator.of(dialogContext).pop(false),
            ),
            _AppDialogButton(
              label: '확인',
              isPrimary: true,
              onPressed: () => Navigator.of(dialogContext).pop(true),
            ),
          ],
        ),
      ),
    );
    return result ?? false;
  }

  Future<String> _showAppTextInputDialog({
    required String message,
    required String? defaultText,
  }) async {
    final inputController = TextEditingController(text: defaultText ?? '');
    try {
      final result = await _withWebInputBlocked(
        () => showDialog<String>(
          context: context,
          barrierColor: Colors.black.withValues(alpha: 0.42),
          barrierDismissible: false,
          builder: (dialogContext) => _AppWebDialog(
            message: message,
            content: TextField(
              controller: inputController,
              autofocus: true,
              minLines: 1,
              maxLines: 3,
              decoration: InputDecoration(
                filled: true,
                fillColor: const Color(0xFFF5F3EF),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: const BorderSide(color: Color(0xFFE1DDD2)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: const BorderSide(color: Color(0xFFE1DDD2)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: const BorderSide(
                    color: Color(0xFF2F4F3E),
                    width: 1.4,
                  ),
                ),
              ),
            ),
            actions: [
              _AppDialogButton(
                label: '취소',
                onPressed: () => Navigator.of(dialogContext).pop(''),
              ),
              _AppDialogButton(
                label: '확인',
                isPrimary: true,
                onPressed: () =>
                    Navigator.of(dialogContext).pop(inputController.text),
              ),
            ],
          ),
        ),
      );
      return result ?? '';
    } finally {
      inputController.dispose();
    }
  }

  Future<T?> _withWebInputBlocked<T>(Future<T?> Function() action) async {
    if (mounted) {
      setState(() {
        _isNativeDialogVisible = true;
      });
    }

    try {
      return await action();
    } finally {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      if (mounted) {
        setState(() {
          _isNativeDialogVisible = false;
        });
      }
    }
  }

  NavigationDecision _handleNavigationRequest(NavigationRequest request) {
    final uri = Uri.tryParse(request.url);
    if (uri == null) return NavigationDecision.navigate;

    if (_isAuthCallbackUri(uri)) {
      _handleIncomingAppUri(uri);
      return NavigationDecision.prevent;
    }

    if (_isAppOpenUri(uri)) {
      _handleIncomingAppUri(uri);
      return NavigationDecision.prevent;
    }

    if (_shouldOpenExternally(uri)) {
      if ((Platform.isIOS || Platform.isAndroid) &&
          _isOAuthNavigationUri(uri)) {
        unawaited(_launchAuthUrlFromBridge(uri));
        return NavigationDecision.prevent;
      }

      unawaited(_launchExternalUrl(uri));
      return NavigationDecision.prevent;
    }

    return NavigationDecision.navigate;
  }

  bool _isLoginPath(String? rawPath) {
    if (rawPath == null || rawPath.isEmpty) return false;
    final pathUri = Uri.tryParse(rawPath);
    final path = (pathUri?.path ?? rawPath).replaceFirst(RegExp(r'/+$'), '');
    return path == '/login' || path.endsWith('/login');
  }

  bool _isNativeLoginRoute(Uri? uri, {String? routePath}) {
    if (!_nativeCapabilities.supportsScreen('login')) return false;

    final hasLoginPath = _isLoginPath(routePath) || _isLoginPath(uri?.path);
    if (!hasLoginPath) return false;

    if (uri == null || uri.host.isEmpty) return true;
    return uri.host == Uri.parse(MainWebView.targetUrl).host;
  }

  void _handlePageStarted(String url) {
    if (!mounted) return;

    final uri = Uri.tryParse(url);
    final isNativeLoginRoute = _isNativeLoginRoute(uri);
    _rememberLoginRedirect(uri);
    setState(() {
      _isWebPageLoading = true;
      _webPageLoadProgress = 0;
      if (isNativeLoginRoute) {
        _postNativeAuthNavigationInProgress = false;
        _isCompletingNativeAuth = false;
        _showNativeLogin = true;
      } else if (_postNativeAuthNavigationInProgress) {
        _showNativeLogin = true;
        _isWebEmailLoginVisible = false;
        _isCompletingNativeAuth = true;
      } else {
        _showNativeLogin = false;
        _isWebEmailLoginVisible = false;
        _isCompletingNativeAuth = false;
      }
    });
    if (isNativeLoginRoute) {
      unawaited(_refreshNativeLoginAvailability());
    }
  }

  void _syncNativeLoginRouteState({String? url, String? routePath}) {
    if (!mounted) return;
    if (_postNativeAuthNavigationInProgress) return;

    final uri = url == null || url.isEmpty ? null : Uri.tryParse(url);
    final isNativeLoginRoute = _isNativeLoginRoute(uri, routePath: routePath);
    _rememberLoginRedirect(uri, routePath: routePath);
    setState(() {
      if (isNativeLoginRoute) {
        _postNativeAuthNavigationInProgress = false;
        _isCompletingNativeAuth = false;
        _showNativeLogin = true;
      } else {
        _showNativeLogin = false;
        _isWebEmailLoginVisible = false;
        _isCompletingNativeAuth = false;
      }
    });
    if (isNativeLoginRoute) {
      unawaited(_refreshNativeLoginAvailability());
    }
  }

  void _handleLoadProgress(int progress) {
    if (!mounted) return;

    final nextProgress = progress.clamp(0, 100).toInt();
    final nextIsLoading = nextProgress < 100;
    if (_isWebPageLoading == nextIsLoading &&
        _webPageLoadProgress == nextProgress) {
      return;
    }

    setState(() {
      _isWebPageLoading = nextIsLoading;
      _webPageLoadProgress = nextProgress;
    });
  }

  void _handlePageFinished(String url) {
    unawaited(_syncWebAppContext());
    unawaited(_pushFcmTokenToWeb());

    final uri = Uri.tryParse(url);
    final isNativeLoginRoute = _isNativeLoginRoute(uri);
    _rememberLoginRedirect(uri);

    if (mounted) {
      setState(() {
        _isWebPageLoading = false;
        _webPageLoadProgress = 100;
        if (isNativeLoginRoute) {
          _postNativeAuthNavigationInProgress = false;
          _isCompletingNativeAuth = false;
          _showNativeLogin = true;
          _authInProgress = false;
        } else {
          _postNativeAuthNavigationInProgress = false;
          _isCompletingNativeAuth = false;
          _showNativeLogin = false;
          _isWebEmailLoginVisible = false;
          _authInProgress = false;
        }
        _hasRenderedFirstPage = true;
      });
    }
    if (isNativeLoginRoute) {
      unawaited(_refreshNativeLoginAvailability());
    }
    if (_pendingIapDeliveries.isNotEmpty) {
      final shouldRetryPendingIap = !isNativeLoginRoute;
      if (shouldRetryPendingIap) {
        _iapDeliveryWaitingForAuth = false;
      }
      unawaited(_processPendingIapDeliveries(force: shouldRetryPendingIap));
    }
  }

  void _showEmailLoginWebView() {
    setState(() {
      _showNativeLogin = true;
      _isWebEmailLoginVisible = true;
      _isCompletingNativeAuth = false;
      _lastBackPressedAt = null;
    });
  }

  void _showNativeLoginOptions() {
    setState(() {
      _showNativeLogin = true;
      _isWebEmailLoginVisible = false;
      _isCompletingNativeAuth = false;
      _lastBackPressedAt = null;
    });
    unawaited(_refreshNativeLoginAvailability());
  }

  Future<void> _openNativeLoginInfoPage(String path) async {
    final controller = _controller;
    if (controller == null) return;

    unawaited(HapticFeedback.lightImpact());
    setState(() {
      _showNativeLogin = false;
      _isWebEmailLoginVisible = false;
      _isCompletingNativeAuth = false;
      _isWebPageLoading = true;
      _lastBackPressedAt = null;
    });
    await controller.loadRequest(_webUriForInternalPath(path));
  }

  void _rememberLoginRedirect(Uri? uri, {String? routePath}) {
    if (!_isNativeLoginRoute(uri, routePath: routePath)) return;
    final routePathUri = routePath == null ? null : Uri.tryParse(routePath);
    final safeRedirect = _safeInternalPath(
      uri?.queryParameters['redirect'] ??
          routePathUri?.queryParameters['redirect'],
    );
    if (safeRedirect != null) {
      _pendingLoginRedirectPath = safeRedirect;
    }
  }

  Future<void> _syncWebAppContext() async {
    final controller = _controller;
    if (controller == null || !mounted) return;

    final padding = MediaQuery.viewPaddingOf(context);
    final topInset = padding.top.toStringAsFixed(1);
    final bottomInset = padding.bottom.toStringAsFixed(1);
    final platform = Platform.isIOS
        ? 'ios'
        : Platform.isAndroid
        ? 'android'
        : 'other';
    final packageInfo = _packageInfo ??= await PackageInfo.fromPlatform();
    final nativeAppInfoJs = jsonEncode({
      'platform': platform,
      'version': packageInfo.version,
      'buildNumber': packageInfo.buildNumber,
      'packageName': packageInfo.packageName,
      'appName': packageInfo.appName,
    });

    final nativeCapabilitiesJs = _nativeCapabilities.toJavaScriptObjectLiteral(
      harmonyReportPurchase: _harmonyReportProductAvailable,
    );

    await controller.runJavaScript('''
      (function() {
        const root = document.documentElement;
        if (!root) return;
        root.dataset.nativePlatform = '$platform';
        root.dataset.nativeAppVersion = '${packageInfo.version}';
        root.dataset.nativeAppBuildNumber = '${packageInfo.buildNumber}';
        root.style.setProperty('--native-safe-area-top', '${topInset}px');
        root.style.setProperty('--native-safe-area-bottom', '${bottomInset}px');
        window.__nativeCapabilities = $nativeCapabilitiesJs;
        window.__nativeAppInfo = $nativeAppInfoJs;
        window.dispatchEvent(new CustomEvent('gijilai:nativeContextReady', {
          detail: {
            capabilities: window.__nativeCapabilities,
            appInfo: window.__nativeAppInfo
          }
        }));

        if (!window.__nativeRouteBridgeInstalled) {
          const notifyNativeRoute = () => {
            try {
              RouteBridge.postMessage(JSON.stringify({
                type: 'ROUTE_CHANGED',
                url: window.location.href,
                path: window.location.pathname
              }));
            } catch (_) {}
          };

          ['pushState', 'replaceState'].forEach((methodName) => {
            const original = window.history[methodName];
            if (typeof original !== 'function') return;
            window.history[methodName] = function(...args) {
              const result = original.apply(this, args);
              window.setTimeout(notifyNativeRoute, 0);
              return result;
            };
          });

          window.addEventListener('popstate', () => window.setTimeout(notifyNativeRoute, 0));
          window.addEventListener('hashchange', () => window.setTimeout(notifyNativeRoute, 0));
          window.__notifyNativeRoute = notifyNativeRoute;
          window.__nativeRouteBridgeInstalled = true;
        }

        if (window.__notifyNativeRoute) {
          window.__notifyNativeRoute();
        }

        if (!window.__nativeDialogTapGuard) {
          const guard = {
            activeUntil: 0,
            block(ms) {
              this.activeUntil = Math.max(this.activeUntil, Date.now() + ms);
            },
            isActive() {
              return Date.now() <= this.activeUntil;
            }
          };
          window.__nativeDialogTapGuard = guard;

          ['pointerdown', 'pointerup', 'touchstart', 'touchend', 'click'].forEach((eventName) => {
            document.addEventListener(eventName, (event) => {
              if (!guard.isActive()) return;
              event.preventDefault();
              event.stopImmediatePropagation();
            }, true);
          });

          ['alert', 'confirm', 'prompt'].forEach((name) => {
            const original = window[name];
            if (typeof original !== 'function' || original.__nativeGuardWrapped) return;
            const wrapped = function(...args) {
              guard.block(2500);
              try {
                return original.apply(this, args);
              } finally {
                guard.block(900);
              }
            };
            wrapped.__nativeGuardWrapped = true;
            window[name] = wrapped;
          });
        }
      })();
    ''');

    await _applyAppLoginWebOverrides();
  }

  Future<void> _applyAppLoginWebOverrides() async {
    final controller = _controller;
    if (controller == null) return;

    await controller.runJavaScript(r'''
      (function() {
        const socialLabels = [
          '카카오로 계속하기',
          'Apple로 계속하기',
          '구글로 계속하기',
          'Continue with Kakao',
          'Continue with Apple',
          'Continue with Google',
          'Log in with Kakao',
          'Log in with Apple',
          'Log in with Google'
        ];
        const emailLabels = [
          '이메일로 로그인/회원가입',
          'Log in / sign up with email'
        ];

        function normalizeText(node) {
          return (node && node.textContent ? node.textContent : '')
            .replace(/\s+/g, ' ')
            .trim();
        }

        function hideElement(element) {
          if (!element) return;
          element.style.setProperty('display', 'none', 'important');
          element.setAttribute('aria-hidden', 'true');
          element.setAttribute('data-native-hidden-auth', 'true');
        }

        function applyLoginOverrides() {
          const path = window.location && window.location.pathname
            ? window.location.pathname.replace(/\/+$/, '')
            : '';
          if (path !== '/login' && !path.endsWith('/login')) return;

          const buttons = Array.from(document.querySelectorAll('button'));
          for (const button of buttons) {
            const text = normalizeText(button);
            if (socialLabels.some((label) => text.includes(label))) {
              hideElement(button.parentElement || button);
            }
          }

          const emailInput = document.querySelector('input[type="email"]');
          if (!emailInput) {
            const emailToggle = buttons.find((button) => {
              const text = normalizeText(button);
              return emailLabels.some((label) => text.includes(label));
            });
            if (emailToggle && !emailToggle.dataset.nativeEmailOpened) {
              emailToggle.dataset.nativeEmailOpened = 'true';
              emailToggle.click();
            }
          }
        }

        applyLoginOverrides();

        if (!window.__nativeLoginOverrideObserver) {
          const observer = new MutationObserver(applyLoginOverrides);
          observer.observe(document.documentElement, {
            childList: true,
            subtree: true
          });
          window.__nativeLoginOverrideObserver = observer;
        }
      })();
    ''');
  }

  bool _shouldOpenExternally(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'http' || scheme == 'https') {
      return _isOAuthNavigationUri(uri);
    }
    if (scheme == 'about') {
      return false;
    }
    return true;
  }

  bool _isOAuthNavigationUri(Uri uri) {
    final host = uri.host.toLowerCase();
    final path = uri.path.toLowerCase();

    if (host == 'accounts.google.com' ||
        host == 'oauth2.googleapis.com' ||
        host.endsWith('.googleusercontent.com')) {
      return true;
    }

    if (host == 'kauth.kakao.com' ||
        host == 'accounts.kakao.com' ||
        host.endsWith('.kakao.com')) {
      return true;
    }

    if (host == 'appleid.apple.com') {
      return true;
    }

    return host.contains('supabase.co') &&
        path.startsWith('/auth/v1/authorize');
  }

  String? _authProviderFromValue(Object? rawProvider) {
    final provider = rawProvider?.toString().toLowerCase();
    if (provider == 'kakao' || provider == 'apple' || provider == 'google') {
      return provider;
    }
    return null;
  }

  String? _authProviderFromOAuthUri(Uri uri) {
    final queryProvider = _authProviderFromValue(
      uri.queryParameters['provider'],
    );
    if (queryProvider != null) return queryProvider;

    final host = uri.host.toLowerCase();
    if (host == 'accounts.google.com' ||
        host == 'oauth2.googleapis.com' ||
        host.endsWith('.googleusercontent.com')) {
      return 'google';
    }
    if (host == 'appleid.apple.com') return 'apple';
    if (host == 'kauth.kakao.com' ||
        host == 'accounts.kakao.com' ||
        host.endsWith('.kakao.com')) {
      return 'kakao';
    }
    return null;
  }

  bool _canUseMobileOAuthBrowser(Uri uri) {
    final provider = _authProviderFromOAuthUri(uri);
    return provider != null && _usesAndroidOAuthBrowserAuth(provider);
  }

  bool _usesAndroidOAuthBrowserAuth(String provider) {
    return Platform.isAndroid && provider == 'apple';
  }

  bool _isAuthCallbackUri(Uri uri) {
    return uri.scheme == 'gijilai' &&
        uri.host == 'auth' &&
        uri.path.startsWith('/callback');
  }

  bool _isAppOpenUri(Uri uri) {
    return uri.scheme == 'gijilai' && uri.host == 'open';
  }

  bool _isKakaoLinkOpenUri(Uri uri) {
    return uri.scheme == 'kakao8d63a45bb147379940cda43c72e841d6' &&
        uri.host == 'kakaolink';
  }

  Future<void> _handleIncomingAppUri(Uri uri) async {
    if (_isAuthCallbackUri(uri)) {
      _pendingAuthCallbackUri = uri;
      // 수동 로그인이 우선이다. 진행 중인 복원 결과는 버린다.
      _restoreService?.noteManualAuthChange();
      await _consumePendingAuthCallback();
      return;
    }

    if (_isAppOpenUri(uri) || _isKakaoLinkOpenUri(uri)) {
      _pendingAppOpenUri = uri;
      await _consumePendingAppOpenUri();
    }
  }

  Future<void> _consumePendingAuthCallback() async {
    final uri = _pendingAuthCallbackUri;
    final controller = _controller;
    if (uri == null || controller == null) return;

    _pendingAuthCallbackUri = null;
    _externalAuthInProgress = false;
    final targetUri = Uri.parse(MainWebView.targetUrl);
    final webCallback = targetUri.replace(
      path: '/auth/callback',
      queryParameters: uri.queryParameters,
      fragment: null,
    );
    if (mounted) {
      setState(() {
        _postNativeAuthNavigationInProgress = true;
        _showNativeLogin = true;
        _isWebEmailLoginVisible = false;
        _isCompletingNativeAuth = true;
        _isWebPageLoading = true;
        _webPageLoadProgress = 0;
      });
    }
    await controller.loadRequest(webCallback);
  }

  Future<void> _consumePendingAppOpenUri() async {
    final uri = _pendingAppOpenUri;
    final controller = _controller;
    if (uri == null || controller == null) return;

    _pendingAppOpenUri = null;
    final targetUri = Uri.parse(MainWebView.targetUrl);
    final rawPath = uri.queryParameters['path'] ?? '/';
    final pathUri = Uri.tryParse(rawPath);
    final safePath =
        pathUri != null &&
            pathUri.path.startsWith('/') &&
            !pathUri.path.startsWith('//')
        ? pathUri.path
        : '/';
    final webUri = targetUri.replace(
      path: safePath,
      queryParameters: pathUri != null && pathUri.queryParameters.isNotEmpty
          ? pathUri.queryParameters
          : null,
      fragment: null,
    );
    final isNativeLoginRoute = _isNativeLoginRoute(webUri);

    if (isNativeLoginRoute) {
      _rememberLoginRedirect(webUri);
      unawaited(_refreshNativeLoginAvailability());
    }
    if (mounted) {
      setState(() {
        _showNativeLogin = isNativeLoginRoute;
        _isWebEmailLoginVisible = false;
        _isCompletingNativeAuth = false;
        _isWebPageLoading = true;
        _webPageLoadProgress = 0;
      });
    }
    await controller.loadRequest(webUri);
  }

  String? _safeInternalPath(String? rawPath) {
    if (rawPath == null || rawPath.isEmpty) return null;
    final pathUri = Uri.tryParse(rawPath);
    if (pathUri == null ||
        !pathUri.path.startsWith('/') ||
        pathUri.path.startsWith('//')) {
      return null;
    }
    return pathUri.hasQuery ? '${pathUri.path}?${pathUri.query}' : pathUri.path;
  }

  Uri _webUriForInternalPath(String rawPath) {
    final targetUri = Uri.parse(MainWebView.targetUrl);
    final safePath = _safeInternalPath(rawPath) ?? '/';
    final pathUri = Uri.parse(safePath);
    return targetUri.replace(
      path: pathUri.path,
      queryParameters: pathUri.queryParameters.isNotEmpty
          ? pathUri.queryParameters
          : null,
      fragment: null,
    );
  }

  Uri _postLoginUri() {
    final redirectPath = _pendingLoginRedirectPath;
    _pendingLoginRedirectPath = null;
    return _webUriForInternalPath(redirectPath ?? '/');
  }

  Future<void> _loadPostNativeAuthUri(WebViewController controller) async {
    final uri = _postLoginUri();
    if (mounted) {
      setState(() {
        _postNativeAuthNavigationInProgress = true;
        _showNativeLogin = true;
        _isWebEmailLoginVisible = false;
        _isCompletingNativeAuth = true;
        _isWebPageLoading = true;
        _webPageLoadProgress = 0;
        _lastBackPressedAt = null;
      });
    }
    await controller.loadRequest(uri);
  }

  Future<WebViewController> _waitForWebAuthDocument() async {
    final controller = _controller;
    if (controller == null) {
      throw Exception('WebView is not ready');
    }

    for (var i = 0; i < 30; i += 1) {
      try {
        final raw = await controller.runJavaScriptReturningResult(
          'document.readyState || ""',
        );
        final readyState = raw.toString().replaceAll('"', '');
        if (readyState == 'interactive' || readyState == 'complete') {
          return controller;
        }
      } catch (_) {
        // The document may still be swapping during navigation.
      }

      await Future<void>.delayed(const Duration(milliseconds: 150));
    }

    throw Exception('Web login page is not ready');
  }

  void _onAuthMessage(JavaScriptMessage message) {
    try {
      final data = jsonDecode(message.message);
      if (data is Map &&
          (data['type'] == 'SESSION_ACTIVE' ||
              data['type'] == 'SESSION_ENDED')) {
        unawaited(
          _handleSessionBridgeMessage(
            data['type'] as String,
            data['userId'],
          ).catchError((Object _) {}),
        );
        return;
      }
      if (data['type'] == 'OAUTH_URL' && data['url'] is String) {
        final uri = Uri.parse(data['url'] as String);
        if (Platform.isIOS || Platform.isAndroid) {
          unawaited(_launchAuthUrlFromBridge(uri));
          return;
        }

        _externalAuthInProgress = true;
        unawaited(_launchAuthUrlFromBridge(uri));
      }
    } catch (e) {
      debugPrint('AuthBridge parse error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'AuthBridge parse error',
        ),
      );
    }
  }

  void _onRouteMessage(JavaScriptMessage message) {
    try {
      final data = jsonDecode(message.message);
      if (data is! Map<String, dynamic>) {
        _syncNativeLoginRouteState(url: message.message);
        return;
      }

      final url = data['url']?.toString();
      final routePath = data['path']?.toString();
      if ((url == null || url.isEmpty) &&
          (routePath == null || routePath.isEmpty)) {
        return;
      }

      _syncNativeLoginRouteState(url: url, routePath: routePath);
    } catch (e) {
      _syncNativeLoginRouteState(url: message.message);
    }
  }

  Future<void> _launchAuthUrlFromBridge(Uri uri) async {
    if ((Platform.isIOS || Platform.isAndroid) && _isOAuthNavigationUri(uri)) {
      final provider = _authProviderFromOAuthUri(uri);
      if (provider == null) {
        await _finishNativeAuthFailure('앱 안에서 지원되는 로그인 수단을 이용해주세요');
        return;
      }
      if (_canUseMobileOAuthBrowser(uri)) {
        _externalAuthInProgress = true;
        final launched = await _launchExternalUrl(uri);
        if (!launched) {
          await _finishCancelledAuthHandoff(showMessage: true);
        }
        return;
      }
      await _startNativeLoginForProvider(provider);
      return;
    }

    final launched = await _launchExternalUrl(uri);
    if (!launched) {
      await _finishCancelledAuthHandoff(showMessage: true);
    }
  }

  _AndroidIntentUri _parseAndroidIntentUri(Uri uri) {
    final rawUri = uri.toString();
    const intentPrefix = 'intent://';
    const intentMarker = '#Intent;';
    final markerIndex = rawUri.indexOf(intentMarker);

    if (!rawUri.startsWith(intentPrefix) || markerIndex < 0) {
      return const _AndroidIntentUri(
        launchUri: null,
        browserFallbackUri: null,
        packageName: null,
      );
    }

    final dataPart = rawUri.substring(intentPrefix.length, markerIndex);
    final intentPart = rawUri.substring(markerIndex + intentMarker.length);
    String? scheme;
    String? browserFallbackUrl;
    String? packageName;

    for (final entry in intentPart.split(';')) {
      final separatorIndex = entry.indexOf('=');
      if (separatorIndex <= 0) continue;

      final key = entry.substring(0, separatorIndex);
      final value = entry.substring(separatorIndex + 1);
      if (key == 'scheme') {
        scheme = value;
      } else if (key == 'S.browser_fallback_url') {
        browserFallbackUrl = value;
      } else if (key == 'package') {
        packageName = value;
      }
    }

    final launchUri = scheme == null || scheme.isEmpty
        ? null
        : Uri.tryParse('$scheme://$dataPart');
    final browserFallbackUri =
        browserFallbackUrl == null || browserFallbackUrl.isEmpty
        ? null
        : Uri.tryParse(Uri.decodeComponent(browserFallbackUrl));

    return _AndroidIntentUri(
      launchUri: launchUri,
      browserFallbackUri: browserFallbackUri,
      packageName: packageName,
    );
  }

  Future<bool> _tryLaunchExternalUri(Uri uri) async {
    try {
      final isWebUri = uri.scheme == 'http' || uri.scheme == 'https';
      final browserMode = isWebUri
          ? LaunchMode.inAppBrowserView
          : LaunchMode.externalApplication;
      var launched = await launchUrl(uri, mode: browserMode);
      if (!launched &&
          isWebUri &&
          !Platform.isIOS &&
          browserMode != LaunchMode.externalApplication) {
        launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
      return launched;
    } catch (e) {
      debugPrint('External URL candidate launch failed: $e');
      return false;
    }
  }

  Future<bool> _launchAndroidIntentUri(Uri uri) async {
    final intentUri = _parseAndroidIntentUri(uri);

    final launchUri = intentUri.launchUri;
    if (launchUri != null && await _tryLaunchExternalUri(launchUri)) {
      return true;
    }

    final browserFallbackUri = intentUri.browserFallbackUri;
    if (browserFallbackUri != null &&
        await _tryLaunchExternalUri(browserFallbackUri)) {
      return true;
    }

    final packageName = intentUri.packageName;
    if (packageName != null && packageName.isNotEmpty) {
      final marketUri = Uri.parse('market://details?id=$packageName');
      if (await _tryLaunchExternalUri(marketUri)) return true;

      final playStoreUri = Uri.https('play.google.com', '/store/apps/details', {
        'id': packageName,
      });
      if (await _tryLaunchExternalUri(playStoreUri)) return true;
    }

    return false;
  }

  Future<bool> _launchExternalUrl(Uri uri) async {
    try {
      if ((Platform.isIOS || Platform.isAndroid) &&
          _isOAuthNavigationUri(uri) &&
          !_canUseMobileOAuthBrowser(uri)) {
        throw Exception('Mobile OAuth browser fallback is blocked: $uri');
      }

      final scheme = uri.scheme.toLowerCase();
      final launched = Platform.isAndroid && scheme == 'intent'
          ? await _launchAndroidIntentUri(uri)
          : await _tryLaunchExternalUri(uri);
      if (!launched) {
        throw Exception('Unable to launch external URL: $uri');
      }
      return true;
    } catch (e) {
      debugPrint('External URL launch error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'External URL launch error',
        ),
      );
      return false;
    }
  }

  Future<void> _startNativeOAuth(String provider) async {
    if ((Platform.isIOS || Platform.isAndroid) &&
        !_usesAndroidOAuthBrowserAuth(provider)) {
      await _finishNativeAuthFailure('앱 안에서 지원되는 로그인 수단을 이용해주세요');
      return;
    }

    if (_authInProgress) return;
    setState(() {
      _authInProgress = true;
    });

    if (await _startOAuthThroughWebAuth(provider, attempts: 8)) {
      _externalAuthInProgress = true;
      return;
    }

    debugPrint('Web OAuth handoff hook was not ready.');
    await _finishCancelledAuthHandoff(showMessage: true);
  }

  Future<void> _startNativeLoginForProvider(String provider) async {
    final normalizedProvider = _authProviderFromValue(provider);
    if (normalizedProvider == 'kakao') {
      await _startKakaoLogin();
      return;
    }
    if (normalizedProvider == 'apple') {
      await _startAppleNativeLogin();
      return;
    }
    if (normalizedProvider == 'google') {
      await _startGoogleLogin();
      return;
    }

    await _finishNativeAuthFailure('앱 안에서 지원되는 로그인 수단을 이용해주세요');
  }

  Future<bool> _startOAuthThroughWebAuth(
    String provider, {
    int attempts = 1,
  }) async {
    final controller = _controller;
    if (controller == null) return false;

    for (var attempt = 0; attempt < attempts; attempt += 1) {
      try {
        final raw = await controller.runJavaScriptReturningResult('''
          (() => {
            if (window.__startNativeOAuthProvider) {
              window.__startNativeOAuthProvider('${_escapeForJs(provider)}');
              return 'started';
            }
            return '';
          })();
        ''');
        final result = raw.toString().replaceAll('"', '');
        if (result == 'started') return true;
      } catch (e) {
        debugPrint('Web OAuth handoff unavailable: $e');
      }

      if (attempt < attempts - 1) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }

    return false;
  }

  Future<void> _startKakaoLogin() async {
    await _startKakaoNativeLogin();
  }

  Future<void> _startKakaoNativeLogin() async {
    if (_authInProgress) return;

    final isKakaoTalkAvailable = await isKakaoTalkInstalled();

    setState(() {
      _authInProgress = true;
    });
    _startNativeAuthWatchdog('kakao');

    try {
      final rawNonce = _generateNonce();
      final hashedNonce = sha256.convert(utf8.encode(rawNonce)).toString();
      OAuthToken token;
      if (isKakaoTalkAvailable) {
        try {
          token = await UserApi.instance.loginWithKakaoTalk(nonce: hashedNonce);
        } catch (e) {
          if (_isUserCancelledAuthError(e)) rethrow;
          if (Platform.isAndroid) {
            debugPrint(
              'KakaoTalk login failed on Android; web fallback is disabled: $e',
            );
            await _finishNativeAuthFailure(
              '카카오톡 로그인을 완료할 수 없습니다. 카카오톡에서 다시 시도해주세요',
            );
            return;
          }
          debugPrint('KakaoTalk login failed; using Kakao account login: $e');
          token = await UserApi.instance.loginWithKakaoAccount(
            nonce: hashedNonce,
          );
        }
      } else {
        if (Platform.isAndroid) {
          debugPrint(
            'KakaoTalk is not installed; Android fallback is disabled.',
          );
          await _finishNativeAuthFailure(
            '카카오톡 앱에서 로그인할 수 있어요. 카카오톡 설치 후 다시 시도해주세요',
          );
          return;
        }
        debugPrint('KakaoTalk is not installed; using Kakao account login.');
        token = await UserApi.instance.loginWithKakaoAccount(
          nonce: hashedNonce,
        );
      }

      if (token.idToken == null || token.idToken!.isEmpty) {
        debugPrint('Kakao token did not include an ID token.');
        await _finishNativeAuthFailure('카카오 로그인을 완료할 수 없습니다');
        return;
      }

      if (!_authInProgress) return;
      await _completeNativeSession(
        provider: 'kakao',
        idToken: token.idToken!,
        accessToken: token.accessToken,
        nonce: rawNonce,
      );
    } catch (e) {
      if (_isUserCancelledAuthError(e)) {
        await _finishCancelledAuthHandoff();
        return;
      }

      _clearNativeAuthWatchdog();
      debugPrint('Kakao native login error: $e');
      if (mounted) {
        setState(() {
          _authInProgress = false;
        });
      }
      await _notifyWebAuthLoadingDone();
      _showSnackBar('카카오 로그인을 완료할 수 없습니다. 잠시 후 다시 시도해주세요', isError: true);
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'Kakao native login error',
        ),
      );
    }
  }

  Future<void> _startAppleNativeLogin() async {
    if (_authInProgress) return;

    if (Platform.isAndroid) {
      await _startNativeOAuth('apple');
      return;
    }

    if (!Platform.isIOS) {
      await _finishNativeAuthFailure('이 기기에서는 Apple 로그인을 지원하지 않습니다');
      return;
    }

    setState(() {
      _authInProgress = true;
    });
    _startNativeAuthWatchdog('apple');

    try {
      final rawNonce = _generateNonce();
      final hashedNonce = sha256.convert(utf8.encode(rawNonce)).toString();

      final credential = await SignInWithApple.getAppleIDCredential(
        scopes: const [
          AppleIDAuthorizationScopes.email,
          AppleIDAuthorizationScopes.fullName,
        ],
        nonce: hashedNonce,
      );

      final identityToken = credential.identityToken;
      if (identityToken == null || identityToken.isEmpty) {
        debugPrint('Apple identity token missing.');
        if (Platform.isIOS) {
          await _finishNativeAuthFailure('Apple 로그인을 완료할 수 없습니다');
          return;
        }
        if (mounted) {
          setState(() {
            _authInProgress = false;
          });
        }
        _externalAuthInProgress = false;
        await _startNativeOAuth('apple');
        return;
      }

      if (!_authInProgress) return;
      await _completeNativeSession(
        provider: 'apple',
        idToken: identityToken,
        nonce: rawNonce,
      );
    } catch (e) {
      if (_isUserCancelledAuthError(e)) {
        await _finishCancelledAuthHandoff();
        return;
      }

      _clearNativeAuthWatchdog();
      debugPrint('Apple native login error: $e');
      if (mounted) {
        setState(() {
          _authInProgress = false;
        });
      }
      await _notifyWebAuthLoadingDone();
      _showSnackBar('Apple 로그인을 완료할 수 없습니다', isError: true);
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'Apple native login error',
        ),
      );
    }
  }

  Future<void> _startGoogleNativeLogin() async {
    if (_authInProgress) return;

    if (!_nativeCapabilities.supportsNativeAuthProvider('google')) {
      await _finishNativeAuthFailure('구글 로그인을 완료할 수 없습니다');
      return;
    }

    setState(() {
      _authInProgress = true;
    });
    _startNativeAuthWatchdog('google');

    try {
      if (Platform.isAndroid && _googleWebClientId.isEmpty) {
        debugPrint(
          'Google native login skipped: GOOGLE_WEB_CLIENT_ID is not configured.',
        );
        FirebaseCrashlytics.instance.log(
          'Google native login skipped: GOOGLE_WEB_CLIENT_ID is not configured.',
        );
        if (mounted) {
          setState(() {
            _authInProgress = false;
          });
        }
        _externalAuthInProgress = false;
        await _finishNativeAuthFailure('구글 로그인을 완료할 수 없습니다');
        return;
      }

      final googleSignIn = GoogleSignIn(
        scopes: const ['email', 'profile', 'openid'],
        clientId: Platform.isIOS && _googleIosClientId.isNotEmpty
            ? _googleIosClientId
            : null,
        serverClientId: _googleWebClientId.isEmpty ? null : _googleWebClientId,
      );

      final account = await googleSignIn.signIn();
      if (account == null) {
        await _finishCancelledAuthHandoff();
        return;
      }

      final authentication = await account.authentication;
      final idToken = authentication.idToken;
      if (idToken == null || idToken.isEmpty) {
        debugPrint('Google ID token missing.');
        try {
          await googleSignIn.signOut();
        } catch (_) {}
        if (Platform.isIOS || Platform.isAndroid) {
          await _finishNativeAuthFailure('구글 로그인을 완료할 수 없습니다');
          return;
        }
        if (mounted) {
          setState(() {
            _authInProgress = false;
          });
        }
        _externalAuthInProgress = false;
        await _startNativeOAuth('google');
        return;
      }

      if (!_authInProgress) return;
      await _completeNativeSession(
        provider: 'google',
        idToken: idToken,
        accessToken: authentication.accessToken,
      );
    } catch (e) {
      if (_isUserCancelledAuthError(e)) {
        await _finishCancelledAuthHandoff();
        return;
      }

      debugPrint('Google native login error: $e');
      if (Platform.isIOS || Platform.isAndroid) {
        unawaited(
          FirebaseCrashlytics.instance.recordError(
            e,
            StackTrace.current,
            reason: 'Google native login error',
          ),
        );
        await _finishNativeAuthFailure('구글 로그인을 완료할 수 없습니다');
        return;
      }
      if (mounted) {
        setState(() {
          _authInProgress = false;
        });
      }
      _externalAuthInProgress = false;
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'Google native login error',
        ),
      );
      await _startNativeOAuth('google');
    }
  }

  Future<void> _startGoogleLogin() async {
    await _startGoogleNativeLogin();
  }

  bool _isUserCancelledAuthError(Object error) {
    if (error is PlatformException) {
      final code = error.code.toLowerCase();
      final message = error.message?.toLowerCase() ?? '';
      return code.contains('cancel') ||
          message.contains('cancel') ||
          message.contains('취소');
    }

    final text = error.toString().toLowerCase();
    return text.contains('user canceled') ||
        text.contains('user cancelled') ||
        text.contains('canceled') ||
        text.contains('cancelled');
  }

  Future<void> _completeNativeSession({
    required String provider,
    required String idToken,
    String? accessToken,
    String? nonce,
  }) async {
    final controller = await _waitForWebAuthDocument();
    final payload = jsonEncode({
      'provider': provider,
      'idToken': idToken,
      if (accessToken != null && accessToken.isNotEmpty)
        'accessToken': accessToken,
      if (nonce != null && nonce.isNotEmpty) 'nonce': nonce,
    });

    final jsCode =
        '''
      (async () => {
        try {
          const r = await fetch('/auth/native-session', {
            method: 'POST',
            credentials: 'same-origin',
            headers: { 'Content-Type': 'application/json' },
            body: ${_escapeForJsStringLiteral(payload)}
          });
          const data = await r.json().catch(() => ({}));
          window.__nativeAuthResult = JSON.stringify({ ok: r.ok, ...data });
        } catch (e) {
          window.__nativeAuthResult = JSON.stringify({ ok: false, error: e.message });
        }
      })();
    ''';

    await controller.runJavaScript(jsCode);

    Map<String, dynamic>? result;
    for (var i = 0; i < 30; i++) {
      await Future.delayed(const Duration(milliseconds: 300));
      final raw = await controller.runJavaScriptReturningResult(
        'window.__nativeAuthResult || ""',
      );
      if (raw.toString().isNotEmpty && raw.toString() != '""') {
        var jsonStr = raw.toString();
        if (jsonStr.startsWith('"') && jsonStr.endsWith('"')) {
          jsonStr = jsonDecode(jsonStr) as String;
        }
        result = jsonDecode(jsonStr) as Map<String, dynamic>;
        await controller.runJavaScript('delete window.__nativeAuthResult;');
        break;
      }
    }

    if (result == null || result['ok'] != true) {
      throw Exception(result?['error']?.toString() ?? 'Native session failed');
    }

    if (mounted) {
      setState(() {
        _showNativeLogin = false;
        _isWebEmailLoginVisible = false;
        _authInProgress = false;
      });
    }
    _clearNativeAuthWatchdog();
    _externalAuthInProgress = false;
    await _loadPostNativeAuthUri(controller);
  }

  Future<_NativeEmailAuthOutcome> _startNativeEmailAuth({
    required String email,
    required String password,
    required bool isSignUp,
  }) async {
    if (_authInProgress) {
      return const _NativeEmailAuthOutcome(message: null);
    }

    final normalizedEmail = email.trim();
    if (normalizedEmail.isEmpty || password.isEmpty) {
      throw Exception('이메일과 비밀번호를 입력해주세요');
    }
    if (!normalizedEmail.contains('@')) {
      throw Exception('올바른 이메일을 입력해주세요');
    }
    if (password.length < 6) {
      throw Exception('비밀번호는 6자 이상 입력해주세요');
    }

    if (_controller == null) {
      throw Exception('로그인 준비가 아직 완료되지 않았습니다');
    }

    setState(() {
      _authInProgress = true;
    });

    try {
      final result = await _completeNativeEmailSession(
        email: normalizedEmail,
        password: password,
        isSignUp: isSignUp,
      );
      final sessionCreated = result['sessionCreated'] == true;

      if (!sessionCreated) {
        if (mounted) {
          setState(() {
            _showNativeLogin = true;
            _isWebEmailLoginVisible = true;
            _authInProgress = false;
          });
        }
        _externalAuthInProgress = false;
        return const _NativeEmailAuthOutcome(
          message: '회원가입이 완료되었습니다. 이메일 확인 후 로그인해주세요.',
        );
      }

      _externalAuthInProgress = false;
      await _loadPostNativeAuthUri(_controller!);

      return _NativeEmailAuthOutcome(
        message: isSignUp ? '회원가입이 완료되었습니다' : null,
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _authInProgress = false;
        });
      }
      _externalAuthInProgress = false;
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'Native email auth error',
        ),
      );
      throw Exception(_nativeEmailErrorMessage(e));
    }
  }

  Future<Map<String, dynamic>> _completeNativeEmailSession({
    required String email,
    required String password,
    required bool isSignUp,
  }) async {
    final controller = await _waitForWebAuthDocument();
    final payload = jsonEncode({
      'mode': isSignUp ? 'signup' : 'login',
      'email': email,
      'password': password,
    });

    final jsCode =
        '''
      (async () => {
        try {
          delete window.__nativeEmailAuthResult;
          const r = await fetch('/auth/native-email', {
            method: 'POST',
            credentials: 'same-origin',
            headers: { 'Content-Type': 'application/json' },
            body: ${_escapeForJsStringLiteral(payload)}
          });
          const data = await r.json().catch(() => ({}));
          window.__nativeEmailAuthResult = JSON.stringify({ ok: r.ok, status: r.status, ...data });
        } catch (e) {
          window.__nativeEmailAuthResult = JSON.stringify({ ok: false, error: e.message });
        }
      })();
    ''';

    await controller.runJavaScript(jsCode);

    Map<String, dynamic>? result;
    for (var i = 0; i < 30; i++) {
      await Future.delayed(const Duration(milliseconds: 300));
      final raw = await controller.runJavaScriptReturningResult(
        'window.__nativeEmailAuthResult || ""',
      );
      if (raw.toString().isNotEmpty && raw.toString() != '""') {
        var jsonStr = raw.toString();
        if (jsonStr.startsWith('"') && jsonStr.endsWith('"')) {
          jsonStr = jsonDecode(jsonStr) as String;
        }
        result = jsonDecode(jsonStr) as Map<String, dynamic>;
        await controller.runJavaScript(
          'delete window.__nativeEmailAuthResult;',
        );
        break;
      }
    }

    if (result == null || result['ok'] != true) {
      throw Exception(result?['error']?.toString() ?? 'Email auth failed');
    }

    return result;
  }

  String _nativeEmailErrorMessage(Object error) {
    final message = error.toString();
    final normalized = message.toLowerCase();

    if (normalized.contains('invalid login credentials')) {
      return '이메일 또는 비밀번호가 올바르지 않습니다';
    }
    if (normalized.contains('already registered') ||
        normalized.contains('already been registered') ||
        normalized.contains('user already registered')) {
      return '이미 가입된 이메일입니다. 로그인 탭에서 로그인해주세요';
    }
    if (normalized.contains('rate limit') || normalized.contains('too many')) {
      return '가입 요청이 잠시 제한되었습니다. 잠시 후 다시 시도해주세요';
    }
    if (normalized.contains('password')) {
      return '비밀번호를 확인해주세요';
    }

    return message.replaceFirst('Exception: ', '');
  }

  String _generateNonce({int length = 32}) {
    const charset =
        '0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._';
    final random = Random.secure();
    return List.generate(
      length,
      (_) => charset[random.nextInt(charset.length)],
    ).join();
  }

  Future<void> _resetAuthLoadingAfterCancelledHandoff() async {
    await Future<void>.delayed(const Duration(seconds: 2));
    if (!_externalAuthInProgress || _pendingAuthCallbackUri != null) return;

    await _finishCancelledAuthHandoff();
  }

  Future<void> _finishNativeAuthFailure(String message) async {
    _clearNativeAuthWatchdog();
    _externalAuthInProgress = false;
    if (mounted) {
      setState(() {
        _authInProgress = false;
        _isCompletingNativeAuth = false;
        _postNativeAuthNavigationInProgress = false;
      });
    }
    await _notifyWebAuthLoadingDone();
    _showSnackBar(message, isError: true);
  }

  Future<void> _finishCancelledAuthHandoff({bool showMessage = false}) async {
    _clearNativeAuthWatchdog();
    _externalAuthInProgress = false;
    if (mounted) {
      setState(() {
        _authInProgress = false;
        _isCompletingNativeAuth = false;
        _postNativeAuthNavigationInProgress = false;
      });
    }
    await _notifyWebAuthLoadingDone();
    if (showMessage) {
      _showSnackBar('로그인을 시작할 수 없습니다', isError: true);
    }
  }

  Future<void> _refreshNativeLoginAvailability() async {
    var isAvailable = NativeCapabilityRegistry.supportsKakaoLogin;
    if (Platform.isAndroid && isAvailable) {
      try {
        isAvailable = await isKakaoTalkInstalled();
      } catch (e) {
        debugPrint('Unable to check KakaoTalk availability: $e');
        isAvailable = false;
      }
    }
    if (!mounted || _canUseKakaoLogin == isAvailable) return;
    setState(() {
      _canUseKakaoLogin = isAvailable;
    });
  }

  void _startNativeAuthWatchdog(
    String provider, {
    Duration timeout = const Duration(seconds: 45),
  }) {
    _nativeAuthWatchdogTimer?.cancel();
    _nativeAuthWatchdogTimer = Timer(timeout, () {
      if (!mounted || !_authInProgress) return;
      debugPrint('Native auth watchdog reset: $provider');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          TimeoutException('Native auth timed out: $provider'),
          StackTrace.current,
          reason: 'Native auth watchdog timeout',
        ),
      );
      unawaited(_finishNativeAuthTimeout());
    });
  }

  void _clearNativeAuthWatchdog() {
    _nativeAuthWatchdogTimer?.cancel();
    _nativeAuthWatchdogTimer = null;
  }

  Future<void> _finishNativeAuthTimeout() async {
    _clearNativeAuthWatchdog();
    _externalAuthInProgress = false;
    if (mounted) {
      setState(() {
        _authInProgress = false;
      });
    }

    if (_appLifecycleState != AppLifecycleState.resumed) {
      _pendingAuthLoadingResetOnResume = true;
      return;
    }

    await _notifyWebAuthLoadingDone();
    _showSnackBar('로그인을 완료할 수 없습니다. 다시 시도해주세요', isError: true);
  }

  Future<void> _initIAP() async {
    try {
      // 구매 결과를 놓치지 않도록 store availability 확인 전에 stream을 먼저 연결한다.
      _purchaseSubscription ??= _iap.purchaseStream.listen(
        _onPurchaseUpdated,
        onError: (error) {
          debugPrint('IAP stream error: $error');
          unawaited(
            FirebaseCrashlytics.instance.recordError(
              error,
              StackTrace.current,
              reason: 'IAP purchase stream error',
            ),
          );
        },
      );

      final available = await _iap.isAvailable();
      debugPrint(
        'IAP init: storeAvailable=$available, platform=${Platform.operatingSystem}',
      );
      if (!available) {
        debugPrint('IAP not available');
        FirebaseCrashlytics.instance.log('IAP not available on current device');
        return;
      }

      // Android: 미확인(unacknowledged) 구매는 스토어가 자동 재전달하지 않고
      // 3일 뒤 자동 환불된다. 검증 도중 앱이 종료된 구매를 콜드 스타트마다 복구한다.
      // (iOS는 미완료 거래가 purchaseStream으로 자동 재전달되고, restore 호출이
      // App Store 로그인 프롬프트를 띄울 수 있어 사용자 액션으로만 호출한다.)
      if (Platform.isAndroid) {
        unawaited(_restoreIapPurchases(userInitiated: false));
      }

      unawaited(_refreshHarmonyReportProductAvailability());

      // 상품 정보 로드
      final response = await _iap.queryProductDetails({_subscriptionProductId});
      debugPrint(
        'IAP init product query: '
        'productId=$_subscriptionProductId, '
        'count=${response.productDetails.length}, '
        'notFoundIDs=${response.notFoundIDs.join(",")}, '
        'error=${response.error?.code ?? "none"}:${response.error?.message ?? "none"}',
      );
      if (response.error != null) {
        debugPrint('IAP product query error: ${response.error}');
        if (!_useIosDebugPurchaseFallback) {
          await FirebaseCrashlytics.instance.recordError(
            response.error!,
            StackTrace.current,
            reason: 'IAP product query error',
          );
        }
      }
      if (response.notFoundIDs.isNotEmpty) {
        debugPrint('IAP products not found: ${response.notFoundIDs}');
        if (_useIosDebugPurchaseFallback) {
          debugPrint('IAP debug fallback is available when purchase starts.');
        } else {
          await FirebaseCrashlytics.instance.recordError(
            Exception(
              'IAP products not found: ${response.notFoundIDs.join(",")}',
            ),
            StackTrace.current,
          );
        }
      }
    } catch (e) {
      debugPrint('IAP init error: $e');
      await FirebaseCrashlytics.instance.recordError(
        e,
        StackTrace.current,
        reason: 'IAP init error',
      );
    }
  }

  void _onPaymentMessage(JavaScriptMessage message) {
    try {
      final data = jsonDecode(message.message);
      if (data['type'] == 'PAYMENT_REQUEST') {
        final childId = data['childId']?.toString() ?? '';
        if (data['product'] == _harmonyReportProduct && childId.isNotEmpty) {
          unawaited(_startHarmonyReportPurchase(childId));
        } else {
          unawaited(_startPurchase());
        }
      } else if (data['type'] == 'RESTORE_REQUEST') {
        unawaited(_restoreIapPurchases(userInitiated: true));
      }
    } catch (e) {
      debugPrint('PaymentBridge parse error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'PaymentBridge parse error',
        ),
      );
    }
  }

  void _onHapticMessage(JavaScriptMessage message) {
    try {
      final data = jsonDecode(message.message) as Map<String, dynamic>;
      final type = data['type']?.toString() ?? 'impact';
      final style = data['style']?.toString();
      unawaited(_performHapticFeedback(type: type, style: style));
    } catch (e) {
      debugPrint('HapticBridge parse error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'HapticBridge parse error',
        ),
      );
    }
  }

  Future<void> _performHapticFeedback({
    required String type,
    String? style,
  }) async {
    try {
      switch (type) {
        case 'selection':
          await HapticFeedback.selectionClick();
          return;
        case 'vibrate':
          await HapticFeedback.vibrate();
          return;
        case 'impact':
        default:
          switch (style) {
            case 'heavy':
              await HapticFeedback.heavyImpact();
              return;
            case 'medium':
              await HapticFeedback.mediumImpact();
              return;
            case 'light':
            default:
              await HapticFeedback.lightImpact();
              return;
          }
      }
    } catch (e) {
      debugPrint('Haptic feedback error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'Haptic feedback error',
        ),
      );
    }
  }

  Future<void> _onReminderMessage(JavaScriptMessage message) async {
    try {
      final data = jsonDecode(message.message) as Map<String, dynamic>;
      final messageType = data['type']?.toString();
      if (messageType != 'PRACTICE_REMINDER_SETTINGS' &&
          messageType != 'PRACTICE_REMINDER_TEST') {
        return;
      }

      final enabled = data['enabled'] == true;
      final time = data['time']?.toString() ?? '20:00';
      final activePracticeCount = (data['activePracticeCount'] as num?)
          ?.toInt();
      final title = data['title']?.toString();
      final body = data['body']?.toString();
      final payload =
          data['payload']?.toString() ??
          _practiceReminderPayload(
            focusPracticeId: data['focusPracticeId']?.toString(),
          );
      final userInitiated = data['userInitiated'] == true;

      if (messageType == 'PRACTICE_REMINDER_TEST') {
        await _showPracticeReminderTest(
          title: title,
          body: body,
          payload: payload,
        );
        return;
      }

      final shouldSchedule =
          enabled && (activePracticeCount == null || activePracticeCount > 0);

      await _schedulePracticeReminder(
        enabled: shouldSchedule,
        time: time,
        title: title,
        body: body,
        payload: payload,
        storedEnabled: enabled,
        showFeedback: userInitiated,
      );
    } catch (e) {
      debugPrint('ReminderBridge parse error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'ReminderBridge parse error',
        ),
      );
    }
  }

  Future<void> _onKakaoShareMessage(JavaScriptMessage message) async {
    try {
      final data = jsonDecode(message.message) as Map<String, dynamic>;
      if (data['type'] != 'KAKAO_SHARE_REQUEST') return;

      final title = data['title']?.toString() ?? '기질아이';
      final description = data['description']?.toString() ?? '';
      final imageUrl =
          data['imageUrl']?.toString() ??
          'https://gijilai.com/gijilai_icon_kakao.png';
      final shareUrl = data['shareUrl']?.toString() ?? '';
      final sharePath = data['sharePath']?.toString() ?? '';
      final buttonTitle = data['buttonTitle']?.toString() ?? '자세히 보기';
      final buttonUrl = data['buttonUrl']?.toString() ?? shareUrl;

      if (shareUrl.isEmpty) {
        throw Exception('Missing Kakao share URL');
      }

      // 설치자: 카톡이 `kakao{APP_KEY}://kakaolink?path=$sharePath`로 앱 실행 →
      // `_isKakaoLinkOpenUri` → `_consumePendingAppOpenUri`에서 webview를 그 path로 이동.
      // 미설치자: 카톡이 mobileWebUrl로 폴백 → 인앱 웹뷰에서 페이지 그대로 표시.
      final executionParams = sharePath.isNotEmpty ? {'path': sharePath} : null;
      final template = kakao_share.FeedTemplate(
        content: kakao_share.Content(
          title: title,
          description: description,
          imageUrl: Uri.parse(imageUrl),
          link: kakao_share.Link(
            webUrl: Uri.parse(shareUrl),
            mobileWebUrl: Uri.parse(shareUrl),
            androidExecutionParams: executionParams,
            iosExecutionParams: executionParams,
          ),
        ),
        buttons: [
          kakao_share.Button(
            title: buttonTitle,
            link: kakao_share.Link(
              webUrl: Uri.parse(buttonUrl),
              mobileWebUrl: Uri.parse(buttonUrl),
              androidExecutionParams: executionParams,
              iosExecutionParams: executionParams,
            ),
          ),
        ],
      );

      final canShareWithTalk = await kakao_share.ShareClient.instance
          .isKakaoTalkSharingAvailable();
      if (canShareWithTalk) {
        final shareUri = await kakao_share.ShareClient.instance.shareDefault(
          template: template,
        );
        await kakao_share.ShareClient.instance.launchKakaoTalk(shareUri);
        return;
      }

      final sharerUrl = await kakao_share.WebSharerClient.instance
          .makeDefaultUrl(template: template);
      final launched = await _tryLaunchExternalUri(sharerUrl);
      if (!launched) {
        throw Exception('Unable to launch Kakao web sharer: $sharerUrl');
      }
    } catch (e) {
      debugPrint('KakaoShareBridge error: $e');
      _showSnackBar('카카오톡 공유를 열 수 없습니다', isError: true);
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'KakaoShareBridge error',
        ),
      );
    }
  }

  Future<void> _onShareMessage(JavaScriptMessage message) async {
    try {
      final data = jsonDecode(message.message) as Map<String, dynamic>;
      if (data['type'] != 'SHARE_REQUEST') return;

      final title = data['title']?.toString() ?? '기질아이';
      final text = data['text']?.toString() ?? '';
      final url = data['url']?.toString() ?? '';
      final content = [
        text,
        url,
      ].where((value) => value.isNotEmpty).join('\n\n');

      await SharePlus.instance.share(
        ShareParams(title: title, text: content.isNotEmpty ? content : title),
      );
    } catch (e) {
      debugPrint('ShareBridge error: $e');
      _showSnackBar('공유를 열 수 없습니다', isError: true);
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'ShareBridge error',
        ),
      );
    }
  }

  Future<void> _schedulePracticeReminder({
    required bool enabled,
    required String time,
    String? title,
    String? body,
    String? payload,
    bool? storedEnabled,
    bool persist = true,
    bool requestPermission = true,
    bool showFeedback = true,
  }) async {
    if (persist) {
      await _savePracticeReminderSettings(
        enabled: storedEnabled ?? enabled,
        time: time,
        title: title,
        body: body,
        payload: payload,
      );
    }

    await _localNotifications.cancel(_practiceReminderNotificationId);

    if (!enabled) {
      if (showFeedback) {
        _showSnackBar(
          storedEnabled == true ? '진행 중인 실천이 있을 때 알림을 보낼게요' : '실천 리마인더가 꺼졌습니다',
        );
      }
      return;
    }

    final permissionGranted = requestPermission
        ? await _requestLocalNotificationPermission()
        : await _areLocalNotificationsEnabled();
    if (!permissionGranted) {
      if (showFeedback) {
        _showSnackBar('알림 권한이 필요합니다', isError: true);
      }
      return;
    }

    final parts = time.split(':');
    final hour = int.tryParse(parts.first) ?? 20;
    final minute = parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;

    const androidDetails = AndroidNotificationDetails(
      'practice_reminders',
      '실천 리마인더',
      channelDescription: '진행 중인 실천 항목을 매일 떠올릴 수 있도록 알려줍니다.',
      importance: Importance.defaultImportance,
      priority: Priority.defaultPriority,
    );
    const iosDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
    );

    final notificationTitle = title?.trim().isNotEmpty == true
        ? title!.trim()
        : '오늘의 실천을 떠올려볼 시간이에요';
    final notificationBody = body?.trim().isNotEmpty == true
        ? body!.trim()
        : '짧게 체크하고 다음 상담에 쓸 변화를 남겨보세요.';

    await _localNotifications.zonedSchedule(
      _practiceReminderNotificationId,
      notificationTitle,
      notificationBody,
      _nextInstanceOfTime(hour, minute),
      const NotificationDetails(android: androidDetails, iOS: iosDetails),
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      uiLocalNotificationDateInterpretation:
          UILocalNotificationDateInterpretation.absoluteTime,
      matchDateTimeComponents: DateTimeComponents.time,
      payload: payload ?? _practiceReminderPayload(),
    );

    if (showFeedback) {
      _showSnackBar('실천 리마인더가 설정되었습니다');
    }
  }

  Future<void> _showPracticeReminderTest({
    String? title,
    String? body,
    String? payload,
  }) async {
    final permissionGranted = await _requestLocalNotificationPermission();
    if (!permissionGranted) {
      _showSnackBar('알림 권한이 필요합니다', isError: true);
      return;
    }

    const androidDetails = AndroidNotificationDetails(
      'practice_reminders',
      '실천 리마인더',
      channelDescription: '진행 중인 실천 항목을 매일 떠올릴 수 있도록 알려줍니다.',
      importance: Importance.defaultImportance,
      priority: Priority.defaultPriority,
    );
    const iosDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
    );

    await _localNotifications.show(
      _practiceReminderTestNotificationId,
      title?.trim().isNotEmpty == true ? title!.trim() : '테스트 알림입니다',
      body?.trim().isNotEmpty == true ? body!.trim() : '실천 리마인더가 이렇게 표시됩니다.',
      const NotificationDetails(android: androidDetails, iOS: iosDetails),
      payload: payload ?? _practiceReminderPayload(),
    );
    _showSnackBar('테스트 알림을 보냈습니다');
  }

  String _practiceReminderPayload({String? focusPracticeId}) {
    final queryParameters = <String, String>{
      'source': 'practice_reminder',
      if (focusPracticeId != null && focusPracticeId.isNotEmpty)
        'focusPracticeId': focusPracticeId,
    };

    return Uri(path: '/practices', queryParameters: queryParameters).toString();
  }

  Future<void> _savePracticeReminderSettings({
    required bool enabled,
    required String time,
    String? title,
    String? body,
    String? payload,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_practiceReminderEnabledKey, enabled);
    await prefs.setString(_practiceReminderTimeKey, time);
    await prefs.setString(
      _practiceReminderPayloadKey,
      payload ?? _practiceReminderPayload(),
    );
    if (title != null) {
      await prefs.setString(_practiceReminderTitleKey, title);
    }
    if (body != null) {
      await prefs.setString(_practiceReminderBodyKey, body);
    }
  }

  Future<void> _restorePracticeReminder() async {
    final prefs = await SharedPreferences.getInstance();
    final enabled = prefs.getBool(_practiceReminderEnabledKey) ?? false;
    final time = prefs.getString(_practiceReminderTimeKey) ?? '20:00';
    final title = prefs.getString(_practiceReminderTitleKey);
    final body = prefs.getString(_practiceReminderBodyKey);
    final payload =
        prefs.getString(_practiceReminderPayloadKey) ??
        _practiceReminderPayload();

    if (!enabled) return;

    final pending = await _localNotifications.pendingNotificationRequests();
    final alreadyScheduled = pending.any(
      (notification) => notification.id == _practiceReminderNotificationId,
    );
    if (alreadyScheduled) return;

    await _schedulePracticeReminder(
      enabled: true,
      time: time,
      title: title,
      body: body,
      payload: payload,
      persist: false,
      requestPermission: false,
      showFeedback: false,
    );
  }

  Future<bool> _areLocalNotificationsEnabled() async {
    if (Platform.isAndroid) {
      return await _localNotifications
              .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin
              >()
              ?.areNotificationsEnabled() ??
          true;
    }

    return true;
  }

  Future<bool> _requestLocalNotificationPermission() async {
    if (Platform.isIOS) {
      return await _localNotifications
              .resolvePlatformSpecificImplementation<
                IOSFlutterLocalNotificationsPlugin
              >()
              ?.requestPermissions(alert: true, badge: true, sound: true) ??
          false;
    }

    if (Platform.isAndroid) {
      return await _localNotifications
              .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin
              >()
              ?.requestNotificationsPermission() ??
          true;
    }

    return true;
  }

  tz.TZDateTime _nextInstanceOfTime(int hour, int minute) {
    final now = tz.TZDateTime.now(tz.local);
    var scheduled = tz.TZDateTime(
      tz.local,
      now.year,
      now.month,
      now.day,
      hour.clamp(0, 23),
      minute.clamp(0, 59),
    );
    if (scheduled.isBefore(now)) {
      scheduled = scheduled.add(const Duration(days: 1));
    }
    return scheduled;
  }

  Future<void> _startPurchase() async {
    if (_iapLaunchInProgress) {
      debugPrint('IAP purchase ignored: launch already in progress');
      FirebaseCrashlytics.instance.log(
        'IAP purchase ignored: launch already in progress',
      );
      _notifyWebLoadingDone();
      return;
    }

    _iapLaunchInProgress = true;
    try {
      final available = await _iap.isAvailable();
      if (!available) {
        debugPrint('IAP purchase blocked: store is not available');
        unawaited(
          FirebaseCrashlytics.instance.recordError(
            Exception('IAP store is not available'),
            StackTrace.current,
            reason: 'IAP purchase blocked before product query',
          ),
        );
        _showSnackBar('인앱결제를 사용할 수 없습니다', isError: true);
        _finishIapPurchaseFlow();
        return;
      }

      final response = await _iap.queryProductDetails({_subscriptionProductId});
      debugPrint(
        'IAP purchase product query: '
        'productId=$_subscriptionProductId, '
        'count=${response.productDetails.length}, '
        'notFoundIDs=${response.notFoundIDs.join(",")}, '
        'error=${response.error?.code ?? "none"}:${response.error?.message ?? "none"}',
      );
      if (response.error != null) {
        debugPrint(
          'IAP product query failed before purchase: '
          'code=${response.error!.code}, '
          'message=${response.error!.message}, '
          'details=${response.error!.details}',
        );
        if (!_useIosDebugPurchaseFallback) {
          unawaited(
            FirebaseCrashlytics.instance.recordError(
              response.error!,
              StackTrace.current,
              reason: 'IAP product query failed before purchase',
            ),
          );
        }
      }

      if (response.productDetails.isEmpty) {
        debugPrint(
          'IAP product details empty: productId=$_subscriptionProductId, '
          'notFoundIDs=${response.notFoundIDs.join(",")}',
        );
        if (_useIosDebugPurchaseFallback) {
          await _runIosDebugPurchaseFallback();
          return;
        }
        unawaited(
          FirebaseCrashlytics.instance.recordError(
            Exception(
              'IAP product not found: $_subscriptionProductId '
              '(notFoundIDs=${response.notFoundIDs.join(",")})',
            ),
            StackTrace.current,
            reason: 'IAP product details empty before purchase',
          ),
        );
        _showSnackBar('상품 정보를 찾을 수 없습니다', isError: true);
        _finishIapPurchaseFlow();
        return;
      }

      final product = selectSubscriptionProduct(response.productDetails);
      debugPrint(
        'IAP launching purchase: productId=${product.id}, '
        'title=${product.title}, price=${product.price}',
      );

      try {
        bool purchaseLaunched;
        if (Platform.isAndroid && product is GooglePlayProductDetails) {
          debugPrint('IAP Android offerToken=${product.offerToken}');
          final purchaseParam = GooglePlayPurchaseParam(
            productDetails: product,
            offerToken: product.offerToken,
          );
          purchaseLaunched = await _iap.buyNonConsumable(
            purchaseParam: purchaseParam,
          );
        } else {
          final purchaseParam = PurchaseParam(productDetails: product);
          purchaseLaunched = await _iap.buyNonConsumable(
            purchaseParam: purchaseParam,
          );
        }

        if (!purchaseLaunched) {
          debugPrint('IAP purchase launch returned false.');
          FirebaseCrashlytics.instance.log(
            'IAP purchase launch returned false.',
          );
          _showSnackBar('결제창을 열 수 없습니다', isError: true);
          _finishIapPurchaseFlow();
        }
      } catch (e) {
        debugPrint('IAP purchase launch threw: $e');
        unawaited(
          FirebaseCrashlytics.instance.recordError(
            e,
            StackTrace.current,
            reason: 'IAP purchase launch threw',
          ),
        );
        _showSnackBar('결제창을 열 수 없습니다', isError: true);
        _finishIapPurchaseFlow();
      }
    } catch (e) {
      debugPrint('IAP purchase flow error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'IAP purchase flow error',
        ),
      );
      _showSnackBar('결제를 시작할 수 없습니다', isError: true);
      _finishIapPurchaseFlow();
    }
  }

  /// 스토어에 궁합 리포트 단품이 있을 때만 웹에 결제 가능 신호를 보낸다.
  /// iOS는 심사 승인 전 상품을 실사용자에게 돌려주지 않으므로, 그 사이 잠금이 켜져 결제가 실패하는 일을 막는다.
  Future<void> _refreshHarmonyReportProductAvailability() async {
    try {
      final response = await _iap.queryProductDetails({
        _harmonyReportProductId,
      });
      final available = response.productDetails.isNotEmpty;
      if (available == _harmonyReportProductAvailable) return;
      _harmonyReportProductAvailable = available;
      if (_controller != null && _hasRenderedFirstPage) {
        await _syncWebAppContext();
      }
    } catch (e) {
      debugPrint('Harmony report product query failed: $e');
    }
  }

  /// 궁합 리포트 단품(소모성). 아이별로 다시 살 수 있어야 하므로 Android에서는
  /// 서버 검증이 끝난 뒤에만 소비(consume)한다 — autoConsume을 끈다.
  Future<void> _startHarmonyReportPurchase(String childId) async {
    if (_iapLaunchInProgress) {
      _notifyWebLoadingDone();
      return;
    }

    _iapLaunchInProgress = true;
    try {
      if (!await _iap.isAvailable()) {
        _showSnackBar('인앱결제를 사용할 수 없습니다', isError: true);
        _finishIapPurchaseFlow();
        return;
      }

      final response = await _iap.queryProductDetails({
        _harmonyReportProductId,
      });
      if (response.productDetails.isEmpty) {
        unawaited(
          FirebaseCrashlytics.instance.recordError(
            Exception(
              'IAP product not found: $_harmonyReportProductId '
              '(notFoundIDs=${response.notFoundIDs.join(",")}, '
              'error=${response.error?.message ?? "none"})',
            ),
            StackTrace.current,
            reason: 'Harmony report product details empty',
          ),
        );
        _showSnackBar('상품 정보를 찾을 수 없습니다', isError: true);
        _finishIapPurchaseFlow();
        return;
      }

      final product = response.productDetails.first;
      _pendingHarmonyChildId = childId;
      final purchaseParam =
          Platform.isAndroid && product is GooglePlayProductDetails
          ? GooglePlayPurchaseParam(
              productDetails: product,
              applicationUserName: childId,
            )
          : PurchaseParam(
              productDetails: product,
              applicationUserName: childId,
            );
      final launched = await _iap.buyConsumable(
        purchaseParam: purchaseParam,
        autoConsume: false,
      );
      if (!launched) {
        _showSnackBar('결제창을 열 수 없습니다', isError: true);
        _finishIapPurchaseFlow();
      }
    } catch (e) {
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'Harmony report purchase launch failed',
        ),
      );
      _showSnackBar('결제를 시작할 수 없습니다', isError: true);
      _finishIapPurchaseFlow();
    }
  }

  Future<void> _runIosDebugPurchaseFallback() async {
    final action = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Text('시뮬레이터 결제 테스트'),
          content: const Text(
            '스토어 상품 조회가 비어 시뮬레이터 테스트 모드로 전환합니다. 이 테스트는 실제 구독을 생성하지 않습니다.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop('cancel'),
              child: const Text('취소'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop('fail'),
              child: const Text('실패'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop('success'),
              child: const Text('성공'),
            ),
          ],
        );
      },
    );

    switch (action) {
      case 'success':
        _showSnackBar('시뮬레이터 결제 테스트 성공: 실제 구독은 생성되지 않습니다');
        await _notifyWebIapPaymentCompleted(shouldNavigate: false);
        _notifyWebLoadingDone();
        break;
      case 'fail':
        _showSnackBar('시뮬레이터 결제 테스트 실패', isError: true);
        break;
      default:
        break;
    }

    _finishIapPurchaseFlow();
  }

  void _onPurchaseUpdated(List<PurchaseDetails> purchases) {
    for (final purchase in purchases) {
      switch (purchase.status) {
        case PurchaseStatus.purchased:
        case PurchaseStatus.restored:
          _queueIapDelivery(purchase);
          break;
        case PurchaseStatus.error:
          debugPrint(
            'IAP purchase error: '
            'productId=${purchase.productID}, '
            'purchaseId=${purchase.purchaseID}, '
            'code=${purchase.error?.code}, '
            'message=${purchase.error?.message}, '
            'details=${purchase.error?.details}',
          );
          unawaited(
            FirebaseCrashlytics.instance.recordError(
              purchase.error ?? Exception('Unknown IAP purchase error'),
              StackTrace.current,
              reason: 'IAP purchase status error',
            ),
          );
          _showSnackBar('결제에 실패했습니다', isError: true);
          _finishIapPurchaseFlow();
          if (purchase.pendingCompletePurchase) {
            unawaited(_iap.completePurchase(purchase));
          }
          break;
        case PurchaseStatus.canceled:
          _finishIapPurchaseFlow();
          break;
        case PurchaseStatus.pending:
          debugPrint('IAP purchase pending...');
          _showSnackBar('결제 승인을 기다리고 있습니다. 승인 후 자동으로 반영됩니다.');
          _finishIapPurchaseFlow();
          break;
      }
    }
  }

  String _iapPurchaseKey(PurchaseDetails purchase) {
    final token = purchase.purchaseID?.isNotEmpty == true
        ? purchase.purchaseID
        : purchase.verificationData.serverVerificationData;
    return '${purchase.productID}:$token';
  }

  void _queueIapDelivery(PurchaseDetails purchase) {
    final key = _iapPurchaseKey(purchase);
    final alreadyQueued = _pendingIapDeliveries.any(
      (pending) => _iapPurchaseKey(pending) == key,
    );
    if (!alreadyQueued) {
      _pendingIapDeliveries.add(purchase);
    }
    unawaited(_processPendingIapDeliveries());
  }

  Future<void> _processPendingIapDeliveries({bool force = false}) async {
    if (_iapDeliveryInProgress) return;
    if (_pendingIapDeliveries.isEmpty) return;
    if (_controller == null || !_hasRenderedFirstPage) return;
    if (_iapDeliveryWaitingForAuth && !force) return;

    _iapDeliveryInProgress = true;
    try {
      while (_pendingIapDeliveries.isNotEmpty &&
          _controller != null &&
          _hasRenderedFirstPage) {
        final purchase = _pendingIapDeliveries.first;
        final result = await _verifyAndDeliver(purchase);

        if (result == _IapDeliveryResult.authRequired) {
          _iapDeliveryWaitingForAuth = true;
          break;
        }

        if (result == _IapDeliveryResult.deferred) {
          break;
        }

        if (result == _IapDeliveryResult.retryable) {
          // 일시 실패(네트워크/5xx/타임아웃): 구매를 큐에 남기고 백오프 재시도.
          // 한도를 넘으면 스토어 재전달(콜드 스타트 restore)에 맡긴다 —
          // completePurchase를 호출하지 않았으므로 거래는 스토어에 남아 있다.
          final key = _iapPurchaseKey(purchase);
          final attempt = (_iapDeliveryAttempts[key] ?? 0) + 1;
          _iapDeliveryAttempts[key] = attempt;
          if (IapRetryPolicy.shouldRetry(attempt)) {
            _scheduleIapDeliveryRetry(IapRetryPolicy.backoff(attempt));
            break;
          }
          unawaited(
            FirebaseCrashlytics.instance.recordError(
              Exception('IAP delivery retries exhausted: $key'),
              StackTrace.current,
              reason: 'IAP delivery retryable failure',
            ),
          );
          _iapDeliveryAttempts.remove(key);
          _pendingIapDeliveries.removeAt(0);
          continue;
        }

        _iapDeliveryAttempts.remove(_iapPurchaseKey(purchase));
        _pendingIapDeliveries.removeAt(0);
      }
    } finally {
      _iapDeliveryInProgress = false;
    }
  }

  void _scheduleIapDeliveryRetry(Duration delay) {
    _iapDeliveryRetryTimer?.cancel();
    _iapDeliveryRetryTimer = Timer(delay, () {
      _iapDeliveryRetryTimer = null;
      unawaited(_processPendingIapDeliveries());
    });
  }

  Future<void> _restoreIapPurchases({required bool userInitiated}) async {
    try {
      if (userInitiated) {
        _iapUserRestoreInProgress = true;
        _showSnackBar('구매 내역을 확인하고 있어요');
        // 복원할 거래가 없으면 purchaseStream 이벤트가 오지 않는다 —
        // 일정 시간 안에 이벤트가 없으면 사용자에게 결과를 알려준다.
        _iapUserRestoreFeedbackTimer?.cancel();
        _iapUserRestoreFeedbackTimer = Timer(const Duration(seconds: 8), () {
          if (_iapUserRestoreInProgress) {
            _iapUserRestoreInProgress = false;
            _showSnackBar('복원할 구매 내역을 찾지 못했어요. 스토어 로그인 계정을 확인해주세요.');
          }
        });
      }
      await _iap.restorePurchases();
      // 결과는 purchaseStream의 PurchaseStatus.restored 이벤트로 도착한다.
    } catch (e) {
      debugPrint('IAP restore error: $e');
      unawaited(
        FirebaseCrashlytics.instance.recordError(
          e,
          StackTrace.current,
          reason: 'IAP restorePurchases error',
        ),
      );
      if (userInitiated) {
        _iapUserRestoreFeedbackTimer?.cancel();
        _iapUserRestoreInProgress = false;
        _showSnackBar('구매 복원에 실패했습니다. 잠시 후 다시 시도해주세요.', isError: true);
      }
    }
  }

  Future<_IapDeliveryResult> _verifyAndDeliver(PurchaseDetails purchase) async {
    var shouldCompletePurchase = false;
    // 복원(restored) 동기화는 사용자가 결제 플로우 중이 아니므로,
    // 명시적 '구매 복원' 요청이 아닌 한 스낵바/네비게이션 없이 조용히 처리한다.
    final isRestoredSync =
        purchase.status == PurchaseStatus.restored &&
        !_iapUserRestoreInProgress;
    try {
      final controller = _controller;
      if (controller == null || !_hasRenderedFirstPage) {
        return _IapDeliveryResult.deferred;
      }

      final platform = Platform.isIOS ? 'APPLE_IAP' : 'GOOGLE_PLAY';

      final receiptToken = Platform.isIOS
          ? purchase.purchaseID ?? ''
          : purchase.verificationData.serverVerificationData;

      if (receiptToken.isEmpty) {
        if (!isRestoredSync) {
          _showSnackBar('결제 거래 정보를 확인할 수 없습니다', isError: true);
          _finishIapPurchaseFlow();
        }
        await FirebaseCrashlytics.instance.recordError(
          Exception('IAP receipt token is empty'),
          StackTrace.current,
          reason: 'IAP receipt token missing',
        );
        return _IapDeliveryResult.failed;
      }

      final isHarmonyReport = purchase.productID == _harmonyReportProductId;
      final harmonyChildId = isHarmonyReport
          ? _pendingHarmonyChildId ?? ''
          : '';

      // WebView 쿠키/세션을 활용하기 위해 JavaScript fetch로 서버 검증
      // 결과를 window.__iapResult에 저장하여 Flutter에서 읽음
      final jsCode =
          '''
        (async () => {
          try {
            const r = await fetch('/api/payment/iap', {
              method: 'POST',
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify({
                platform: '$platform',
                receiptToken: '${_escapeForJs(receiptToken)}',
                productId: '${purchase.productID}',
                originalTransactionId: '${_escapeForJs(purchase.purchaseID ?? '')}',
                childId: '${_escapeForJs(harmonyChildId)}'
              })
            });
            const data = await r.json().catch(() => ({}));
            window.__iapResult = JSON.stringify({
              ...data,
              httpOk: r.ok,
              httpStatus: r.status
            });
          } catch (e) {
            window.__iapResult = JSON.stringify({ error: e.message });
          }
        })();
      ''';

      await controller.runJavaScript(jsCode);

      // 결과 폴링 (fetch 완료 대기)
      String? resultJson;
      for (int i = 0; i < 30; i++) {
        await Future.delayed(const Duration(milliseconds: 500));
        final raw = await controller.runJavaScriptReturningResult(
          'window.__iapResult || ""',
        );
        final cleaned = raw.toString().replaceAll('"', '').replaceAll("'", '');
        if (cleaned.isNotEmpty && cleaned != 'null') {
          // runJavaScriptReturningResult는 JSON 문자열을 이스케이프해서 반환하므로 복원
          resultJson =
              await controller.runJavaScriptReturningResult(
                    'window.__iapResult',
                  )
                  as String?;
          await controller.runJavaScript('delete window.__iapResult;');
          break;
        }
      }

      if (resultJson == null || resultJson.isEmpty) {
        if (!isRestoredSync) {
          _showSnackBar('서버 응답이 지연되고 있어요. 잠시 후 자동으로 다시 시도할게요.');
          _finishIapPurchaseFlow();
        }
        return _IapDeliveryResult.retryable;
      }

      // JSON 파싱 — runJavaScriptReturningResult가 문자열을 따옴표로 감싸서 반환
      String jsonStr = resultJson;
      if (jsonStr.startsWith('"') && jsonStr.endsWith('"')) {
        jsonStr = jsonDecode(jsonStr) as String;
      }
      final data = jsonDecode(jsonStr) as Map<String, dynamic>;

      if (data['success'] == true) {
        shouldCompletePurchase = true;

        if (isHarmonyReport) {
          _pendingHarmonyChildId = null;
          if (isRestoredSync) {
            _iapLaunchInProgress = false;
            return _IapDeliveryResult.delivered;
          }
          _showSnackBar('궁합 리포트가 열렸어요!');
          final callbackHandled = await _notifyWebIapPaymentCompleted(
            shouldNavigate: false,
          );
          if (!callbackHandled) {
            _notifyWebLoadingDone();
            await controller.loadRequest(
              _webUriForInternalPath('/report?tab=parenting'),
            );
          }
          return _IapDeliveryResult.delivered;
        }

        if (isRestoredSync) {
          // 콜드 스타트/백그라운드 복구 — 사용자 플로우를 방해하지 않는다.
          _iapLaunchInProgress = false;
          return _IapDeliveryResult.delivered;
        }

        if (_iapUserRestoreInProgress) {
          _iapUserRestoreFeedbackTimer?.cancel();
          _iapUserRestoreInProgress = false;
          _showSnackBar('구독이 복원되었습니다!');
        } else {
          _showSnackBar('구독이 시작되었습니다!');
        }
        final callbackHandled = await _notifyWebIapPaymentCompleted();
        if (!callbackHandled) {
          _notifyWebLoadingDone();
          await controller.loadRequest(
            _webUriForInternalPath(
              '/pricing/complete?iap=true&payMethod=APPLE_GOOGLE&source=iap_native',
            ),
          );
        }
        return _IapDeliveryResult.delivered;
      } else {
        if (data['httpStatus'] == 401 || data['error'] == 'Unauthorized') {
          if (isRestoredSync) {
            // 로그아웃 상태의 콜드 스타트 복구 — 로그인 완료 후 자동 재시도된다.
            _iapLaunchInProgress = false;
            return _IapDeliveryResult.authRequired;
          }
          _showSnackBar('로그인이 만료되었습니다. 로그인 후 구독 연결을 마무리할게요.', isError: true);
          _finishIapPurchaseFlow();
          final redirect = Uri.encodeComponent(
            '/pricing?source=iap_reconnect&entry_cta=finish_iap',
          );
          await controller.loadRequest(
            _webUriForInternalPath('/login?redirect=$redirect'),
          );
          return _IapDeliveryResult.authRequired;
        }

        // 서버 장애(5xx)나 네트워크 오류(httpStatus 없음)는 일시 실패로 보고 재시도한다.
        final statusValue = data['httpStatus'];
        final statusCode = statusValue is int
            ? statusValue
            : int.tryParse('$statusValue') ?? 0;
        final isTransientFailure =
            statusCode >= 500 || statusCode == 429 || statusCode == 0;
        if (isTransientFailure) {
          debugPrint(
            'IAP verification transient failure: status=$statusCode, '
            'error=${data['error'] ?? 'none'}',
          );
          if (!isRestoredSync) {
            _showSnackBar('일시적인 오류가 발생했어요. 잠시 후 자동으로 다시 시도할게요.');
            _finishIapPurchaseFlow();
          }
          return _IapDeliveryResult.retryable;
        }

        final errorCode = data['error']?.toString();
        final errorMessage = errorCode == 'IAP_SERVER_MISCONFIGURED'
            ? '결제 검증 설정에 문제가 있습니다. 잠시 후 다시 시도해주세요.'
            : errorCode ?? '검증 실패';
        if (!isRestoredSync) {
          _showSnackBar(errorMessage, isError: true);
          _finishIapPurchaseFlow();
        }
        await FirebaseCrashlytics.instance.recordError(
          Exception('IAP verification failed: ${data['error'] ?? 'unknown'}'),
          StackTrace.current,
        );
        return _IapDeliveryResult.failed;
      }
    } catch (e) {
      debugPrint('IAP verify error: $e');
      await FirebaseCrashlytics.instance.recordError(
        e,
        StackTrace.current,
        reason: 'IAP receipt verification error',
      );
      if (!isRestoredSync) {
        _showSnackBar('영수증 검증이 지연되고 있어요. 잠시 후 자동으로 다시 시도할게요.');
        _finishIapPurchaseFlow();
      }
      return _IapDeliveryResult.retryable;
    } finally {
      _iapLaunchInProgress = false;
      if (shouldCompletePurchase &&
          Platform.isAndroid &&
          purchase.productID == _harmonyReportProductId) {
        // 소모성 상품은 소비해야 같은 상품(다른 아이)을 다시 살 수 있다. 소비가 확인 처리를 겸한다.
        await _iap
            .getPlatformAddition<InAppPurchaseAndroidPlatformAddition>()
            .consumePurchase(purchase);
      } else if (shouldCompletePurchase && purchase.pendingCompletePurchase) {
        await _iap.completePurchase(purchase);
      }
    }
  }

  Future<bool> _notifyWebIapPaymentCompleted({
    bool shouldNavigate = true,
  }) async {
    final controller = _controller;
    if (controller == null) return false;

    try {
      final result = await controller.runJavaScriptReturningResult('''
        (function() {
          if (typeof window.__iapPaymentCompleted !== 'function') {
            return false;
          }
          window.__iapPaymentCompleted({ shouldNavigate: $shouldNavigate });
          return true;
        })();
      ''');
      return result == true || result.toString() == 'true';
    } catch (e) {
      debugPrint('IAP completion callback failed: $e');
      return false;
    }
  }

  void _showSnackBar(String message, {bool isError = false}) {
    final ctx = context;
    if (!mounted) return;
    ScaffoldMessenger.of(ctx).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError
            ? Colors.red.shade700
            : const Color(0xFF2F4F3E),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.all(16),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        duration: Duration(seconds: isError ? 4 : 3),
      ),
    );
  }

  void _finishIapPurchaseFlow() {
    _iapLaunchInProgress = false;
    _notifyWebLoadingDone();
  }

  /// 웹의 loading 상태를 해제
  void _notifyWebLoadingDone() {
    _controller?.runJavaScript(
      'window.__iapLoadingDone && window.__iapLoadingDone();',
    );
  }

  Future<void> _notifyWebAuthLoadingDone() async {
    try {
      await _controller?.runJavaScript('''
        if (window.__authLoadingDone) {
          window.__authLoadingDone();
        } else if (window.location.pathname === '/login') {
          window.location.reload();
        }
        ''');
    } catch (e) {
      debugPrint('Auth loading reset script error: $e');
    }
  }

  String _escapeForJs(String input) {
    return input
        .replaceAll('\\', '\\\\')
        .replaceAll("'", "\\'")
        .replaceAll('\n', '\\n');
  }

  String _escapeForJsStringLiteral(String input) {
    return jsonEncode(input);
  }

  Future<void> _handleBackPressed(WebViewController controller) async {
    if (_isWebEmailLoginVisible) {
      _showNativeLoginOptions();
      return;
    }

    final currentUrl = await controller.currentUrl();

    if (!_isHomeUrl(currentUrl) && await controller.canGoBack()) {
      controller.goBack();
      return;
    }

    final now = DateTime.now();
    final shouldExit =
        _lastBackPressedAt != null &&
        now.difference(_lastBackPressedAt!) <= const Duration(seconds: 3);

    if (shouldExit) {
      await SystemNavigator.pop();
      return;
    }

    _lastBackPressedAt = now;
    _showSnackBar('한번 더 누르면 종료됩니다');
  }

  bool _isHomeUrl(String? url) {
    final uri = url == null ? null : Uri.tryParse(url);
    if (uri == null) return false;

    final targetUri = Uri.parse(MainWebView.targetUrl);
    final isSameHost = uri.host == targetUri.host;
    final isHomePath = uri.path.isEmpty || uri.path == '/';
    return isSameHost && isHomePath;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clearNativeAuthWatchdog();
    _purchaseSubscription?.cancel();
    _appLinkSubscription?.cancel();
    _iapDeliveryRetryTimer?.cancel();
    _iapUserRestoreFeedbackTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final requiredUpdate = _requiredAppUpdate;
    final topInset = Platform.isAndroid
        ? 0.0
        : MediaQuery.viewPaddingOf(context).top;
    if (requiredUpdate != null) {
      return Scaffold(
        backgroundColor: const Color(0xFFF9F8F6),
        body: _RequiredUpdateScreen(
          update: requiredUpdate,
          isChecking: _isCheckingRequiredUpdate,
          onUpdatePressed: () => unawaited(_openRequiredUpdateStore()),
          onRetryPressed: () => unawaited(_refreshRequiredUpdateStatus()),
        ),
      );
    }

    if (controller == null) {
      return const Scaffold(
        backgroundColor: Color(0xFFF9F8F6),
        body: _AppSplashScreen(),
      );
    }

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, dynamic result) async {
        if (didPop) return;
        await _handleBackPressed(controller);
      },
      child: Scaffold(
        backgroundColor: const Color(0xFFF9F8F6),
        body: Stack(
          children: [
            Positioned(
              top: topInset,
              left: 0,
              right: 0,
              bottom: 0,
              child: Offstage(
                offstage: _showNativeLogin,
                child: AbsorbPointer(
                  absorbing: _isNativeDialogVisible,
                  child: WebViewWidget(controller: controller),
                ),
              ),
            ),
            if (_showNativeLogin)
              _isCompletingNativeAuth
                  ? const _NativeAuthCompletionScreen()
                  : _NativeLoginScreen(
                      isLoading: _authInProgress,
                      showEmailForm: _isWebEmailLoginVisible,
                      showKakaoLogin: _canUseKakaoLogin,
                      showAppleLogin: Platform.isIOS || Platform.isAndroid,
                      showGoogleLogin: _nativeCapabilities
                          .supportsLoginProvider('google'),
                      onKakaoPressed: _startKakaoLogin,
                      onApplePressed: _startAppleNativeLogin,
                      onGooglePressed: _startGoogleLogin,
                      onEmailPressed: _showEmailLoginWebView,
                      onEmailBackPressed: _showNativeLoginOptions,
                      onEmailSubmitted: _startNativeEmailAuth,
                      onAboutPressed: () =>
                          unawaited(_openNativeLoginInfoPage('/legal/about')),
                      onPrivacyPressed: () =>
                          unawaited(_openNativeLoginInfoPage('/legal/privacy')),
                      onTermsPressed: () =>
                          unawaited(_openNativeLoginInfoPage('/legal/terms')),
                    ),
            Positioned(
              top: topInset,
              left: 0,
              right: 0,
              child: _WebLoadProgressBar(
                visible: _hasRenderedFirstPage && _isWebPageLoading,
                progress: _webPageLoadProgress,
              ),
            ),
            Positioned.fill(
              child: IgnorePointer(
                ignoring: _hasRenderedFirstPage,
                child: AnimatedOpacity(
                  opacity: _hasRenderedFirstPage ? 0 : 1,
                  duration: const Duration(milliseconds: 320),
                  curve: Curves.easeOutCubic,
                  child: const _AppSplashScreen(),
                ),
              ),
            ),
            if (_tutorialStateLoaded && _showTutorial && _hasRenderedFirstPage)
              Positioned.fill(
                child: _GijilaiTutorialOverlay(
                  onDone: () => unawaited(_completeTutorial()),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _RequiredUpdateScreen extends StatelessWidget {
  const _RequiredUpdateScreen({
    required this.update,
    required this.isChecking,
    required this.onUpdatePressed,
    required this.onRetryPressed,
  });

  final _RequiredAppUpdate update;
  final bool isChecking;
  final VoidCallback onUpdatePressed;
  final VoidCallback onRetryPressed;

  static const _primary = Color(0xFF2F4F3E);
  static const _textMain = Color(0xFF26382F);
  static const _textSub = Color(0xFF68756F);

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(color: Color(0xFFF9F8F6)),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 28),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Spacer(flex: 3),
              Align(
                child: Container(
                  width: 96,
                  height: 96,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(28),
                    boxShadow: [
                      BoxShadow(
                        color: _primary.withValues(alpha: 0.16),
                        blurRadius: 34,
                        offset: const Offset(0, 18),
                      ),
                    ],
                  ),
                  child: Image.asset(
                    'assets/gijilai_icon.png',
                    fit: BoxFit.cover,
                  ),
                ),
              ),
              const SizedBox(height: 30),
              Text(
                update.title,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: _primary,
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                  height: 1.25,
                  letterSpacing: 0,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                update.message,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: _textSub,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  height: 1.55,
                  letterSpacing: 0,
                ),
              ),
              const SizedBox(height: 34),
              SizedBox(
                height: 52,
                child: FilledButton(
                  onPressed: onUpdatePressed,
                  style: FilledButton.styleFrom(
                    backgroundColor: _primary,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                    textStyle: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0,
                    ),
                  ),
                  child: const Text('업데이트하기'),
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                height: 46,
                child: OutlinedButton(
                  onPressed: isChecking ? null : onRetryPressed,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: _primary,
                    disabledForegroundColor: _textSub.withValues(alpha: 0.6),
                    side: BorderSide(
                      color: const Color(
                        0xFFD8D3C7,
                      ).withValues(alpha: isChecking ? 0.5 : 1),
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                    textStyle: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0,
                    ),
                  ),
                  child: isChecking
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(_textSub),
                          ),
                        )
                      : const Text('다시 확인'),
                ),
              ),
              const Spacer(flex: 4),
              Text(
                '현재 버전은 지원이 종료되었습니다.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: _textMain.withValues(alpha: 0.42),
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0,
                ),
              ),
              const SizedBox(height: 18),
            ],
          ),
        ),
      ),
    );
  }
}

class _WebLoadProgressBar extends StatelessWidget {
  const _WebLoadProgressBar({required this.visible, required this.progress});

  final bool visible;
  final int progress;

  @override
  Widget build(BuildContext context) {
    final normalizedProgress = progress <= 0
        ? 0.08
        : (progress.clamp(8, 100) / 100).toDouble();

    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOutCubic,
        child: SizedBox(
          height: 3,
          child: LinearProgressIndicator(
            value: normalizedProgress,
            minHeight: 3,
            backgroundColor: const Color(0xFFE8E4D9),
            valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF2F4F3E)),
          ),
        ),
      ),
    );
  }
}

class _AppSplashScreen extends StatelessWidget {
  const _AppSplashScreen();

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(color: Color(0xFFF9F8F6)),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Stack(
            children: [
              // 로고 + 브랜드를 화면 세로 중앙에 배치한다(iOS LaunchScreen.storyboard와 동일,
              // 로고 중심이 화면 중앙보다 약간 위). 콜드 스타트 시 OS 네이티브 런치스크린의
              // 로고 위치와 일치시켜, 네이티브→Flutter 스플래시 전환에서 로고가 점프하지 않게 한다.
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 112,
                      height: 112,
                      clipBehavior: Clip.antiAlias,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(32),
                        boxShadow: [
                          BoxShadow(
                            color: const Color(
                              0xFF2F4F3E,
                            ).withValues(alpha: 0.14),
                            blurRadius: 34,
                            offset: const Offset(0, 18),
                          ),
                        ],
                      ),
                      child: Image.asset(
                        'assets/gijilai_icon.png',
                        fit: BoxFit.cover,
                      ),
                    ),
                    const SizedBox(height: 26),
                    const Text(
                      '기질아이',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Color(0xFF2F4F3E),
                        fontSize: 28,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0,
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '아이를 이해하는 따뜻한 시작',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Color(0xFF6E7A75),
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0,
                      ),
                    ),
                  ],
                ),
              ),
              // 로딩 진행바 — 중앙 로고 그룹 아래 하단 영역
              Align(
                alignment: const Alignment(0, 0.5),
                child: SizedBox(
                  width: 132,
                  height: 4,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: const Color(0xFF2F4F3E).withValues(alpha: 0.10),
                      ),
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(begin: 0.18, end: 0.82),
                        duration: const Duration(milliseconds: 1200),
                        curve: Curves.easeOutCubic,
                        builder: (context, value, child) {
                          return Align(
                            alignment: Alignment.centerLeft,
                            child: FractionallySizedBox(
                              widthFactor: value,
                              heightFactor: 1,
                              child: child,
                            ),
                          );
                        },
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: const Color(0xFFE5A150),
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GijilaiTutorialOverlay extends StatefulWidget {
  const _GijilaiTutorialOverlay({required this.onDone});

  final VoidCallback onDone;

  @override
  State<_GijilaiTutorialOverlay> createState() =>
      _GijilaiTutorialOverlayState();
}

class _GijilaiTutorialOverlayState extends State<_GijilaiTutorialOverlay> {
  static const _primary = Color(0xFF2F4F3E);
  static const _accent = Color(0xFFE5A150);
  static const _surface = Color(0xFFFFFCF5);
  static const _background = Color(0xFFF9F8F6);
  static const _textMain = Color(0xFF26382F);
  static const _textSub = Color(0xFF68756F);

  final PageController _pageController = PageController();
  int _index = 0;

  static const _pages = [
    _GijilaiTutorialPage(
      icon: Icons.psychology_alt_outlined,
      title: '아이를 먼저 이해해요',
      body: '몇 가지 질문으로 아이의 기질 흐름을 정리하고, 성격을 단정하지 않도록 따뜻한 언어로 풀어드려요.',
    ),
    _GijilaiTutorialPage(
      icon: Icons.tips_and_updates_outlined,
      title: '결과는 바로 실천으로 이어져요',
      body: '분석에서 끝나지 않고 오늘 해볼 말, 피해야 할 반응, 일주일 실천 가이드를 함께 확인해요.',
    ),
    _GijilaiTutorialPage(
      icon: Icons.favorite_border_rounded,
      title: '부모의 부담도 줄여요',
      body: '알림과 공유 기능을 활용해 중요한 순간을 놓치지 않고, 함께 돌보는 사람과 같은 방향을 맞출 수 있어요.',
    ),
  ];

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _goNext() {
    if (_index == _pages.length - 1) {
      widget.onDone();
      return;
    }
    _pageController.nextPage(
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isLast = _index == _pages.length - 1;

    return Material(
      color: _background,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 18, 24, 24),
          child: Column(
            children: [
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: widget.onDone,
                  style: TextButton.styleFrom(
                    foregroundColor: _textSub,
                    textStyle: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0,
                    ),
                  ),
                  child: const Text('건너뛰기'),
                ),
              ),
              Expanded(
                child: PageView.builder(
                  controller: _pageController,
                  onPageChanged: (value) => setState(() => _index = value),
                  itemCount: _pages.length,
                  itemBuilder: (context, pageIndex) {
                    final page = _pages[pageIndex];
                    return Column(
                      children: [
                        const Spacer(),
                        Container(
                          width: 132,
                          height: 132,
                          decoration: BoxDecoration(
                            color: _surface,
                            borderRadius: BorderRadius.circular(34),
                            boxShadow: [
                              BoxShadow(
                                color: _primary.withValues(alpha: 0.13),
                                blurRadius: 34,
                                offset: const Offset(0, 18),
                              ),
                            ],
                          ),
                          child: Icon(page.icon, color: _primary, size: 62),
                        ),
                        const SizedBox(height: 34),
                        Text(
                          page.title,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: _textMain,
                            fontSize: 27,
                            fontWeight: FontWeight.w900,
                            height: 1.22,
                            letterSpacing: 0,
                          ),
                        ),
                        const SizedBox(height: 14),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 320),
                          child: Text(
                            page.body,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: _textSub,
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              height: 1.58,
                              letterSpacing: 0,
                            ),
                          ),
                        ),
                        const Spacer(),
                      ],
                    );
                  },
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: List.generate(_pages.length, (dotIndex) {
                  final selected = dotIndex == _index;
                  return AnimatedContainer(
                    duration: const Duration(milliseconds: 180),
                    curve: Curves.easeOutCubic,
                    width: selected ? 22 : 8,
                    height: 8,
                    margin: const EdgeInsets.symmetric(horizontal: 4),
                    decoration: BoxDecoration(
                      color: selected
                          ? _primary
                          : _primary.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(99),
                    ),
                  );
                }),
              ),
              const SizedBox(height: 24),
              SizedBox(
                width: double.infinity,
                height: 54,
                child: FilledButton(
                  onPressed: _goNext,
                  style: FilledButton.styleFrom(
                    backgroundColor: _primary,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    textStyle: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 0,
                    ),
                  ),
                  child: Text(isLast ? '기질아이 시작하기' : '다음'),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '진단은 아이를 평가하기보다 이해하기 위한 출발점이에요.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: _accent.withValues(alpha: 0.92),
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  height: 1.35,
                  letterSpacing: 0,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GijilaiTutorialPage {
  const _GijilaiTutorialPage({
    required this.icon,
    required this.title,
    required this.body,
  });

  final IconData icon;
  final String title;
  final String body;
}

class _AppWebDialog extends StatelessWidget {
  const _AppWebDialog({
    required this.message,
    required this.actions,
    this.content,
  });

  final String message;
  final Widget? content;
  final List<Widget> actions;

  static const _primary = Color(0xFF2F4F3E);
  static const _textMain = Color(0xFF26382F);
  static const _textSub = Color(0xFF6E7A75);

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: const Color(0xFFFBFAF6),
          borderRadius: BorderRadius.circular(28),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.18),
              blurRadius: 30,
              offset: const Offset(0, 16),
            ),
          ],
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 18, 18, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: _primary.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(
                      Icons.info_outline_rounded,
                      color: _primary,
                      size: 21,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        message,
                        style: const TextStyle(
                          color: _textMain,
                          fontSize: 16,
                          height: 1.38,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (content != null) ...[
                const SizedBox(height: 16),
                DefaultTextStyle.merge(
                  style: const TextStyle(color: _textSub),
                  child: content!,
                ),
              ],
              const SizedBox(height: 18),
              Row(
                children: [
                  for (int index = 0; index < actions.length; index++) ...[
                    if (index > 0) const SizedBox(width: 10),
                    Expanded(child: actions[index]),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AppDialogButton extends StatelessWidget {
  const _AppDialogButton({
    required this.label,
    required this.onPressed,
    this.isPrimary = false,
  });

  final String label;
  final VoidCallback onPressed;
  final bool isPrimary;

  static const _primary = Color(0xFF2F4F3E);
  static const _textSub = Color(0xFF6E7A75);

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 46,
      child: FilledButton(
        onPressed: () {
          unawaited(HapticFeedback.lightImpact());
          onPressed();
        },
        style: FilledButton.styleFrom(
          backgroundColor: isPrimary ? _primary : const Color(0xFFF0EDE5),
          foregroundColor: isPrimary ? Colors.white : _textSub,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          textStyle: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w800,
            letterSpacing: 0,
          ),
        ),
        child: Text(label),
      ),
    );
  }
}

class _NativeEmailAuthOutcome {
  const _NativeEmailAuthOutcome({required this.message});

  final String? message;
}

typedef _NativeEmailAuthSubmit =
    Future<_NativeEmailAuthOutcome> Function({
      required String email,
      required String password,
      required bool isSignUp,
    });

class _NativeLoginScreen extends StatefulWidget {
  const _NativeLoginScreen({
    required this.isLoading,
    required this.showEmailForm,
    required this.showKakaoLogin,
    required this.showAppleLogin,
    required this.showGoogleLogin,
    required this.onKakaoPressed,
    required this.onApplePressed,
    required this.onGooglePressed,
    required this.onEmailPressed,
    required this.onEmailBackPressed,
    required this.onEmailSubmitted,
    required this.onAboutPressed,
    required this.onPrivacyPressed,
    required this.onTermsPressed,
  });

  final bool isLoading;
  final bool showEmailForm;
  final bool showKakaoLogin;
  final bool showAppleLogin;
  final bool showGoogleLogin;
  final VoidCallback onKakaoPressed;
  final VoidCallback onApplePressed;
  final VoidCallback onGooglePressed;
  final VoidCallback onEmailPressed;
  final VoidCallback onEmailBackPressed;
  final _NativeEmailAuthSubmit onEmailSubmitted;
  final VoidCallback onAboutPressed;
  final VoidCallback onPrivacyPressed;
  final VoidCallback onTermsPressed;

  static const _primary = Color(0xFF2F4F3E);
  static const _textMain = Color(0xFF26382F);
  static const _textSub = Color(0xFF7B847E);

  @override
  State<_NativeLoginScreen> createState() => _NativeLoginScreenState();
}

class _NativeLoginScreenState extends State<_NativeLoginScreen> {
  final TextEditingController _emailController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  bool _isSignUp = false;
  String? _emailError;
  String? _emailMessage;

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFFFBFAF6),
      child: SafeArea(
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 180),
          child: widget.showEmailForm
              ? _buildEmailForm(context)
              : _buildProviderOptions(context),
        ),
      ),
    );
  }

  Widget _buildProviderOptions(BuildContext context) {
    return LayoutBuilder(
      key: const ValueKey('native-login-options'),
      builder: (context, constraints) {
        final compact = constraints.maxHeight < 760;
        return SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(28, compact ? 20 : 42, 28, 24),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight - 66),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _LoginBrandMark.large(),
                SizedBox(height: compact ? 20 : 28),
                const Text(
                  '기질아이',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: _NativeLoginScreen._textMain,
                    fontSize: 30,
                    height: 1.15,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 0,
                  ),
                ),
                const SizedBox(height: 10),
                const Text(
                  '아이의 타고난 기질을 이해하고\n우리 가족에게 맞는 대화를 찾아보세요.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: _NativeLoginScreen._textSub,
                    fontSize: 15,
                    height: 1.55,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0,
                  ),
                ),
                SizedBox(height: compact ? 26 : 58),
                if (widget.showKakaoLogin) ...[
                  _LoginButton(
                    label: '카카오톡으로 계속하기',
                    backgroundColor: const Color(0xFFFEE500),
                    foregroundColor: const Color(0xFF191919),
                    enabled: !widget.isLoading,
                    icon: const _KakaoLoginSymbol(size: 20),
                    onPressed: widget.onKakaoPressed,
                  ),
                  const SizedBox(height: 12),
                ],
                if (widget.showAppleLogin) ...[
                  _LoginButton(
                    label: 'Apple로 계속하기',
                    backgroundColor: const Color(0xFF111111),
                    foregroundColor: Colors.white,
                    enabled: !widget.isLoading,
                    icon: const Icon(
                      Icons.apple,
                      size: 20,
                      color: Colors.white,
                    ),
                    onPressed: widget.onApplePressed,
                  ),
                  const SizedBox(height: 12),
                ],
                if (widget.showGoogleLogin)
                  _LoginButton(
                    label: '구글로 계속하기',
                    backgroundColor: Colors.white,
                    foregroundColor: _NativeLoginScreen._textMain,
                    borderColor: const Color(0xFFE6E2D8),
                    enabled: !widget.isLoading,
                    icon: const _GoogleLoginSymbol(size: 20),
                    onPressed: widget.onGooglePressed,
                  ),
                if (widget.isLoading) ...[
                  const SizedBox(height: 18),
                  const SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: _NativeLoginScreen._primary,
                    ),
                  ),
                ],
                const SizedBox(height: 28),
                TextButton(
                  onPressed: widget.isLoading
                      ? null
                      : () {
                          unawaited(HapticFeedback.lightImpact());
                          widget.onEmailPressed();
                        },
                  child: const Text(
                    '이메일로 로그인/회원가입',
                    style: TextStyle(
                      color: _NativeLoginScreen._textSub,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                _LoginInfoLinks(
                  enabled: !widget.isLoading,
                  onAboutPressed: widget.onAboutPressed,
                  onPrivacyPressed: widget.onPrivacyPressed,
                  onTermsPressed: widget.onTermsPressed,
                ),
                const SizedBox(height: 10),
                const Text(
                  '로그인하면 이용약관과 개인정보처리방침에 동의하게 됩니다.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Color(0xFF9A9F99),
                    fontSize: 12,
                    height: 1.4,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildEmailForm(BuildContext context) {
    return LayoutBuilder(
      key: const ValueKey('native-email-form'),
      builder: (context, constraints) {
        final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
        final compact = constraints.maxHeight < 760;
        final contentMinHeight = max(
          0.0,
          constraints.maxHeight - (compact ? 72 : 82),
        );

        return Padding(
          padding: EdgeInsets.fromLTRB(28, compact ? 8 : 12, 28, 0),
          child: Column(
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: IconButton.filledTonal(
                  onPressed: widget.isLoading
                      ? null
                      : () {
                          unawaited(HapticFeedback.lightImpact());
                          widget.onEmailBackPressed();
                        },
                  icon: const Icon(Icons.arrow_back_rounded),
                  tooltip: '로그인 수단',
                  style: IconButton.styleFrom(
                    backgroundColor: const Color(0xFFEDEFEA),
                    foregroundColor: _NativeLoginScreen._primary,
                  ),
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: EdgeInsets.fromLTRB(
                    0,
                    compact ? 10 : 18,
                    0,
                    24 + bottomInset,
                  ),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: contentMinHeight),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        _LoginBrandMark.small(),
                        const SizedBox(height: 18),
                        const Text(
                          '이메일로 시작하기',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: _NativeLoginScreen._textMain,
                            fontSize: 26,
                            height: 1.2,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 0,
                          ),
                        ),
                        const SizedBox(height: 24),
                        _EmailModeToggle(
                          isSignUp: _isSignUp,
                          enabled: !widget.isLoading,
                          onChanged: (value) {
                            setState(() {
                              _isSignUp = value;
                              _emailError = null;
                              _emailMessage = null;
                            });
                          },
                        ),
                        const SizedBox(height: 14),
                        _NativeTextField(
                          controller: _emailController,
                          enabled: !widget.isLoading,
                          keyboardType: TextInputType.emailAddress,
                          autofillHints: const [AutofillHints.email],
                          label: '이메일',
                          icon: Icons.mail_outline_rounded,
                        ),
                        const SizedBox(height: 12),
                        _NativeTextField(
                          controller: _passwordController,
                          enabled: !widget.isLoading,
                          obscureText: true,
                          autofillHints: const [AutofillHints.password],
                          label: '비밀번호',
                          icon: Icons.lock_outline_rounded,
                        ),
                        if (_emailError != null) ...[
                          const SizedBox(height: 12),
                          Text(
                            _emailError!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Color(0xFFD32F2F),
                              fontSize: 12,
                              height: 1.35,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                        if (_emailMessage != null) ...[
                          const SizedBox(height: 12),
                          Text(
                            _emailMessage!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: _NativeLoginScreen._primary,
                              fontSize: 12,
                              height: 1.35,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                        const SizedBox(height: 18),
                        _LoginButton(
                          label: widget.isLoading
                              ? (_isSignUp ? '가입 중' : '로그인 중')
                              : (_isSignUp ? '회원가입' : '로그인'),
                          backgroundColor: const Color(0xFF1F2B3A),
                          foregroundColor: Colors.white,
                          enabled: !widget.isLoading,
                          icon: widget.isLoading
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2.2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(
                                  Icons.arrow_forward_rounded,
                                  size: 20,
                                  color: Colors.white,
                                ),
                          onPressed: _submitEmailAuth,
                        ),
                        const SizedBox(height: 20),
                        _LoginInfoLinks(
                          enabled: !widget.isLoading,
                          onAboutPressed: widget.onAboutPressed,
                          onPrivacyPressed: widget.onPrivacyPressed,
                          onTermsPressed: widget.onTermsPressed,
                        ),
                        const SizedBox(height: 10),
                        const Text(
                          '로그인하면 이용약관과 개인정보처리방침에 동의하게 됩니다.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Color(0xFF9A9F99),
                            fontSize: 12,
                            height: 1.4,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _submitEmailAuth() async {
    FocusScope.of(context).unfocus();
    setState(() {
      _emailError = null;
      _emailMessage = null;
    });

    try {
      final outcome = await widget.onEmailSubmitted(
        email: _emailController.text,
        password: _passwordController.text,
        isSignUp: _isSignUp,
      );
      if (!mounted) return;
      if (outcome.message != null) {
        setState(() {
          _emailMessage = outcome.message;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _emailError = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }
}

class _NativeAuthCompletionScreen extends StatelessWidget {
  const _NativeAuthCompletionScreen();

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFFFBFAF6),
      child: SafeArea(
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _LoginBrandMark.small(),
              const SizedBox(height: 22),
              const Text(
                '로그인 중',
                style: TextStyle(
                  color: _NativeLoginScreen._textMain,
                  fontSize: 20,
                  height: 1.2,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 0,
                ),
              ),
              const SizedBox(height: 18),
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 2.6,
                  color: _NativeLoginScreen._primary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LoginBrandMark extends StatelessWidget {
  const _LoginBrandMark._({required this.size, required this.radius});

  factory _LoginBrandMark.large() {
    return const _LoginBrandMark._(size: 76, radius: 22);
  }

  factory _LoginBrandMark.small() {
    return const _LoginBrandMark._(size: 56, radius: 18);
  }

  final double size;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: _NativeLoginScreen._primary,
        borderRadius: BorderRadius.circular(radius),
        boxShadow: [
          BoxShadow(
            color: _NativeLoginScreen._primary.withValues(alpha: 0.18),
            blurRadius: 24,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: Icon(
        Icons.favorite_border_rounded,
        color: const Color(0xFFEFE5BE),
        size: size * 0.5,
      ),
    );
  }
}

class _LoginInfoLinks extends StatelessWidget {
  const _LoginInfoLinks({
    required this.enabled,
    required this.onAboutPressed,
    required this.onPrivacyPressed,
    required this.onTermsPressed,
  });

  final bool enabled;
  final VoidCallback onAboutPressed;
  final VoidCallback onPrivacyPressed;
  final VoidCallback onTermsPressed;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 4,
      runSpacing: 0,
      children: [
        _LoginTextLink(
          label: '기질아이 알아보기',
          enabled: enabled,
          onPressed: onAboutPressed,
        ),
        const _LoginLinkDivider(),
        _LoginTextLink(
          label: '개인정보처리방침',
          enabled: enabled,
          onPressed: onPrivacyPressed,
        ),
        const _LoginLinkDivider(),
        _LoginTextLink(
          label: '이용약관',
          enabled: enabled,
          onPressed: onTermsPressed,
        ),
      ],
    );
  }
}

class _LoginTextLink extends StatelessWidget {
  const _LoginTextLink({
    required this.label,
    required this.enabled,
    required this.onPressed,
  });

  final String label;
  final bool enabled;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: enabled ? onPressed : null,
      style: TextButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        minimumSize: const Size(0, 34),
        padding: const EdgeInsets.symmetric(horizontal: 6),
        foregroundColor: _NativeLoginScreen._primary,
        disabledForegroundColor: const Color(0xFFB7BDB7),
        textStyle: const TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w800,
          letterSpacing: 0,
          decoration: TextDecoration.underline,
        ),
      ),
      child: Text(label),
    );
  }
}

class _LoginLinkDivider extends StatelessWidget {
  const _LoginLinkDivider();

  @override
  Widget build(BuildContext context) {
    return const Text(
      '|',
      style: TextStyle(
        color: Color(0xFFD1D5CE),
        fontSize: 11,
        fontWeight: FontWeight.w600,
      ),
    );
  }
}

class _EmailModeToggle extends StatelessWidget {
  const _EmailModeToggle({
    required this.isSignUp,
    required this.enabled,
    required this.onChanged,
  });

  final bool isSignUp;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 54,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: const Color(0xFFEDEFEA),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        children: [
          Expanded(
            child: _EmailModeButton(
              label: '로그인',
              selected: !isSignUp,
              enabled: enabled,
              onPressed: () => onChanged(false),
            ),
          ),
          Expanded(
            child: _EmailModeButton(
              label: '회원가입',
              selected: isSignUp,
              enabled: enabled,
              onPressed: () => onChanged(true),
            ),
          ),
        ],
      ),
    );
  }
}

class _EmailModeButton extends StatelessWidget {
  const _EmailModeButton({
    required this.label,
    required this.selected,
    required this.enabled,
    required this.onPressed,
  });

  final String label;
  final bool selected;
  final bool enabled;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: enabled ? onPressed : null,
      style: TextButton.styleFrom(
        backgroundColor: selected ? Colors.white : Colors.transparent,
        foregroundColor: selected
            ? _NativeLoginScreen._textMain
            : _NativeLoginScreen._textSub,
        disabledForegroundColor: _NativeLoginScreen._textSub.withValues(
          alpha: 0.5,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        textStyle: const TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w900,
          letterSpacing: 0,
        ),
      ),
      child: Text(label),
    );
  }
}

class _NativeTextField extends StatelessWidget {
  const _NativeTextField({
    required this.controller,
    required this.enabled,
    required this.label,
    required this.icon,
    this.keyboardType,
    this.obscureText = false,
    this.autofillHints,
  });

  final TextEditingController controller;
  final bool enabled;
  final String label;
  final IconData icon;
  final TextInputType? keyboardType;
  final bool obscureText;
  final Iterable<String>? autofillHints;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      enabled: enabled,
      keyboardType: keyboardType,
      obscureText: obscureText,
      autofillHints: autofillHints,
      textInputAction: obscureText
          ? TextInputAction.done
          : TextInputAction.next,
      style: const TextStyle(
        color: _NativeLoginScreen._textMain,
        fontSize: 16,
        fontWeight: FontWeight.w700,
        letterSpacing: 0,
      ),
      decoration: InputDecoration(
        labelText: label,
        prefixIcon: Icon(icon),
        filled: true,
        fillColor: Colors.white,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 18,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: const BorderSide(color: Color(0xFFE2E3DD)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: const BorderSide(color: Color(0xFFE2E3DD)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: const BorderSide(
            color: _NativeLoginScreen._primary,
            width: 1.4,
          ),
        ),
      ),
    );
  }
}

class _KakaoLoginSymbol extends StatelessWidget {
  const _KakaoLoginSymbol({required this.size});

  final double size;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _KakaoLoginSymbolPainter(),
    );
  }
}

class _KakaoLoginSymbolPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 256, size.height / 256);

    final paint = Paint()
      ..color = const Color(0xFF000000)
      ..style = PaintingStyle.fill;

    final path = Path()
      ..moveTo(128, 36)
      ..cubicTo(70.6, 36, 24, 72.4, 24, 116.8)
      ..cubicTo(24, 145.7, 43.2, 171, 72.1, 185.4)
      ..lineTo(62.3, 221.6)
      ..cubicTo(61.5, 224.5, 64.9, 226.8, 67.4, 225.1)
      ..lineTo(109.9, 196.7)
      ..cubicTo(115.8, 197.5, 121.9, 198, 128, 198)
      ..cubicTo(185.4, 198, 232, 161.6, 232, 117.2)
      ..cubicTo(232, 72.8, 185.4, 36, 128, 36)
      ..close();

    canvas.drawPath(path, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _GoogleLoginSymbol extends StatelessWidget {
  const _GoogleLoginSymbol({required this.size});

  final double size;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _GoogleLoginSymbolPainter(),
    );
  }
}

class _GoogleLoginSymbolPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 20, size.height / 20);

    void drawPath(Path path, Color color) {
      canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..style = PaintingStyle.fill,
      );
    }

    drawPath(
      Path()
        ..moveTo(18.48, 10.2)
        ..cubicTo(18.48, 9.56, 18.42, 8.95, 18.32, 8.36)
        ..lineTo(10, 8.36)
        ..lineTo(10, 11.84)
        ..lineTo(14.76, 11.84)
        ..cubicTo(14.55, 12.96, 13.93, 13.91, 13, 14.55)
        ..lineTo(13, 16.81)
        ..lineTo(15.84, 16.81)
        ..cubicTo(17.5, 15.28, 18.48, 13.03, 18.48, 10.2)
        ..close(),
      const Color(0xFF4285F4),
    );

    drawPath(
      Path()
        ..moveTo(10, 19)
        ..cubicTo(12.38, 19, 14.38, 18.21, 15.84, 16.86)
        ..lineTo(13, 14.6)
        ..cubicTo(12.21, 15.13, 11.2, 15.44, 10, 15.44)
        ..cubicTo(7.7, 15.44, 5.75, 13.89, 5.05, 11.8)
        ..lineTo(2.1, 11.8)
        ..lineTo(2.1, 14.13)
        ..cubicTo(3.55, 17.01, 6.53, 19, 10, 19)
        ..close(),
      const Color(0xFF34A853),
    );

    drawPath(
      Path()
        ..moveTo(5.05, 11.8)
        ..cubicTo(4.87, 11.27, 4.77, 10.7, 4.77, 10.11)
        ..cubicTo(4.77, 9.52, 4.87, 8.95, 5.05, 8.42)
        ..lineTo(5.05, 6.09)
        ..lineTo(2.1, 6.09)
        ..cubicTo(1.5, 7.28, 1.16, 8.62, 1.16, 10.11)
        ..cubicTo(1.16, 11.6, 1.5, 12.94, 2.1, 14.13)
        ..lineTo(5.05, 11.8)
        ..close(),
      const Color(0xFFFBBC05),
    );

    drawPath(
      Path()
        ..moveTo(10, 4.77)
        ..cubicTo(11.29, 4.77, 12.45, 5.21, 13.36, 6.08)
        ..lineTo(15.88, 3.56)
        ..cubicTo(14.37, 2.15, 12.37, 1.29, 10, 1.29)
        ..cubicTo(6.53, 1.29, 3.55, 3.28, 2.1, 6.16)
        ..lineTo(5.05, 8.49)
        ..cubicTo(5.75, 6.32, 7.7, 4.77, 10, 4.77)
        ..close(),
      const Color(0xFFEA4335),
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _LoginButton extends StatelessWidget {
  const _LoginButton({
    required this.label,
    required this.backgroundColor,
    required this.foregroundColor,
    required this.icon,
    required this.onPressed,
    this.borderColor,
    this.enabled = true,
  });

  final String label;
  final Color backgroundColor;
  final Color foregroundColor;
  final Color? borderColor;
  final Widget icon;
  final VoidCallback onPressed;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      height: 56,
      child: FilledButton(
        onPressed: enabled
            ? () {
                unawaited(HapticFeedback.lightImpact());
                onPressed();
              }
            : null,
        style: FilledButton.styleFrom(
          backgroundColor: backgroundColor,
          foregroundColor: foregroundColor,
          disabledBackgroundColor: backgroundColor.withValues(alpha: 0.55),
          disabledForegroundColor: foregroundColor.withValues(alpha: 0.55),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: borderColor ?? Colors.transparent),
          ),
          elevation: 0,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(width: 24, height: 24, child: Center(child: icon)),
            const SizedBox(width: 10),
            Text(
              label,
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                letterSpacing: 0,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
