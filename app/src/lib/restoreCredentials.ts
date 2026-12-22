// Android Restore Credentials 서버 로직.
// 새 기기에서 첫 실행 시 WebAuthn 키로 조용히 세션을 복원한다. 결정: docs/decisions/DECISIONS.md.
// 로그/응답에 키, assertion, 토큰, 쿠키 내용을 절대 남기지 않는다.
import { createHash, createHmac, randomBytes, timingSafeEqual } from 'node:crypto';
import { NextResponse, type NextRequest } from 'next/server';
import { createServerClient } from '@supabase/ssr';
import { createClient as createAdminClient } from '@supabase/supabase-js';
import {
  generateRegistrationOptions,
  verifyAuthenticationResponse,
  verifyRegistrationResponse,
  type AuthenticationResponseJSON,
  type RegistrationResponseJSON,
} from '@simplewebauthn/server';
import { createClient } from '@/lib/supabaseServer';

// 앱 출시 후에는 바꿀 수 없다.
export const RESTORE_RP_ID = 'gijilai.com';
export const RESTORE_RP_NAME = '기질아이';
export const CHALLENGE_TTL_MS = 5 * 60 * 1000;
export const MAX_KEYS_PER_USER = 10;
const MAX_BODY_BYTES = 16 * 1024;
const ORIGIN_PATTERN = /^android:apk-key-hash:[A-Za-z0-9_-]{43}$/;

type Purpose = 'register' | 'login';
const PURPOSE_BYTE: Record<Purpose, number> = { register: 1, login: 2 };

type RestoreErrorCode =
  | 'RESTORE_DISABLED'
  | 'RESTORE_KEY_INVALID'
  | 'RESTORE_REQUEST_INVALID'
  | 'RESTORE_UNSUPPORTED'
  | 'RESTORE_UNAUTHORIZED'
  | 'RESTORE_SERVER_ERROR';

function fail(status: number, code: RestoreErrorCode) {
  return NextResponse.json({ error: code }, { status, headers: { 'Cache-Control': 'no-store' } });
}

function ok(body: Record<string, unknown>) {
  return NextResponse.json(body, { headers: { 'Cache-Control': 'no-store' } });
}

// ───────────── 설정 ─────────────

export function getExpectedOrigins(): string[] {
  const raw = process.env.RESTORE_ANDROID_ORIGINS ?? '';
  return raw
    .split(',')
    .map((v) => v.trim())
    .filter((v) => ORIGIN_PATTERN.test(v));
}

function getAdmin() {
  return createAdminClient(
    process.env.NEXT_PUBLIC_SUPABASE_URL!,
    process.env.SUPABASE_SERVICE_ROLE_KEY!,
    { auth: { persistSession: false, autoRefreshToken: false } },
  );
}

// 새 비밀값 없이 service role key에서 도메인 분리 라벨로 HMAC 키를 파생한다.
function challengeKey(): Buffer {
  return createHmac('sha256', process.env.SUPABASE_SERVICE_ROLE_KEY ?? '')
    .update('gijilai/restore-credentials/challenge/v1')
    .digest();
}

// ───────────── 챌린지 (stateless) ─────────────
// base64url( nonce16 | expiresAtMs(8) | purpose(1) | HMAC(nonce|exp|purpose|userId) )

function challengeMac(body: Buffer, userId: string | undefined): Buffer {
  return createHmac('sha256', challengeKey()).update(body).update(userId ?? '').digest();
}

export function issueChallenge(purpose: Purpose, userId?: string, now = Date.now()): string {
  const exp = Buffer.alloc(8);
  exp.writeBigUInt64BE(BigInt(now + CHALLENGE_TTL_MS));
  const body = Buffer.concat([randomBytes(16), exp, Buffer.from([PURPOSE_BYTE[purpose]])]);
  return Buffer.concat([body, challengeMac(body, userId)]).toString('base64url');
}

export function verifyChallenge(challenge: string, purpose: Purpose, userId?: string, now = Date.now()): boolean {
  if (typeof challenge !== 'string' || challenge.length > 200) return false;
  const buf = Buffer.from(challenge, 'base64url');
  if (buf.length !== 57 || buf.toString('base64url') !== challenge) return false;
  const body = buf.subarray(0, 25);
  if (body[24] !== PURPOSE_BYTE[purpose]) return false;
  const expected = challengeMac(body, userId);
  const actual = buf.subarray(25);
  if (!timingSafeEqual(expected, actual)) return false;
  return Number(body.readBigUInt64BE(16)) > now;
}

function hashChallenge(challenge: string): string {
  return createHash('sha256').update(challenge).digest('base64url');
}

export function userHandleFor(userId: string): string {
  return Buffer.from(userId, 'utf8').toString('base64url');
}

// ───────────── 요청 파싱 ─────────────

async function readJson(request: NextRequest): Promise<Record<string, unknown> | null> {
  try {
    const text = await request.text();
    if (text.length > MAX_BODY_BYTES) return null;
    const parsed: unknown = JSON.parse(text);
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

function isCredentialJson(value: unknown): value is { id: string; rawId: string; type: string; response: Record<string, unknown> } {
  if (!value || typeof value !== 'object') return false;
  const v = value as Record<string, unknown>;
  return (
    typeof v.id === 'string' &&
    v.id.length > 0 &&
    v.id.length <= 1024 &&
    typeof v.rawId === 'string' &&
    v.type === 'public-key' &&
    !!v.response &&
    typeof v.response === 'object'
  );
}

// 로그인 상태에서의 POST는 Origin 헤더가 있으면 같은 출처여야 한다(앱의 Dart HTTP는 Origin을 보내지 않는다).
function sameOriginOk(request: NextRequest): boolean {
  const origin = request.headers.get('origin');
  if (!origin) return true;
  try {
    const host = request.headers.get('x-forwarded-host') ?? request.headers.get('host') ?? request.nextUrl.host;
    return new URL(origin).host === host;
  } catch {
    return false;
  }
}

async function requireUser(request: NextRequest): Promise<{ id: string; email: string | undefined } | NextResponse> {
  if (!sameOriginOk(request)) return fail(403, 'RESTORE_REQUEST_INVALID');
  const supabase = await createClient();
  const { data, error } = await supabase.auth.getUser();
  if (error || !data?.user) return fail(401, 'RESTORE_UNAUTHORIZED');
  return { id: data.user.id, email: data.user.email ?? undefined };
}

function disabledResponse(): NextResponse | null {
  return getExpectedOrigins().length === 0 ? fail(503, 'RESTORE_DISABLED') : null;
}

// ───────────── 핸들러 ─────────────

export async function handleRegisterOptions(request: NextRequest) {
  const disabled = disabledResponse();
  if (disabled) return disabled;
  try {
    const user = await requireUser(request);
    if (user instanceof NextResponse) return user;
    // 이메일이 없는 사용자는 이메일 magiclink 기반 세션 발급을 쓸 수 없다.
    if (!user.email) return fail(409, 'RESTORE_UNSUPPORTED');
    const options = await generateRegistrationOptions({
      rpName: RESTORE_RP_NAME,
      rpID: RESTORE_RP_ID,
      userName: RESTORE_RP_NAME,
      userDisplayName: RESTORE_RP_NAME,
      userID: Buffer.from(user.id, 'utf8'),
      challenge: Buffer.from(issueChallenge('register', user.id), 'base64url'),
      attestationType: 'none',
      supportedAlgorithmIDs: [-7],
      timeout: CHALLENGE_TTL_MS,
      authenticatorSelection: { requireResidentKey: true, residentKey: 'required', userVerification: 'discouraged' },
    });
    return ok({ options });
  } catch {
    return fail(500, 'RESTORE_SERVER_ERROR');
  }
}

export async function handleRegisterVerify(request: NextRequest) {
  const disabled = disabledResponse();
  if (disabled) return disabled;
  try {
    const user = await requireUser(request);
    if (user instanceof NextResponse) return user;
    const body = await readJson(request);
    if (!body || !isCredentialJson(body.response)) return fail(400, 'RESTORE_REQUEST_INVALID');

    let verification;
    try {
      verification = await verifyRegistrationResponse({
        response: body.response as unknown as RegistrationResponseJSON,
        expectedChallenge: (c) => verifyChallenge(c, 'register', user.id),
        expectedOrigin: getExpectedOrigins(),
        expectedRPID: RESTORE_RP_ID,
        requireUserVerification: false,
        supportedAlgorithmIDs: [-7],
      });
    } catch {
      return fail(400, 'RESTORE_REQUEST_INVALID');
    }
    if (!verification.verified) return fail(400, 'RESTORE_REQUEST_INVALID');

    const { credential } = verification.registrationInfo;
    const publicKey = Buffer.from(credential.publicKey).toString('base64url');
    const admin = getAdmin();

    const existing = await admin
      .from('restore_credentials')
      .select('user_id')
      .eq('credential_id', credential.id)
      .maybeSingle();
    if (existing.error) return fail(500, 'RESTORE_SERVER_ERROR');
    // 다른 사용자의 키 id는 재할당하지 않는다.
    if (existing.data && existing.data.user_id !== user.id) return fail(400, 'RESTORE_REQUEST_INVALID');

    const now = new Date().toISOString();
    if (existing.data) {
      const { error } = await admin
        .from('restore_credentials')
        .update({ public_key: publicKey, counter: credential.counter, last_used_at: now })
        .eq('credential_id', credential.id)
        .eq('user_id', user.id);
      if (error) return fail(500, 'RESTORE_SERVER_ERROR');
    } else {
      const { error } = await admin.from('restore_credentials').insert({
        credential_id: credential.id,
        user_id: user.id,
        public_key: publicKey,
        counter: credential.counter,
        created_at: now,
        last_used_at: now,
      });
      if (error) {
        // 동시 등록으로 다른 사용자가 먼저 가져간 경우도 여기로 온다.
        return error.code === '23505' ? fail(400, 'RESTORE_REQUEST_INVALID') : fail(500, 'RESTORE_SERVER_ERROR');
      }
    }

    // 사용자당 최대 10개, 가장 오래된 키부터 삭제.
    const keys = await admin
      .from('restore_credentials')
      .select('credential_id, created_at')
      .eq('user_id', user.id)
      .order('created_at', { ascending: true });
    if (!keys.error && keys.data && keys.data.length > MAX_KEYS_PER_USER) {
      const stale = keys.data
        .filter((k) => k.credential_id !== credential.id)
        .slice(0, keys.data.length - MAX_KEYS_PER_USER)
        .map((k) => k.credential_id);
      if (stale.length > 0) await admin.from('restore_credentials').delete().in('credential_id', stale);
    }

    return ok({ success: true, credentialId: credential.id });
  } catch {
    return fail(500, 'RESTORE_SERVER_ERROR');
  }
}

export async function handleLoginOptions() {
  const disabled = disabledResponse();
  if (disabled) return disabled;
  try {
    return ok({
      challenge: issueChallenge('login'),
      rpId: RESTORE_RP_ID,
      allowCredentials: [],
      userVerification: 'discouraged',
      timeout: CHALLENGE_TTL_MS,
    });
  } catch {
    return fail(500, 'RESTORE_SERVER_ERROR');
  }
}

type CookieToSet = { name: string; value: string; options: Parameters<NextResponse['cookies']['set']>[2] };

export async function handleLoginVerify(request: NextRequest) {
  const disabled = disabledResponse();
  if (disabled) return disabled;
  try {
    const body = await readJson(request);
    if (!body || !isCredentialJson(body.response)) return fail(400, 'RESTORE_REQUEST_INVALID');
    const assertion = body.response as unknown as AuthenticationResponseJSON;
    const admin = getAdmin();

    const found = await admin
      .from('restore_credentials')
      .select('credential_id, user_id, public_key, counter')
      .eq('credential_id', assertion.id)
      .maybeSingle();
    if (found.error) return fail(500, 'RESTORE_SERVER_ERROR');
    if (!found.data) return fail(401, 'RESTORE_KEY_INVALID');
    const stored = found.data as { credential_id: string; user_id: string; public_key: string; counter: number | string };

    let challengeForUse = '';
    let verification;
    try {
      verification = await verifyAuthenticationResponse({
        response: assertion,
        expectedChallenge: (c) => {
          challengeForUse = c;
          return verifyChallenge(c, 'login');
        },
        expectedOrigin: getExpectedOrigins(),
        expectedRPID: RESTORE_RP_ID,
        requireUserVerification: false,
        credential: {
          id: stored.credential_id,
          publicKey: new Uint8Array(Buffer.from(stored.public_key, 'base64url')),
          counter: Number(stored.counter),
        },
      });
    } catch {
      return fail(400, 'RESTORE_REQUEST_INVALID');
    }
    if (!verification.verified) return fail(400, 'RESTORE_REQUEST_INVALID');

    const userHandle = assertion.response.userHandle;
    if (userHandle !== undefined && userHandle !== null && userHandle !== '' && userHandle !== userHandleFor(stored.user_id)) {
      return fail(400, 'RESTORE_REQUEST_INVALID');
    }

    // 서명이 유효한 뒤 챌린지를 1회용으로 소모한다. 중복이면 거절.
    const nowMs = Date.now();
    const consumed = await admin.from('restore_challenge_uses').insert({
      challenge_hash: hashChallenge(challengeForUse),
      expires_at: new Date(nowMs + CHALLENGE_TTL_MS).toISOString(),
    });
    if (consumed.error) {
      return consumed.error.code === '23505' ? fail(400, 'RESTORE_REQUEST_INVALID') : fail(500, 'RESTORE_SERVER_ERROR');
    }
    // 기회가 될 때 만료된 사용 기록 정리(실패해도 무시).
    await admin.from('restore_challenge_uses').delete().lt('expires_at', new Date(nowMs).toISOString());

    const updated = await admin
      .from('restore_credentials')
      .update({ counter: verification.authenticationInfo.newCounter, last_used_at: new Date(nowMs).toISOString() })
      .eq('credential_id', stored.credential_id);
    if (updated.error) return fail(500, 'RESTORE_SERVER_ERROR');

    const userResult = await admin.auth.admin.getUserById(stored.user_id);
    const authUser = userResult.data?.user;
    if (userResult.error && !authUser) {
      const status = (userResult.error as { status?: number }).status;
      return status === 404 ? fail(401, 'RESTORE_KEY_INVALID') : fail(500, 'RESTORE_SERVER_ERROR');
    }
    const bannedUntil = (authUser as { banned_until?: string | null } | null | undefined)?.banned_until;
    if (!authUser || !authUser.email || (bannedUntil && new Date(bannedUntil).getTime() > Date.now())) {
      return fail(401, 'RESTORE_KEY_INVALID');
    }

    // magiclink는 메일을 보내지 않는다. 해시 토큰은 응답/로그에 절대 넣지 않는다.
    const link = await admin.auth.admin.generateLink({ type: 'magiclink', email: authUser.email });
    const tokenHash = link.data?.properties?.hashed_token;
    if (link.error || !tokenHash) return fail(500, 'RESTORE_SERVER_ERROR');

    const cookies: CookieToSet[] = [];
    const supabase = createServerClient(
      process.env.NEXT_PUBLIC_SUPABASE_URL!,
      process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY!,
      {
        cookies: {
          getAll() {
            return request.cookies.getAll();
          },
          setAll(toSet) {
            toSet.forEach(({ name, value, options }) => cookies.push({ name, value, options }));
          },
        },
      },
    );
    const verified = await supabase.auth.verifyOtp({ type: 'magiclink', token_hash: tokenHash });
    if (verified.error || !verified.data.session || !verified.data.user) return fail(500, 'RESTORE_SERVER_ERROR');
    if (verified.data.user.id !== stored.user_id) {
      await supabase.auth.signOut().catch(() => undefined);
      return fail(500, 'RESTORE_SERVER_ERROR');
    }

    // 쿠키는 성공했을 때만 내려보낸다.
    const response = ok({ success: true });
    cookies.forEach(({ name, value, options }) => response.cookies.set(name, value, options));
    return response;
  } catch {
    return fail(500, 'RESTORE_SERVER_ERROR');
  }
}

export async function handleRevoke(request: NextRequest) {
  try {
    const user = await requireUser(request);
    if (user instanceof NextResponse) return user;
    const body = await readJson(request);
    const credentialId = body?.credentialId;
    if (typeof credentialId !== 'string' || credentialId.length === 0 || credentialId.length > 1024) {
      return fail(400, 'RESTORE_REQUEST_INVALID');
    }
    const { error } = await getAdmin()
      .from('restore_credentials')
      .delete()
      .eq('credential_id', credentialId)
      .eq('user_id', user.id);
    if (error) return fail(500, 'RESTORE_SERVER_ERROR');
    return ok({ success: true });
  } catch {
    return fail(500, 'RESTORE_SERVER_ERROR');
  }
}
