<!-- COMMIT_STATUS START -->
> **커밋 상태**
> - 기준 커밋: `b85fb2cab7e544695f33c04ea899c9ed6ba5723f` (`release/ios-1.0.13-push`)
> - 최근 커밋: `b85fb2cab7e5` release(ios): v1.0.13+39 with push notifications enabled, submitted for App Store review
> - 커밋 일시: `2026-12-12T23:24:22+09:00`
> - 워킹트리: `clean`
> - 문서 갱신: `2026-12-12 23:24:22 +0900`
<!-- COMMIT_STATUS END -->

# 출시 준비 체크리스트

마지막 갱신일: 2026-09-17

## 앱 심사 계정 (App Review)

심사 대응은 **계정 2개**로 운영한다. 둘 다 앱에서 먼저 가입(로그인)해 `profiles`에 존재해야 한다.

| 계정 | 용도 | 상태 만드는 법 |
|------|------|----------------|
| `review@test.com` | **구독 데모** — 결제 없이 유료 기능 전체 확인 (가이드라인 2.1) | 마이그레이션 `021_app_review_account.sql` 실행 → 2099년까지 ACTIVE 구독, `portone_customer_id='APP_REVIEW'` |
| `review-pay@test.com` | **결제 테스트** — 구독 결제 플로우 직접 확인 | DB 처리 없음. 구독 안 된 상태로 두고 **Apple Sandbox 테스터 / Google 라이선스 테스터**로 등록해 청구 없이 결제 |

운영 절차:
1. 두 계정을 앱에서 가입시킨다.
2. `021_app_review_account.sql`을 실행해 `review@test.com`에 심사 구독을 부여한다(재실행 안전, 이미 있으면 갱신).
3. `review-pay@test.com`을 스토어 샌드박스/라이선스 테스터에 등록한다.
4. App Store/Play 심사 노트에 적는다:
   - *데모 계정 `review@test.com`은 유료 기능이 사전 활성화되어 있어 결제 없이 전체 기능을 확인할 수 있습니다.*
   - *구독 결제 플로우는 `review-pay@test.com`(또는 심사 기기의 Sandbox/테스트 계정)으로 청구 없이 확인할 수 있습니다.*
5. 심사 구독은 매출 지표(`v_subscription_renewal_rate`)에서 `APP_REVIEW` 마커로 제외된다.

주의:
- 심사 구독은 `portone_customer_id='APP_REVIEW'`라 IAP/포트원 동기화 대상이 아니다. `review@test.com`에서 앱 내 해지를 누르면 스토어 관리 안내만 보이게 두고, 실제 해지 API는 기대하지 않는다(해지 플로우는 `review-pay@test.com` 샌드박스로 확인).
- 재심사 때 데모 구독이 살아 있는지 1번만 확인한다(만료 2099라 사실상 영구).

## 최근 배포

- 2026-12-22: **Android `1.0.14+40`** Play 내부 테스트 100% + 프로덕션 **20% 단계적 출시** 제출. 새 기기 로그인 복원(Restore Credentials) 추가. 웹은 `main` `7b1a813`을 Vercel Git 연동으로 배포(success, `/`·`/preview`·`/login` 200).
  - **복원 기능은 아직 꺼져 있다**(`/auth/restore/login-options` 503). 켜는 순서: ① Supabase SQL Editor에서 `migrations/028_restore_credentials.sql` ② Vercel production `RESTORE_ANDROID_ORIGINS=android:apk-key-hash:PsSjFqGQImEXomMK5xHbygsAJl2LvUxmZ9b_2A5drh8`(Play 앱 서명 인증서, 공개 값) ③ 재배포.
  - Gradle 8.14.3 / AGP 8.13.0 / Kotlin 2.2.21로 올렸다(Flutter 3.47.9 최소 요건).
  - 첫 푸시 `efc04ff`는 npm 10 잠금 파일 검사 실패를 확인하지 않고 올린 것이라 CI가 실패했고, `7b1a813`에서 고쳤다. CI의 Flutter 검사는 여전히 실패한다: CI가 Flutter 3.50.4를 받아 기존 코드의 `material.dart` 사용 중단 안내 1건이 새로 잡힌다.
  - 미확인: 실기기 기기 이전 복원, 로그인한 상태의 릴리스 앱.

- 2026-12-12: **iOS `1.0.13+39` App Store 심사 제출**(23:23 KST, 심사 대기 중 확인). 제출 때는 수동 출시였고, 대표 승인("iOS 15로 출시", 12-12)에 따라 App Store Connect에서 **심사 통과 후 자동 출시**로 바꿨다(모든 사용자에게 즉시, 저장 후 화면 재확인). fastlane lane의 기본값은 그대로 `automatic_release: false`다.
  - 대표 지시: "필요한 프로젝트들은 앱 업데이트까지 진행해줘". 둘운완에서 iOS 푸시가 APNs 키 누락으로 실패하던 것을 고치다가, 기질아이도 Firebase에 APNs 키가 없고 앱에 푸시 권한이 없는 것을 확인했다.
  - 변경: `Runner.entitlements`에 `aps-environment`, `Info.plist`에 `UIBackgroundModes = remote-notification`, 릴리스 노트. Apple Developer의 앱 ID `com.devho.gijilai`에 Push Notifications를 켰고, Firebase `gijilai`의 프로덕션 APNs 인증 키에 팀 범위 키(`3KBUBS4GAY`)를 등록했다(대표 업로드).
  - **최소 iOS 버전이 13.0 → 15.0으로 올라갔다.** Flutter 3.47.9가 빌드하면서 `Podfile`과 프로젝트의 배포 대상을 자동으로 바꿨다(Firebase iOS SDK가 15 이상을 요구). iOS 13~14 기기는 1.0.12에 머문다. 대표가 이 상태로 출시하기로 승인했다(2026-12-12).
  - 빌드: `main`(`932ada4`) 기준 별도 워크트리. Xcode에 Apple 계정이 없어 `flutter build ipa`가 서명에서 멈췄고, App Store Connect API 키 서명으로 아카이브·내보내기 했다. IPA 서명 권한 `aps-environment = production`, 버전 1.0.13(39) 확인. `flutter analyze` 0건, `flutter test` 9/9.
  - 제출: altool이 `UPLOAD SUCCEEDED` 뒤 resume-file 오류로 멈춰 새 lane `submit_uploaded`로 제출했다. 연령 등급 설문의 새 질문 4개(소셜 미디어, 13세 미만 소셜 미디어 비활성화, 위치 공유, 데이팅 및 관계)가 비어 있어 제출이 막혔고, 코드에 해당 기능이 없음을 확인한 뒤 모두 `아니요`로 답했다. 등급은 그대로(16+, 한국 15+).
  - 스토어 메타데이터는 제출 전 내려받아 저장소와 같음을 확인했다(릴리스 노트만 변경).
  - **미확인·남음**: 서버 쪽 푸시 설정(`coparent-push-setup.md` 1·2·4번: Supabase 웹훅, Vercel의 `FCM_SERVICE_ACCOUNT_JSON`·`NOTIFICATION_WEBHOOK_SECRET`)이 되어 있는지 확인하지 못했다. 실기기 푸시 수신도 미확인. Android는 변경 없음(1.0.12+38 그대로, 다음 Android 빌드 번호는 40 이상).
  - 절차 기록: `docs/operations/deployment/ios/README.md`의 "Xcode에 Apple 계정이 없을 때".

- 2026-09-17: Web production 코드 `92f6a81` 배포 완료. `main` fast-forward push 후 기존 Vercel Git 연동으로 배포했고 GitHub Production deployment `6494952895`의 `success`를 12:26 KST에 확인했다. Vercel deployment `Hd9dAqgiZxibNtFazZzKH3vNr7fK` ([배포 URL](https://gijilai-8jqbdvu3k-devhohouse.vercel.app)), 운영 도메인 [gijilai.com](https://gijilai.com).
  - 변경: 공개 생활 장면 대화 예시, 웹 검사 CTA, 인증 목적지 보존, 차수별 리포트/입력 캐시/이력 보존, 선택 아이 응답 복원, 초기 분석 이벤트 보존·민감 경로 정제. 신규 DB 마이그레이션·모바일 스토어 배포 없음.
  - 배포 전: 40 suites/325 tests, lint, TypeScript, production build, 공개 흐름 브라우저 15개 검증 통과.
  - 설치 재현성 보완 `286294f`: GitHub의 clean install에서 발견한 `next-intl`의 선택적 peer `@swc/helpers@0.5.23` 잠금 항목 누락을 11줄 추가로 수정했다. Node 22.23.2/npm 10.9.9 격리 환경의 `npm ci --dry-run --ignore-scripts` 통과. 기존 의존성 버전·앱 코드 변경 없음.
  - 후속 전체 CI: [GitHub Actions 35178521126](https://github.com/iplepine/gijilai/actions/runs/35178521126) 성공. Web `npm ci`·타입 검사·lint·test, Flutter 의존성 설치·analyze·test 모두 통과.
  - 최종 코드 `286294f` 재배포도 12:33:34 KST Production `success`: GitHub deployment `6495034200`, Vercel `14hMmcVKFZ3Dn7Z1g1GkobkvzSNX` ([배포 URL](https://gijilai-408u8mcde-devhohouse.vercel.app)).
  - 배포 후: 운영 `/`, `/preview`, 장면 3종·잘못된 장면, 로그인 목적지, sitemap·robots 9개 URL HTTP 200. SSR·canonical·예시 sitemap 포함 확인. 실제 브라우저 장면 전환 3종과 `/login?redirect=%2Fintake` CTA 확인, 브라우저 error 로그 0건.
  - 한계: 실제 소셜/이메일 인증 왕복과 인증된 전체 검사→AI 생성·저장, 모바일 WebView 실기기 및 GA DebugView는 후속 검증이다. 성장 효과는 7일 기준선으로 별도 확인한다. [GJ-012](../work/tasks/active/GJ-012-growth-activation-repair.md) 참조.
- 2026-05-08: Android Google Play internal/production `1.0.7+33` 배포 완료. 카카오톡 공유를 Flutter 네이티브 Kakao Share SDK 브리지로 전환했다.
- 2026-05-07: Web production `df173e6` Vercel 배포 완료. Deployment `dpl_2KBWLmpyEx6e4SmwyLQPmYFYDzoH` (`gijilai-oqjn5ixzr-gijilai.vercel.app`) READY 확인.
- 2026-05-07: iOS TestFlight `1.0.6+32` 업로드 완료. `1.0.5+32`는 App Store Connect에서 `1.0.5` pre-release train이 닫혀 거절되어 marketing version을 `1.0.6`으로 올려 재업로드했다.
- 2026-05-06: Android Google Play internal/production `1.0.5+31` 배포 완료. AAB: `gijilai_app/build/app/outputs/bundle/release/app-release.aab`. 카카오톡 앱 로그인 복귀와 Google 릴리스 로그인 동작을 확인했다.
- 2026-05-06: Android Google Play internal/production `1.0.3+29` 배포 완료. AAB: `gijilai_app/build/app/outputs/bundle/release/app-release.aab`.
- 2026-05-06: Android production Fastlane lane은 다음 배포부터 marketing patch version과 build number를 함께 올린 뒤 업로드하도록 변경했다.

## 앱 강제 업데이트 운영

- 앱 버전 정책은 Next.js `/api/app-version`에서 내려준다.
- Android 기본 최소 지원 build는 `33`이다. 운영 환경에서는 `GIJILAI_MIN_ANDROID_BUILD`, `GIJILAI_LATEST_ANDROID_BUILD`, `GIJILAI_ANDROID_STORE_URL`, `GIJILAI_ANDROID_UPDATE_TITLE`, `GIJILAI_ANDROID_UPDATE_MESSAGE`로 조정한다.
- iOS 기본 최소 지원 build는 `0`이다. iOS 강제 업데이트가 필요하면 `GIJILAI_MIN_IOS_BUILD`, `GIJILAI_LATEST_IOS_BUILD`, `GIJILAI_IOS_STORE_URL`, `GIJILAI_IOS_UPDATE_TITLE`, `GIJILAI_IOS_UPDATE_MESSAGE`를 설정한다.
- Flutter 앱은 WebView 로드 전에 정책을 확인해 지원 종료 버전이면 업데이트 화면만 표시한다.
- 기존 앱은 WebView가 주입한 `window.__nativeAppInfo.buildNumber`를 웹 전역 `ForceUpdateGate`가 확인해 업데이트 오버레이를 표시한다.

## 제품

- [ ] 핵심 흐름이 동작한다: 로그인 → 아이 등록 → 설문 → 리포트 → 상담 → 실천
- [ ] `child_only` 빠른 진단에서 전체 분석 확장 CTA가 보인다.
- [ ] 리포트 하단 CTA가 상담/실천/구독 루프를 명확히 설명한다.
- [ ] 상담 결과에서 기본 실천 항목이 선택되어 있다.
- [ ] 홈 대표 실천 카드가 3개 이상일 때 `+N개 더`로 남은 개수를 표시한다.
- [ ] 실천 마무리 회고는 비워도 저장되고, 저장 후 다음 행동 CTA가 보인다.
- [ ] 다자녀 계정에서 실천 카드 아이 태그와 상담 인사 아이 이름 강조가 보인다.
- [ ] 홈 화면은 스크롤 reveal 없이 주요 카드가 즉시 보인다.
- [ ] 상담/실천 음성 입력 버튼은 첫 탭에서 키보드 포커스 없이 바로 음성 입력을 시작한다.

## 신뢰/정책

- [ ] 리포트와 상담에 의학적·심리학적 진단이 아니라는 안내가 있다.
- [ ] 전문가 검토 문구는 실제 검토 범위가 있을 때만 사용한다.
- [ ] 개인정보, 환불, 구독 해지 안내가 사용자가 찾을 수 있는 위치에 있다.
- [ ] 이벤트에는 개인식별 가능 정보가 포함되지 않는다.

## 결제/구독

- [ ] 7일 체험 상태와 만료 상태가 홈/가격/상담 접근에서 일관된다.
- [ ] 구독 생성, 갱신, 해지 예약, 해지 철회, 만료 상태가 사용자 언어로 표시된다.
- [ ] 앱 IAP와 웹 결제 분기가 정책과 맞는다.
- [ ] 결제 실패와 웹훅 실패가 운영 로그로 확인된다.
- [ ] 심사 데모 계정(`review@test.com`)에 `021` 구독이 적용돼 유료 기능이 전부 풀린다.
- [ ] 결제 테스트 계정(`review-pay@test.com`)이 Sandbox/라이선스 테스터로 등록돼 청구 없이 결제 플로우가 끝까지 동작한다.

## 분석

- [ ] Firebase Measurement ID가 운영 환경에 설정되어 있다.
- [ ] 리포트 전환 퍼널 A/B/C가 저장되어 있다.
- [ ] `report_kind`, `source`, `cta_type` 값이 문서와 일치한다.
- [ ] 첫 주 기준선 수치를 기록할 위치가 정해져 있다.

## 운영

- [ ] 환불 요청 수신 채널과 처리 기준이 준비되어 있다.
- [ ] CS에서 구독 상태를 사용자 언어로 설명할 수 있다.
- [ ] 출시 후 첫 주에는 기능 추가보다 이탈 구간 확인을 우선한다.
- [ ] Android/iOS WebView에서 하단 탭 기록 아이콘, 중앙 상담 FAB, 하단 safe area가 잘리지 않는다.
