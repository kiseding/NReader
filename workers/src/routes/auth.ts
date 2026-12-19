import { type Env, jsonResponse } from '../lib/response';
import { checkRateLimit, clientIp, resetRateLimit } from '../middleware/rateLimit';
import { authenticateRequest } from '../utils/auth';
import {
  checkPasswordLength,
  hashPassword,
  signToken,
  verifyPassword,
} from '../utils/jwt';

const USERNAME_PATTERN = /^[\w\-一-鿿]{3,32}$/u;
const MAX_AUTH_BODY = 32 * 1024;
const TOKEN_TTL = '30d';

function registrationAllowed(env: Env): boolean {
  return env.ALLOW_REGISTRATION === true || String(env.ALLOW_REGISTRATION || '').toLowerCase() === 'true';
}

async function readJsonBody(request: Request): Promise<Record<string, unknown> | null> {
  const raw = await request.text();
  if (raw.length > MAX_AUTH_BODY) return null;
  try {
    const parsed = JSON.parse(raw || '{}');
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed)
      ? (parsed as Record<string, unknown>)
      : null;
  } catch {
    return null;
  }
}

let adminSeeded = false;
export function __resetAdminSeedCache(): void {
  adminSeeded = false;
}

export async function seedAdminUser(
  env: Env,
): Promise<{ ready: boolean }> {
  if (adminSeeded) return { ready: true };
  const existingAdmin = await env.DB.prepare(
    `SELECT id FROM users WHERE role = 'admin' LIMIT 1`,
  ).first<{ id: number }>();
  if (existingAdmin) {
    adminSeeded = true;
    return { ready: true };
  }

  const username = (env.ADMIN_USERNAME || '').trim();
  const password = env.ADMIN_PASSWORD || '';
  if (!username || !password) {
    return { ready: false };
  }
  const passCheck = checkPasswordLength(password);
  if (!passCheck.ok) return { ready: false };

  const hash = await hashPassword(password);
  await env.DB.prepare(
    `INSERT OR IGNORE INTO users (username, password_hash, role, token_version, created_at)
     VALUES (?, ?, 'admin', 0, ?)`,
  )
    .bind(username, hash, Date.now())
    .run();
  adminSeeded = true;
  return { ready: true };
}

export async function handleUserLogin(request: Request, env: Env): Promise<Response> {
  const body = await readJsonBody(request);
  if (!body) return jsonResponse({ error: '请求格式无效' }, 400);

  const username = String(body.username || '').trim();
  const password = String(body.password || '');
  if (!username || !password) {
    return jsonResponse({ error: '请输入用户名和密码' }, 400);
  }

  const ip = clientIp(request);
  const accountKey = `account:${username.toLowerCase().slice(0, 32)}`;
  const decision = await checkRateLimit(env, `login:${ip}`, [
    { key: 'ip', max: 20, windowSeconds: 600 },
    ...(USERNAME_PATTERN.test(username)
      ? [{ key: accountKey, max: 10, windowSeconds: 600 }]
      : []),
  ]);
  if (!decision.allowed) {
    return jsonResponse({ error: '登录尝试过于频繁，请稍后再试' }, 429);
  }

  const row = await env.DB.prepare(
    'SELECT id, username, password_hash, role, token_version FROM users WHERE username = ?',
  )
    .bind(username)
    .first<{
      id: number;
      username: string;
      password_hash: string;
      role: string;
      token_version: number;
    }>();

  if (!row || !(await verifyPassword(password, row.password_hash))) {
    return jsonResponse({ error: '用户名或密码错误' }, 401);
  }

  await resetRateLimit(env, `login:${ip}`, [accountKey]);

  const token = await signToken(
    { sub: row.id, username: row.username, role: row.role, ver: row.token_version },
    TOKEN_TTL,
    env,
  );
  return jsonResponse({ token, username: row.username, role: row.role });
}

export async function handleUserRegister(request: Request, env: Env): Promise<Response> {
  if (!registrationAllowed(env)) {
    return jsonResponse({ error: '服务器已关闭公开注册，请联系管理员创建账号' }, 403);
  }

  const ip = clientIp(request);
  const decision = await checkRateLimit(env, `register:${ip}`, [
    { key: 'ip', max: 10, windowSeconds: 3600 },
  ]);
  if (!decision.allowed) {
    return jsonResponse({ error: '注册过于频繁，请稍后再试' }, 429);
  }

  const body = await readJsonBody(request);
  if (!body) return jsonResponse({ error: '请求格式无效' }, 400);

  const username = String(body.username || '').trim();
  const password = String(body.password || '');
  if (!USERNAME_PATTERN.test(username)) {
    return jsonResponse({ error: '用户名需为 3–32 位字母、数字、中文、下划线或连字符' }, 400);
  }
  const passCheck = checkPasswordLength(password);
  if (!passCheck.ok) return jsonResponse({ error: passCheck.reason }, 400);

  const exists = await env.DB.prepare('SELECT id FROM users WHERE username = ?')
    .bind(username)
    .first<{ id: number }>();
  if (exists) return jsonResponse({ error: '该用户名已被占用' }, 409);

  const hash = await hashPassword(password);
  const result = await env.DB.prepare(
    `INSERT INTO users (username, password_hash, role, token_version, created_at)
     VALUES (?, ?, 'user', 0, ?)`,
  )
    .bind(username, hash, Date.now())
    .run();

  const userId = Number(result.meta.last_row_id);
  const token = await signToken(
    { sub: userId, username, role: 'user', ver: 0 },
    TOKEN_TTL,
    env,
  );
  return jsonResponse({ token, username, role: 'user' }, 201);
}

export async function handleUserVerify(request: Request, env: Env): Promise<Response> {
  const user = await authenticateRequest(request, env);
  if (!user) return jsonResponse({ error: '登录已失效，请重新登录' }, 401);
  return jsonResponse({ valid: true, username: user.username, role: user.role });
}

export async function handleChangePassword(request: Request, env: Env): Promise<Response> {
  const user = await authenticateRequest(request, env);
  if (!user) return jsonResponse({ error: '登录已失效，请重新登录' }, 401);

  const body = await readJsonBody(request);
  if (!body) return jsonResponse({ error: '请求格式无效' }, 400);

  const oldPassword = String(body.oldPassword || '');
  const newPassword = String(body.newPassword || '');
  const passCheck = checkPasswordLength(newPassword);
  if (!passCheck.ok) return jsonResponse({ error: passCheck.reason }, 400);

  const row = await env.DB.prepare('SELECT password_hash FROM users WHERE id = ?')
    .bind(user.id)
    .first<{ password_hash: string }>();
  if (!row || !(await verifyPassword(oldPassword, row.password_hash))) {
    return jsonResponse({ error: '当前密码不正确' }, 401);
  }

  const nextHash = await hashPassword(newPassword);
  await env.DB.prepare('UPDATE users SET password_hash = ? WHERE id = ?')
    .bind(nextHash, user.id)
    .run();
  return jsonResponse({ ok: true });
}

export async function handleAdminUsers(
  request: Request,
  url: URL,
  env: Env,
): Promise<Response> {
  const admin = await authenticateRequest(request, env);
  if (!admin) return jsonResponse({ error: '登录已失效，请重新登录' }, 401);
  if (admin.role !== 'admin') return jsonResponse({ error: '需要管理员权限' }, 403);

  const method = request.method.toUpperCase();
  if (method === 'GET') {
    const rows = await env.DB.prepare(
      'SELECT id, username, role, created_at FROM users ORDER BY id ASC',
    ).all<{ id: number; username: string; role: string; created_at: number }>();
    return jsonResponse({ users: rows.results ?? [] });
  }

  if (method === 'POST') {
    const body = await readJsonBody(request);
    if (!body) return jsonResponse({ error: '请求格式无效' }, 400);
    const username = String(body.username || '').trim();
    const password = String(body.password || '');
    const role = body.role === 'admin' ? 'admin' : 'user';
    if (!USERNAME_PATTERN.test(username)) {
      return jsonResponse({ error: '用户名需为 3–32 位有效字符' }, 400);
    }
    const passCheck = checkPasswordLength(password);
    if (!passCheck.ok) return jsonResponse({ error: passCheck.reason }, 400);
    const exists = await env.DB.prepare('SELECT id FROM users WHERE username = ?')
      .bind(username)
      .first<{ id: number }>();
    if (exists) return jsonResponse({ error: '该用户名已存在' }, 409);

    const hash = await hashPassword(password);
    const result = await env.DB.prepare(
      `INSERT INTO users (username, password_hash, role, token_version, created_at)
       VALUES (?, ?, ?, 0, ?)`,
    )
      .bind(username, hash, role, Date.now())
      .run();
    return jsonResponse(
      { id: Number(result.meta.last_row_id), username, role },
      201,
    );
  }

  if (method === 'DELETE') {
    const idParam = url.searchParams.get('id') || url.pathname.split('/').pop() || '';
    const targetId = Number(idParam);
    if (!Number.isInteger(targetId) || targetId < 1) {
      return jsonResponse({ error: '无效的用户 ID' }, 400);
    }
    if (targetId === admin.id) {
      return jsonResponse({ error: '不能删除当前管理员账号' }, 400);
    }
    await env.DB.prepare('DELETE FROM users WHERE id = ?').bind(targetId).run();
    return jsonResponse({ ok: true });
  }

  return jsonResponse({ error: 'Method Not Allowed' }, 405);
}
