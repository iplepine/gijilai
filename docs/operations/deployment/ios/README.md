<!-- COMMIT_STATUS START -->
> **커밋 상태**
> - 기준 커밋: `b85fb2cab7e544695f33c04ea899c9ed6ba5723f` (`release/ios-1.0.13-push`)
> - 최근 커밋: `b85fb2cab7e5` release(ios): v1.0.13+39 with push notifications enabled, submitted for App Store review
> - 커밋 일시: `2026-12-12T23:24:22+09:00`
> - 워킹트리: `clean`
> - 문서 갱신: `2026-12-12 23:24:22 +0900`
<!-- COMMIT_STATUS END -->

# iOS 배포 설정 재사용

기질아이 iOS TestFlight/App Store 업로드는 App Store Connect API Key를 사용한다. API Key는 Apple Developer 계정/조직 단위 키이므로, 같은 팀의 다른 프로젝트에서 쓰는 키를 재사용할 수 있다.

## 원칙

- `.p8` 키 파일과 키 본문이 포함된 JSON은 저장소에 커밋하지 않는다.
- 저장소에는 키 위치, 생성 절차, 업로드 명령만 문서화한다.
- 임시 업로드용 JSON은 `/tmp`에 만들고 업로드 후 삭제한다.
- APNs 푸시 키와 App Store Connect API Key를 혼동하지 않는다. TestFlight 업로드에는 App Store Connect API Key가 필요하다.

## 현재 재사용 가능한 로컬 키

`nodtry` 프로젝트의 App Store Connect API Key를 같은 Apple Developer 팀에서 재사용한다.

```text
/Users/basil/Projects/flutter/nodtry/ios/fastlane/api_key.json
/Users/basil/Projects/flutter/nodtry/ios/fastlane/AuthKey_*.p8
```

`api_key.json`은 `key_id`, `issuer_id`, `key_filepath`만 담고 있다. `fastlane run upload_to_testflight api_key_path:`는 키 본문 필드(`key`)가 있는 JSON을 요구하므로, 업로드 전에 아래 방식으로 임시 JSON을 생성한다.

## TestFlight 업로드 절차

현재 `fastlane ios deploy_testflight` / `fastlane ios deploy_appstore` lane은 아래 순서로 App Store Connect API Key를 찾는다.

1. `APP_STORE_CONNECT_API_KEY_PATH` 환경변수
2. `/tmp/gijilai_app_store_connect_api_key.json`
3. `nodtry` 프로젝트의 `/Users/basil/Projects/flutter/nodtry/ios/fastlane/api_key.json` + `.p8` 키를 읽어 임시 JSON 자동 생성

즉, 같은 머신에서 `nodtry` 키가 이미 있으면 별도 Fastlane 수정 없이 lane 자체로 업로드를 시도할 수 있다.

1. IPA를 먼저 만든다.

```sh
cd /Users/basil/Projects/gijilai/gijilai_app
flutter build ipa --release --export-options-plist=ios/ExportOptions.plist
```

2. `nodtry` 키 설정에서 fastlane 업로드용 임시 JSON을 만든다.

```sh
ruby -rjson -e '
ios_dir = "/Users/basil/Projects/flutter/nodtry/ios"
src = File.join(ios_dir, "fastlane/api_key.json")
cfg = JSON.parse(File.read(src))
key_path = File.expand_path(cfg.fetch("key_filepath"), ios_dir)
out = {
  "key_id" => cfg.fetch("key_id"),
  "issuer_id" => cfg.fetch("issuer_id"),
  "key" => File.read(key_path)
}
File.write("/tmp/gijilai_app_store_connect_api_key.json", JSON.generate(out))
File.chmod(0600, "/tmp/gijilai_app_store_connect_api_key.json")
'
```

3. 생성된 IPA를 TestFlight에 업로드한다.

```sh
fastlane run upload_to_testflight \
  ipa:build/ios/ipa/gijilai.ipa \
  api_key_path:/tmp/gijilai_app_store_connect_api_key.json \
  skip_waiting_for_build_processing:true
```

4. 임시 JSON을 삭제한다.

```sh
rm -f /tmp/gijilai_app_store_connect_api_key.json
```

## Xcode에 Apple 계정이 없을 때 (API 키로 서명해 빌드)

`flutter build ipa`(=`fastlane ios build`)는 Xcode에 로그인된 Apple 계정으로 자동 서명한다. 계정이 없거나, 앱 ID 기능을 바꿔
프로비저닝 프로파일을 새로 만들어야 하면 `No Accounts` / `Provisioning profile … doesn't include …`로 멈춘다(2026-12-12, 푸시 기능 추가 때).
이때는 App Store Connect API 키로 서명한다.

```sh
cd gijilai_app
flutter build ios --release --no-codesign --dart-define=GOOGLE_WEB_CLIENT_ID=… --dart-define=GOOGLE_IOS_CLIENT_ID=…   # 값은 fastlane/Fastfile 상단
AUTH="-allowProvisioningUpdates -authenticationKeyPath <AuthKey_XXXX.p8 절대 경로> -authenticationKeyID <key_id> -authenticationKeyIssuerID <issuer_id>"
xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -configuration Release -destination 'generic/platform=iOS' \
  -archivePath build/ios/archive/Runner.xcarchive archive $AUTH
xcodebuild -exportArchive -archivePath build/ios/archive/Runner.xcarchive \
  -exportOptionsPlist ios/ExportOptions.plist -exportPath build/ios/ipa $AUTH
fastlane ios deploy_appstore_prebuilt    # build/ios/ipa/gijilai.ipa 를 다시 빌드하지 않고 제출
```

- `key_id`·`issuer_id`·키 경로는 `fastlane/app_store_connect_api_key.json`에 있다(커밋하지 않는 파일).
- 올리기 전에 서명 권한을 확인한다: `codesign -d --entitlements :- Payload/gijilai.app` 에 `aps-environment = production`.
- **새로 받은 폴더(워크트리 포함)에서는 아카이브가 `[firebase_crashlytics] Crashlytics Upload Symbols` 단계에서 실패한다.**
  빌드 단계가 `$PODS_ROOT/FirebaseCrashlytics/upload-symbols`를 부르는데, Firebase가 SwiftPM으로 옮겨진 뒤로 `pod install`이 이 파일을 만들지 않는다.
  기존 작업 폴더에는 예전 `ios/Pods/FirebaseCrashlytics/`가 남아 있어 통과한다. 임시 방편은 그 폴더의 `upload-symbols`, `run`을 복사하는 것이고,
  근본 수정(빌드 단계 경로를 SwiftPM 위치로 변경)은 아직 하지 않았다.
- altool이 `UPLOAD SUCCEEDED with no errors`를 찍고도 `CDUploaderStateInfoResumeFilePath` 오류로 fastlane이 멈추면, Apple의 빌드 처리(5~15분)를 기다린 뒤 `fastlane ios submit_uploaded`로 제출만 한다. 처리 전에는 `Build number: N does not exist`가 난다.
- 제출이 `missing a required attribute … 'socialMedia'`처럼 막히면 App Store Connect › 앱 정보 › 연령 등급 설문에 새 질문이 생긴 것이다. 설문을 채우고 다시 제출한다.
- 배포 전 `fastlane deliver download_metadata`로 스토어의 현재 메타데이터를 받아 `fastlane/metadata/ios`와 비교한다. 다르면 lane이 스토어 문구를 저장소 값으로 덮어쓴다.

## 참고

- iOS 시뮬레이터 `Debug` 실행에서 결제 UX만 확인할 때는 `--dart-define=GIJILAI_ENABLE_IOS_IAP_FALLBACK=true`를 넘긴다. 이 모드에서는 앱이 `gijilai_app/ios/Runner/Configuration.storekit`으로 로컬 StoreKit 테스트를 시도하고, Flutter `in_app_purchase` 조합에서 시뮬레이터 상품 조회가 비면 네이티브 테스트 다이얼로그(`성공/실패/취소`)로 결제 로딩/결과 플로우를 계속 확인할 수 있다.
- `Runner Local StoreKit` 스킴도 계속 유지한다. 이 스킴은 Xcode Launch Action에 같은 `.storekit` 파일을 연결하므로, 수동 StoreKit 설정이 필요한 디버깅이나 Xcode UI 기반 시나리오 재현에 사용할 수 있다.
- 실제 샌드박스/스토어 상품 테스트를 실기기에서 할 때는 기본 `Runner`를 실기기 대상으로 실행한다. App Store Connect에서 첫 구독 상품이 `심사 대기 중`이면 실제 스토어 상품 조회와 결제 검증은 통과하지 않을 수 있다. 시뮬레이터 fallback은 앱 내부 UX 검증용이며, 실제 영수증 검증과 구독 상태 동기화는 구독 상품이 앱 버전과 함께 승인된 뒤 실기기 샌드박스로 별도 확인해야 한다.
- 현재 iOS 릴리스는 `TARGETED_DEVICE_FAMILY = 1`인 iPhone only 타깃으로 제출한다. App Store Connect에 iPad 탭이 보였다면, iPad 지원 제거 후 새 빌드를 다시 업로드해야 반영된다.
- `fastlane ios deploy_testflight` lane은 App Store Connect API Key를 자동 탐색해서 `upload_to_testflight`에 전달한다. 키를 못 찾으면 명확한 에러로 중단된다.
- `fastlane ios deploy_appstore` lane은 `fastlane/screenshots/ios`에 스크린샷이 없으면 스크린샷 업로드를 건너뛴다. 첫 제출이거나 App Store Connect에 스크린샷이 아직 없다면 별도로 준비해야 한다.
- `fastlane ios deploy_appstore` lane은 URL 메타데이터를 `fastlane/metadata/ios/*/{privacy,support,marketing}_url.txt`에서 읽는다. App Store Connect API Key 배포에서는 IAP precheck를 건너뛰고, `fastlane/screenshots/ios/raw` 같은 보조 폴더가 있어도 locale 검증 오류로 중단되지 않게 설정돼 있다.
- `fastlane ios deploy_testflight` lane에서 내부 빌드 단계의 CocoaPods/Xcode 환경 문제가 나면 위 절차처럼 `flutter build ipa`를 직접 실행한 뒤 `upload_to_testflight`만 호출한다.
- 업로드 성공 후 App Store Connect에서 빌드 처리가 완료되기까지 몇 분 걸릴 수 있다.
- 새 빌드를 올릴 때는 `gijilai_app/pubspec.yaml`의 build number를 이전 TestFlight 빌드보다 높여야 한다.
