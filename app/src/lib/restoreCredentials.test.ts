import { createHash, generateKeyPairSync, randomBytes, sign, type KeyObject } from 'node:crypto';
import { NextRequest } from 'next/server';

type Row = Record<string, unknown>;
const db: Record<string, Row[]> = {};
const authState = { sessionUser: null as { id: string; email?: string } | null };
const adminUsers: Record<string, { id: string; email?: string; banned_until?: string | null }> = {};
const cookieHolder: { setAll?: (c: { name: string; value: string; options: object }[]) => void } = {};
let otpUserOverride: string | null = null;

function fakeFrom(table: string) {
  db[table] ??= [];
  const st = { op: 'select', filters: [] as ((r: Row) => boolean)[], payload: {} as Row, order: null as string | null };
  const run = (): { data: unknown; error: { code?: string } | null } => {
    const rows = db[table];
    const match = rows.filter((r) => st.filters.every((f) => f(r)));
    if (st.op === 'insert') {
      const pk = table === 'restore_credentials' ? 'credential_id' : 'challenge_hash';
      if (rows.some((r) => r[pk] === st.payload[pk])) return { data: null, error: { code: '23505' } };
      rows.push({ ...st.payload });
      return { data: null, error: null };
    }
    if (st.op === 'update') { match.forEach((r) => Object.assign(r, st.payload)); return { data: null, error: null }; }
    if (st.op === 'delete') { db[table] = rows.filter((r) => !match.includes(r)); return { data: null, error: null }; }
    const sorted = st.order ? [...match].sort((a, b) => String(a[st.order!]).localeCompare(String(b[st.order!]))) : match;
    return { data: sorted, error: null };
  };
  const b: Record<string, unknown> = {
    select: () => b,
    insert: (p: Row) => { st.op = 'insert'; st.payload = p; return b; },
    update: (p: Row) => { st.op = 'update'; st.payload = p; return b; },
    delete: () => { st.op = 'delete'; return b; },
    eq: (k: string, v: unknown) => { st.filters.push((r) => r[k] === v); return b; },
    in: (k: string, v: unknown[]) => { st.filters.push((r) => v.includes(r[k])); return b; },
    lt: (k: string, v: string) => { st.filters.push((r) => String(r[k]) < v); return b; },
    order: (k: string) => { st.order = k; return b; },
    maybeSingle: async () => { const r = run(); return { data: (r.data as Row[])?.[0] ?? null, error: r.error }; },
    then: (res: (v: unknown) => unknown, rej: (e: unknown) => unknown) => Promise.resolve(run()).then(res, rej),
  };
  return b;
}

jest.mock('@/lib/supabaseServer', () => ({
  createClient: async () => ({
    auth: { getUser: async () => ({ data: { user: authState.sessionUser }, error: null }) },
  }),
}));
jest.mock('@supabase/supabase-js', () => ({
  createClient: () => ({
    from: fakeFrom,
    auth: {
      admin: {
        getUserById: async (id: string) =>
          adminUsers[id] ? { data: { user: adminUsers[id] }, error: null } : { data: { user: null }, error: { status: 404 } },
        generateLink: async ({ email }: { email: string }) => ({ data: { properties: { hashed_token: `hash-${email}` } }, error: null }),
      },
    },
  }),
}));
jest.mock('@supabase/ssr', () => ({
  createServerClient: (_u: string, _k: string, opts: { cookies: { setAll: typeof cookieHolder.setAll } }) => {
    cookieHolder.setAll = opts.cookies.setAll;
    return {
      auth: {
        verifyOtp: async ({ token_hash }: { token_hash: string }) => {
          const email = token_hash.replace('hash-', '');
          const user = Object.values(adminUsers).find((u) => u.email === email)!;
          const id = otpUserOverride ?? user.id;
          opts.cookies.setAll?.([{ name: 'sb-test-auth-token', value: 'session', options: { path: '/', maxAge: 400 } }]);
          return { data: { session: { access_token: 'x' }, user: { id } }, error: null };
        },
        signOut: async () => ({ error: null }),
      },
    };
  },
}));

import {
  CHALLENGE_TTL_MS, RESTORE_RP_ID, handleLoginOptions, handleLoginVerify, handleRegisterOptions,
  handleRegisterVerify, handleRevoke, issueChallenge, userHandleFor, verifyChallenge,
} from './restoreCredentials';

const ORIGIN = `android:apk-key-hash:${'A'.repeat(43)}`;
const OTHER_ORIGIN = `android:apk-key-hash:${'B'.repeat(43)}`;
const U1 = '11111111-1111-1111-1111-111111111111';
const U2 = '22222222-2222-2222-2222-222222222222';
const b64u = (b: Buffer | Uint8Array) => Buffer.from(b).toString('base64url');
const sha = (b: Buffer | string) => createHash('sha256').update(b).digest();

function cborBytes(buf: Buffer) {
  const head = buf.length < 256 ? Buffer.from([0x58, buf.length]) : Buffer.from([0x59, buf.length >> 8, buf.length & 255]);
  return Buffer.concat([head, buf]);
}
const cborText = (s: string) => Buffer.concat([Buffer.from([0x60 + s.length]), Buffer.from(s)]);

class SoftAuthenticator {
  priv: KeyObject; pub: KeyObject; credId = randomBytes(32);
  constructor(public origin = ORIGIN, public rpId = RESTORE_RP_ID) {
    const k = generateKeyPairSync('ec', { namedCurve: 'P-256' });
    this.priv = k.privateKey; this.pub = k.publicKey;
  }
  create(options: { challenge: string }, over: { origin?: string; rpId?: string } = {}) {
    const jwk = this.pub.export({ format: 'jwk' });
    const cose = Buffer.concat([
      Buffer.from([0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20]), Buffer.from(jwk.x!, 'base64url'),
      Buffer.from([0x22, 0x58, 0x20]), Buffer.from(jwk.y!, 'base64url'),
    ]);
    const authData = Buffer.concat([
      sha(over.rpId ?? this.rpId), Buffer.from([0x41, 0, 0, 0, 0]), Buffer.alloc(16),
      Buffer.from([0, this.credId.length]), this.credId, cose,
    ]);
    const att = Buffer.concat([
      Buffer.from([0xa3]), cborText('fmt'), cborText('none'), cborText('attStmt'), Buffer.from([0xa0]),
      cborText('authData'), cborBytes(authData),
    ]);
    const clientData = JSON.stringify({ type: 'webauthn.create', challenge: options.challenge, origin: over.origin ?? this.origin, crossOrigin: false });
    return {
      id: b64u(this.credId), rawId: b64u(this.credId), type: 'public-key', clientExtensionResults: {},
      response: { attestationObject: b64u(att), clientDataJSON: b64u(Buffer.from(clientData)), transports: [] },
    };
  }
  get(challenge: string, over: { origin?: string; rpId?: string; userHandle?: string | null; tamper?: boolean } = {}) {
    const authData = Buffer.concat([sha(over.rpId ?? this.rpId), Buffer.from([0x01, 0, 0, 0, 0])]);
    const clientData = Buffer.from(JSON.stringify({ type: 'webauthn.get', challenge, origin: over.origin ?? this.origin, crossOrigin: false }));
    const sig = sign('sha256', Buffer.concat([authData, sha(clientData)]), this.priv);
    if (over.tamper) sig[sig.length - 1] ^= 1;
    return {
      id: b64u(this.credId), rawId: b64u(this.credId), type: 'public-key', clientExtensionResults: {},
      response: {
        authenticatorData: b64u(authData), clientDataJSON: b64u(clientData), signature: b64u(sig),
        ...(over.userHandle === null ? {} : { userHandle: over.userHandle }),
      },
    };
  }
}

function req(path: string, body: unknown, headers: Record<string, string> = {}) {
  return new NextRequest(`https://gijilai.com/auth/restore/${path}`, {
    method: 'POST', body: typeof body === 'string' ? body : JSON.stringify(body),
    headers: { 'content-type': 'application/json', host: 'gijilai.com', ...headers },
  });
}
const json = async (r: Response) => r.json();

async function register(auth: SoftAuthenticator, user = U1) {
  authState.sessionUser = { id: user, email: `${user}@example.com` };
  const opts = (await json(await handleRegisterOptions(req('register-options', {})))).options;
  const res = await handleRegisterVerify(req('register-verify', { response: auth.create(opts) }));
  return { res, opts };
}
async function loginChallenge() {
  return (await json(await handleLoginOptions())).challenge as string;
}

beforeEach(() => {
  for (const k of Object.keys(db)) delete db[k];
  for (const k of Object.keys(adminUsers)) delete adminUsers[k];
  adminUsers[U1] = { id: U1, email: `${U1}@example.com` };
  adminUsers[U2] = { id: U2, email: `${U2}@example.com` };
  authState.sessionUser = { id: U1, email: `${U1}@example.com` };
  otpUserOverride = null;
  process.env.RESTORE_ANDROID_ORIGINS = ORIGIN;
});

describe('restore credentials', () => {
  it('registers a key and restores a session; cookies only on success', async () => {
    const a = new SoftAuthenticator();
    const { res, opts } = await register(a);
    expect(res.status).toBe(200);
    expect(opts.user.id).toBe(userHandleFor(U1));
    expect(opts.user.name).not.toContain('@');
    expect(opts.excludeCredentials ?? []).toEqual([]);
    expect(opts.attestation).toBe('none');
    expect(opts.pubKeyCredParams.map((p: { alg: number }) => p.alg)).toEqual([-7]);
    expect(opts.authenticatorSelection).toMatchObject({ residentKey: 'required', userVerification: 'discouraged' });
    expect(db.restore_credentials).toHaveLength(1);

    authState.sessionUser = null;
    const login = await handleLoginVerify(req('login-verify', { response: a.get(await loginChallenge(), { userHandle: userHandleFor(U1) }) }));
    expect(login.status).toBe(200);
    expect(login.cookies.get('sb-test-auth-token')?.value).toBe('session');
    expect(JSON.stringify(await json(login))).not.toContain('hash');
  });

  it('login options write nothing', async () => {
    const r = await handleLoginOptions();
    const body = await json(r);
    expect(body).toMatchObject({ rpId: 'gijilai.com', allowCredentials: [], userVerification: 'discouraged' });
    expect(Object.values(db).flat()).toHaveLength(0);
  });

  it('rejects a replayed assertion', async () => {
    const a = new SoftAuthenticator(); await register(a);
    const assertion = a.get(await loginChallenge());
    expect((await handleLoginVerify(req('login-verify', { response: assertion }))).status).toBe(200);
    const again = await handleLoginVerify(req('login-verify', { response: assertion }));
    expect(again.status).toBe(400);
    expect(again.cookies.getAll()).toHaveLength(0);
  });

  it('lets only one of two concurrent identical requests succeed', async () => {
    const a = new SoftAuthenticator(); await register(a);
    const assertion = a.get(await loginChallenge());
    const results = await Promise.all([1, 2].map(() => handleLoginVerify(req('login-verify', { response: assertion }))));
    expect(results.map((r) => r.status).sort()).toEqual([200, 400]);
  });

  it('rejects expired challenges', async () => {
    const a = new SoftAuthenticator(); await register(a);
    const old = issueChallenge('login', undefined, Date.now() - CHALLENGE_TTL_MS - 1000);
    expect((await handleLoginVerify(req('login-verify', { response: a.get(old) }))).status).toBe(400);
  });

  it('keeps purposes and users separate', async () => {
    expect(verifyChallenge(issueChallenge('login'), 'register')).toBe(false);
    expect(verifyChallenge(issueChallenge('register', U1), 'login')).toBe(false);
    expect(verifyChallenge(issueChallenge('register', U1), 'register', U2)).toBe(false);
    expect(verifyChallenge(issueChallenge('register', U1), 'register', U1)).toBe(true);
    const a = new SoftAuthenticator();
    // login challenge used for register
    authState.sessionUser = { id: U1, email: 'a@b.c' };
    const bad = await handleRegisterVerify(req('register-verify', { response: a.create({ challenge: await loginChallenge() }) }));
    expect(bad.status).toBe(400);
    // register challenge used for login
    await register(a);
    const regChallenge = issueChallenge('register', U1);
    expect((await handleLoginVerify(req('login-verify', { response: a.get(regChallenge) }))).status).toBe(400);
  });

  it('rejects a register challenge issued for another user', async () => {
    const a = new SoftAuthenticator();
    authState.sessionUser = { id: U2, email: 'u2@example.com' };
    const opts = (await json(await handleRegisterOptions(req('register-options', {})))).options;
    authState.sessionUser = { id: U1, email: 'u1@example.com' };
    const res = await handleRegisterVerify(req('register-verify', { response: a.create(opts) }));
    expect(res.status).toBe(400);
    expect(db.restore_credentials ?? []).toHaveLength(0);
  });

  it('rejects wrong origin and wrong rpId', async () => {
    const a = new SoftAuthenticator(); await register(a);
    expect((await handleLoginVerify(req('login-verify', { response: a.get(await loginChallenge(), { origin: OTHER_ORIGIN }) }))).status).toBe(400);
    expect((await handleLoginVerify(req('login-verify', { response: a.get(await loginChallenge(), { rpId: 'evil.com' }) }))).status).toBe(400);
    authState.sessionUser = { id: U1, email: 'a@b.c' };
    const opts = (await json(await handleRegisterOptions(req('register-options', {})))).options;
    const b = new SoftAuthenticator();
    expect((await handleRegisterVerify(req('register-verify', { response: b.create(opts, { origin: OTHER_ORIGIN }) }))).status).toBe(400);
    expect((await handleRegisterVerify(req('register-verify', { response: b.create(opts, { rpId: 'evil.com' }) }))).status).toBe(400);
  });

  it('rejects tampered signature and mismatched userHandle', async () => {
    const a = new SoftAuthenticator(); await register(a);
    expect((await handleLoginVerify(req('login-verify', { response: a.get(await loginChallenge(), { tamper: true }) }))).status).toBe(400);
    expect((await handleLoginVerify(req('login-verify', { response: a.get(await loginChallenge(), { userHandle: userHandleFor(U2) }) }))).status).toBe(400);
  });

  it('returns RESTORE_KEY_INVALID for revoked keys and deleted or banned users', async () => {
    const a = new SoftAuthenticator(); await register(a);
    expect((await handleRevoke(req('revoke', { credentialId: b64u(a.credId) }))).status).toBe(200);
    expect((await handleRevoke(req('revoke', { credentialId: b64u(a.credId) }))).status).toBe(200); // idempotent
    let res = await handleLoginVerify(req('login-verify', { response: a.get(await loginChallenge()) }));
    expect(res.status).toBe(401);
    expect((await json(res)).error).toBe('RESTORE_KEY_INVALID');

    const b = new SoftAuthenticator(); await register(b);
    delete adminUsers[U1];
    res = await handleLoginVerify(req('login-verify', { response: b.get(await loginChallenge()) }));
    expect(res.status).toBe(401);
    expect(res.cookies.getAll()).toHaveLength(0);

    adminUsers[U1] = { id: U1, email: 'x@y.z', banned_until: new Date(Date.now() + 1e7).toISOString() };
    res = await handleLoginVerify(req('login-verify', { response: b.get(await loginChallenge()) }));
    expect((await json(res)).error).toBe('RESTORE_KEY_INVALID');
  });

  it('fails without cookies when the issued session belongs to someone else', async () => {
    const a = new SoftAuthenticator(); await register(a);
    otpUserOverride = U2;
    const res = await handleLoginVerify(req('login-verify', { response: a.get(await loginChallenge()) }));
    expect(res.status).toBe(500);
    expect(res.cookies.getAll()).toHaveLength(0);
  });

  it('is disabled without configured origins and never accepts any origin', async () => {
    process.env.RESTORE_ANDROID_ORIGINS = '';
    expect((await handleLoginOptions()).status).toBe(503);
    expect((await json(await handleLoginOptions())).error).toBe('RESTORE_DISABLED');
    process.env.RESTORE_ANDROID_ORIGINS = '*';
    expect((await handleLoginOptions()).status).toBe(503);
  });

  it('never reassigns another user\'s credential id', async () => {
    const a = new SoftAuthenticator(); await register(a, U1);
    const { res } = await register(a, U2);
    expect(res.status).toBe(400);
    expect(db.restore_credentials[0].user_id).toBe(U1);
  });

  it('does not let a user revoke another user\'s key', async () => {
    const a = new SoftAuthenticator(); await register(a, U1);
    authState.sessionUser = { id: U2, email: 'u2@example.com' };
    await handleRevoke(req('revoke', { credentialId: b64u(a.credId) }));
    expect(db.restore_credentials).toHaveLength(1);
  });

  it('caps keys per user at 10, evicting the oldest', async () => {
    const first = new SoftAuthenticator();
    await register(first);
    db.restore_credentials[0].created_at = '2000-01-01T00:00:00.000Z';
    for (let i = 0; i < 10; i++) await register(new SoftAuthenticator());
    expect(db.restore_credentials).toHaveLength(10);
    expect(db.restore_credentials.some((r) => r.credential_id === b64u(first.credId))).toBe(false);
  });

  it('requires sign-in, same origin and an email for registration', async () => {
    authState.sessionUser = null;
    expect((await handleRegisterOptions(req('register-options', {}))).status).toBe(401);
    authState.sessionUser = { id: U1, email: 'a@b.c' };
    expect((await handleRegisterOptions(req('register-options', {}, { origin: 'https://evil.com' }))).status).toBe(403);
    expect((await handleRegisterOptions(req('register-options', {}, { origin: 'https://gijilai.com' }))).status).toBe(200);
    authState.sessionUser = { id: U1 };
    expect((await handleRegisterOptions(req('register-options', {}))).status).toBe(409);
  });

  it('rejects malformed and oversized bodies', async () => {
    expect((await handleLoginVerify(req('login-verify', 'not json'))).status).toBe(400);
    expect((await handleLoginVerify(req('login-verify', { response: 'x' }))).status).toBe(400);
    expect((await handleLoginVerify(req('login-verify', { response: { id: 'a'.repeat(20000) } }))).status).toBe(400);
  });
});
