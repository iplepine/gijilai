fastlane documentation
----

# Installation

Make sure you have the latest version of the Xcode command line tools installed:

```sh
xcode-select --install
```

For _fastlane_ installation instructions, see [Installing _fastlane_](https://docs.fastlane.tools/#installing-fastlane)

# Available Actions

## Android

### android build

```sh
[bundle exec] fastlane android build
```

Flutter 빌드 → AAB (App Bundle)

### android screenshots

```sh
[bundle exec] fastlane android screenshots
```

에뮬레이터에서 스크린샷 캡처

### android metadata

```sh
[bundle exec] fastlane android metadata
```

스토어 메타데이터 생성

### android deploy_internal

```sh
[bundle exec] fastlane android deploy_internal
```

build number 자동 증가 후 Google Play 내부 테스트 트랙에 업로드

### android deploy_production

```sh
[bundle exec] fastlane android deploy_production
```

marketing version/build number 자동 증가 후 Google Play 내부 테스트 + 프로덕션 동시 배포

### android deploy_production_only

```sh
[bundle exec] fastlane android deploy_production_only
```

marketing version/build number 자동 증가 후 Google Play 프로덕션 트랙에만 직접 배포

### android update_release_notes

```sh
[bundle exec] fastlane android update_release_notes
```

현재 pubspec build number 기준 Android 출시노트 changelog 갱신

### android release_production

```sh
[bundle exec] fastlane android release_production
```

marketing version/build number 자동 증가 후 Google Play 내부 테스트 + 프로덕션 릴리스

### android release

```sh
[bundle exec] fastlane android release
```

스크린샷 + 메타데이터 + marketing version/build number 자동 증가 + 내부 테스트/프로덕션 업로드 한번에

----


## iOS

### ios build

```sh
[bundle exec] fastlane ios build
```

Flutter 빌드 → IPA

### ios screenshots

```sh
[bundle exec] fastlane ios screenshots
```

iOS 시뮬레이터에서 스크린샷 캡처

### ios deploy_testflight

```sh
[bundle exec] fastlane ios deploy_testflight
```

App Store Connect에 업로드 (TestFlight)

### ios deploy_appstore

```sh
[bundle exec] fastlane ios deploy_appstore
```

App Store 프로덕션 제출

### ios deploy_appstore_prebuilt

```sh
[bundle exec] fastlane ios deploy_appstore_prebuilt
```

이미 만든 IPA(build/ios/ipa/gijilai.ipa)를 다시 빌드하지 않고 App Store에 제출

Xcode에 Apple 계정이 없어 `flutter build ipa`가 서명에서 멈출 때: xcodebuild를

App Store Connect API 키(-allowProvisioningUpdates -authenticationKey…)로 아카이브·

내보내기 한 뒤 이 lane으로 올린다. docs/operations/deployment/ios/README.md 참고

### ios submit_uploaded

```sh
[bundle exec] fastlane ios submit_uploaded
```

이미 업로드된 빌드(pubspec의 버전·빌드 번호)를 다시 올리지 않고 심사에 제출

altool이 `UPLOAD SUCCEEDED with no errors`를 찍은 뒤 ContentDelivery의

CDUploaderStateInfoResumeFilePath 오류로 fastlane이 제출 전에 멈췄을 때 쓴다

### ios release

```sh
[bundle exec] fastlane ios release
```

스크린샷 + 빌드 + TestFlight 한번에

----

This README.md is auto-generated and will be re-generated every time [_fastlane_](https://fastlane.tools) is run.

More information about _fastlane_ can be found on [fastlane.tools](https://fastlane.tools).

The documentation of _fastlane_ can be found on [docs.fastlane.tools](https://docs.fastlane.tools).
