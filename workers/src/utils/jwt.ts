/**
 * Zero-dependency Web Crypto HS256 JWT + PBKDF2-SHA256 password helpers
 * (aligned with koyze-music/workers/src/utils/jwt.ts).
 */
import type { Env } from '../lib/response';

const ISSUER = 'night-reader-sync';
const PBKDF2_ITERATIONS = 100000;
const SALT_LENGTH = 16;
const HASH_LENGTH = 32;

export const PASSWORD_MIN = 6;
export const PASSWORD_MAX = 128;

let cachedSecret: string | null = null;
let secretLoad: Promise<string> | null = null;

export function __resetJwtSecretCache(): void {
  cachedSecret = null;
  secretLoad = null;
}

export async function getJwtSecret(env: Env, initialize = true): Promise<string> {
  if (cachedSecret !== null) return cachedSecret;
  if (secretLoad !== null) return secretLoad;

  secretLoad = (async () => {
    const current = await env.DB.prepare(
      'SELECT value FROM system_settings WHERE key = ?',
    )
      .bind('jwt_secret')
      .first<{ value: string }>();
    if (current?.value) return current.value;
    if (!initialize) throw new Error('JWT secret is not initialized');

    const bytes = crypto.getRandomValues(new Uint8Array(32));
    const candidate = Array.from(bytes)
      .map((b) => b.toString(16).padStart(2, '0'))
      .join('');

    await env.DB.prepare(
      'INSERT OR IGNORE INTO system_settings (key, value) VALUES (?, ?)',
    )
      .bind('jwt_secret', candidate)
      .run();

    const authoritative = await env.DB.prepare(
      'SELECT value FROM system_settings WHERE key = ?',
    )
      .bind('jwt_secret')
      .first<{ value: string }>();
    if (!authoritative?.value) throw new Error('JWT secret initialization failed');
    return authoritative.value;
  })();

  try {
    const value = await secretLoad;
    cachedSecret = value;
    return value;
  } finally {
    secretLoad = null;
  }
}

function base64url(bytes: Uint8Array): string {
  let binary = '';
  for (let i = 0; i < bytes.length; i++) binary += String.fromCharCode(bytes[i]);
  return btoa(binary).replace(/=/g, '').replace(/\+/g, '-').replace(/\//g, '_');
}

function parseBase64url(s: string): Uint8Array {
  let normalized = s.replace(/-/g, '+').replace(/_/g, '/');
  while (normalized.length % 4) normalized += '=';
  return Uint8Array.from(atob(normalized), (c) => c.charCodeAt(0));
}

function parseDuration(s: string): number {
  const m = s.match(/^(\d+)([smhd])$/);
  if (!m) return 86400 * 30;
  const v = parseInt(m[1], 10);
  switch (m[2]) {
    case 's':
      return v;
    case 'm':
      return v * 60;
    case 'h':
      return v * 3600;
    case 'd':
      return v * 86400;
    default:
      return 86400 * 30;
  }
}

async function hmacSign(data: Uint8Array, secret: Uint8Array): Promise<Uint8Array> {
  const key = await crypto.subtle.importKey(
    'raw',
    secret as BufferSource,
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  return new Uint8Array(await crypto.subtle.sign('HMAC', key, data as BufferSource));
}

async function hmacVerify(
  data: Uint8Array,
  sig: Uint8Array,
  secret: Uint8Array,
): Promise<boolean> {
  const key = await crypto.subtle.importKey(
    'raw',
    secret as BufferSource,
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['verify'],
  );
  return crypto.subtle.verify('HMAC', key, sig as BufferSource, data as BufferSource);
}

export async function signToken(
  payload: Record<string, unknown>,
  expiresIn: string,
  env: Env,
): Promise<string> {
  const secret = new TextEncoder().encode(await getJwtSecret(env, true));
  const header = { alg: 'HS256', typ: 'JWT' };
  const now = Math.floor(Date.now() / 1000);
  const claims = { ...payload, iss: ISSUER, iat: now, exp: now + parseDuration(expiresIn) };
  const enc = (obj: object) => base64url(new TextEncoder().encode(JSON.stringify(obj)));
  const data = `${enc(header)}.${enc(claims)}`;
  const sig = await hmacSign(new TextEncoder().encode(data), secret);
  return `${data}.${base64url(sig)}`;
}

export async function verifyToken(
  token: string,
  env: Env,
): Promise<Record<string, unknown> | null> {
  try {
    const secret = new TextEncoder().encode(await getJwtSecret(env, false));
    const parts = token.split('.');
    if (parts.length !== 3) return null;
    const data = `${parts[0]}.${parts[1]}`;
    const sig = parseBase64url(parts[2]);
    const valid = await hmacVerify(new TextEncoder().encode(data), sig, secret);
    if (!valid) return null;
    const payload = JSON.parse(new TextDecoder().decode(parseBase64url(parts[1]))) as Record<
      string,
      unknown
    >;
    if (payload.iss !== ISSUER) return null;
    if (typeof payload.exp === 'number' && payload.exp < Math.floor(Date.now() / 1000)) {
      return null;
    }
    return payload;
  } catch {
    return null;
  }
}

function toHex(buf: ArrayBuffer): string {
  return Array.from(new Uint8Array(buf))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
}

export function checkPasswordLength(
  password: string,
): { ok: true } | { ok: false; reason: string } {
  if (typeof password !== 'string') return { ok: false, reason: '密码格式错误' };
  if (password.length < PASSWORD_MIN) {
    return { ok: false, reason: `密码至少需要 ${PASSWORD_MIN} 位` };
  }
  if (password.length > PASSWORD_MAX) {
    return { ok: false, reason: `密码不能超过 ${PASSWORD_MAX} 位` };
  }
  return { ok: true };
}

export async function hashPassword(password: string): Promise<string> {
  const salt = crypto.getRandomValues(new Uint8Array(SALT_LENGTH));
  const key = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(password),
    'PBKDF2',
    false,
    ['deriveBits'],
  );
  const bits = await crypto.subtle.deriveBits(
    { name: 'PBKDF2', salt, iterations: PBKDF2_ITERATIONS, hash: 'SHA-256' },
    key,
    HASH_LENGTH * 8,
  );
  return `pbkdf2:${toHex(salt.buffer)}:${toHex(bits)}`;
}

export function timingSafeEqual(a: string, b: string): boolean {
  let result = a.length ^ b.length;
  const len = Math.max(a.length, b.length);
  for (let i = 0; i < len; i++) {
    result |= (a.charCodeAt(i) || 0) ^ (b.charCodeAt(i) || 0);
  }
  return result === 0;
}

export async function verifyPassword(
  password: string,
  storedHash: string,
): Promise<boolean> {
  if (typeof password !== 'string' || !storedHash.startsWith('pbkdf2:')) return false;
  const parts = storedHash.split(':');
  if (parts.length !== 3) return false;
  const saltMatches = parts[1].match(/.{2}/g);
  if (!saltMatches) return false;
  const salt = new Uint8Array(saltMatches.map((b) => parseInt(b, 16)));
  const key = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(password),
    'PBKDF2',
    false,
    ['deriveBits'],
  );
  const bits = await crypto.subtle.deriveBits(
    { name: 'PBKDF2', salt, iterations: PBKDF2_ITERATIONS, hash: 'SHA-256' },
    key,
    HASH_LENGTH * 8,
  );
  return timingSafeEqual(toHex(bits), parts[2]);
}
