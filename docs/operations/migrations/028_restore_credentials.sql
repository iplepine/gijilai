-- ============================================
-- 028: Android Restore Credentials (restore_credentials, restore_challenge_uses)
-- 결정: docs/decisions/DECISIONS.md "Android Restore Credentials"
--
-- 목적: 새 Android 기기에서 첫 실행 시 로그인 상태를 조용히 복원한다.
--       기기별 WebAuthn 공개키를 저장하고, 서버가 서명을 검증한 뒤 새 세션을 발급한다.
--
-- 설계:
--  - 서버 전용 테이블. RLS 켬, 정책 없음, service_role만 접근(클라이언트 직접 접근 불가).
--  - restore_credentials.public_key: COSE 공개키의 base64url 문자열.
--  - restore_challenge_uses: 로그인 챌린지 1회 사용 보장(sha256 해시 PK). 만료 행은 서버가 기회될 때 삭제.
--  - 재실행 안전: create ... if not exists.
-- ============================================

create table if not exists public.restore_credentials (
  credential_id text not null primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  public_key text not null,
  counter bigint not null default 0,
  created_at timestamptz not null default now(),
  last_used_at timestamptz not null default now()
);

create index if not exists idx_restore_credentials_user on public.restore_credentials (user_id, created_at);

create table if not exists public.restore_challenge_uses (
  challenge_hash text not null primary key,
  expires_at timestamptz not null
);

create index if not exists idx_restore_challenge_uses_expires on public.restore_challenge_uses (expires_at);

alter table public.restore_credentials enable row level security;
alter table public.restore_challenge_uses enable row level security;

-- Supabase 기본 권한이 anon/authenticated에도 붙으므로 먼저 걷어낸다.
revoke all on table public.restore_credentials from anon, authenticated;
revoke all on table public.restore_challenge_uses from anon, authenticated;

-- Explicit Data API access. Server-only tables: service_role only, no anon/authenticated, no policies.
grant select, insert, update, delete on table public.restore_credentials to service_role;
grant select, insert, update, delete on table public.restore_challenge_uses to service_role;
