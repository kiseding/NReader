import { createHash, createHmac, randomBytes, scryptSync, timingSafeEqual } from 'node:crypto';
import { mkdirSync, existsSync, readFileSync, writeFileSync, unlinkSync, statSync } from 'node:fs';
import { createServer } from 'node:http';
import { join, resolve } from 'node:path';
import { DatabaseSync } from 'node:sqlite';

const HOST = process.env.HOST || '127.0.0.1';
const PORT = Number(process.env.PORT || 8787);
const DATA_DIR = resolve(process.env.DATA_DIR || './data');
const ALLOW_REGISTRATION = (process.env.ALLOW_REGISTRATION || 'false').toLowerCase() === 'true';
const ADMIN_USERNAME = (process.env.ADMIN_USERNAME || '').trim();
const ADMIN_PASSWORD = process.env.ADMIN_PASSWORD || '';
const MAX_JSON_BYTES = 16 * 1024 * 1024;
const MAX_BLOB_BYTES = 256 * 1024 * 1024;
const VERSION = '1.0.0';

mkdirSync(DATA_DIR, { recursive: true });
const BLOBS_DIR = join(DATA_DIR, 'blobs');
mkdirSync(BLOBS_DIR, { recursive: true });

// 持久化 JWT 密钥，容器重启后已有登录凭证仍然有效。
const secretPath = join(DATA_DIR, '.jwt_secret');
const JWT_SECRET = existsSync(secretPath)
  ? readFileSync(secretPath, 'utf8').trim()
  : (() => {
      const generated = randomBytes(32).toString('hex');
      writeFileSync(secretPath, generated, { mode: 0o600 });
      return generated;
    })();

const db = new DatabaseSync(join(DATA_DIR, 'night_reader_sync.sqlite'));
db.exec(`
  PRAGMA journal_mode = WAL;
  CREATE TABLE IF NOT EXISTS users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    username TEXT NOT NULL UNIQUE COLLATE NOCASE,
    password_hash TEXT NOT NULL,
    role TEXT NOT NULL DEFAULT 'user',
    token_version INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS sync_files (
    user_id INTEGER NOT NULL,
    name TEXT NOT NULL,
    content TEXT NOT NULL,
    etag TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, name),
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
  );
`);

function hashPassword(password) {
  const salt = randomBytes(16).toString('hex');
  const derived = scryptSync(password, salt, 64).toString('hex');
  return `${salt}:${derived}`;
}

function verifyPassword(password, stored) {
  const [salt, expected] = String(stored).split(':');
  if (!salt || !expected) return false;
  const actual = scryptSync(password, salt, 64);
  const expectedBuf = Buffer.from(expected, 'hex');
  return actual.length === expectedBuf.length && timingSafeEqual(actual, expectedBuf);
}

function signToken(payload) {
  const header = Buffer.from(JSON.stringify({ alg: 'HS256', typ: 'JWT' })).toString('base64url');
  const body = Buffer.from(
    JSON.stringify({ ...payload, iat: Math.floor(Date.now() / 1000) }),
  ).toString('base64url');
  const sig = createHmac('sha256', JWT_SECRET).update(`${header}.${body}`).digest('base64url');
  return `${header}.${body}.${sig}`;
}

function verifyToken(token) {
  const parts = String(token || '').split('.');
  if (parts.length !== 3) return null;
  const [header, body, sig] = parts;
  const expected = createHmac('sha256', JWT_SECRET).update(`${header}.${body}`).digest('base64url');
  const sigBuf = Buffer.from(sig);
  const expBuf = Buffer.from(expected);
  if (sigBuf.length !== expBuf.length || !timingSafeEqual(sigBuf, expBuf)) return null;
  try {
    return JSON.parse(Buffer.from(body, 'base64url').toString('utf8'));
  } catch {
    return null;
  }
}

if (ADMIN_USERNAME && ADMIN_PASSWORD) {
  const existing = db.prepare('SELECT id FROM users WHERE username = ?').get(ADMIN_USERNAME);
  if (!existing) {
    db.prepare(
      'INSERT INTO users (username, password_hash, role, token_version, created_at) VALUES (?, ?, ?, 0, ?)',
    ).run(ADMIN_USERNAME, hashPassword(ADMIN_PASSWORD), 'admin', Date.now());
    console.log(`[sync-server] Initialized admin account: ${ADMIN_USERNAME}`);
  }
}

function sendJson(res, status, data, extraHeaders = {}) {
  const body = JSON.stringify(data);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(body),
    ...extraHeaders,
  });
  res.end(body);
}

async function readBody(req, maxBytes) {
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > maxBytes) {
      const err = new Error('Payload too large');
      err.status = 413;
      throw err;
    }
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

function authenticate(req) {
  const auth = req.headers.authorization || '';
  const match = /^Bearer\s+(.+)$/i.exec(auth);
  if (!match) return null;
  const claims = verifyToken(match[1]);
  if (!claims || typeof claims.sub !== 'number') return null;
  const user = db
    .prepare('SELECT id, username, role, token_version FROM users WHERE id = ?')
    .get(claims.sub);
  if (!user || user.token_version !== claims.ver) return null;
  return user;
}

function safeName(raw) {
  const name = decodeURIComponent(raw || '').trim();
  if (!name || name.length > 180 || name.includes('..') || name.includes('/') || name.includes('\\')) {
    return null;
  }
  return name;
}

function blobPath(userId, name) {
  const dir = join(BLOBS_DIR, String(userId));
  mkdirSync(dir, { recursive: true });
  const digest = createHash('sha256').update(name).digest('hex');
  return join(dir, digest);
}

const server = createServer(async (req, res) => {
  try {
    const url = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);
    const path = url.pathname;
    const method = req.method || 'GET';

    if (method === 'GET' && path === '/api/health') {
      return sendJson(res, 200, { status: 'ok', service: 'night-reader-sync', version: VERSION });
    }
    if (method === 'GET' && path === '/api/ping') {
      return sendJson(res, 200, { ok: true });
    }
    if (method === 'GET' && path === '/api/version') {
      return sendJson(res, 200, { version: VERSION });
    }

    if (method === 'POST' && path === '/api/user/login') {
      const body = JSON.parse((await readBody(req, 64 * 1024)).toString('utf8') || '{}');
      const username = String(body.username || '').trim();
      const password = String(body.password || '');
      const user = db.prepare('SELECT * FROM users WHERE username = ?').get(username);
      if (!user || !verifyPassword(password, user.password_hash)) {
        return sendJson(res, 401, { error: '用户名或密码错误' });
      }
      const token = signToken({ sub: user.id, username: user.username, role: user.role, ver: user.token_version });
      return sendJson(res, 200, { token, username: user.username, role: user.role });
    }

    if (method === 'POST' && path === '/api/user/register') {
      if (!ALLOW_REGISTRATION) {
        return sendJson(res, 403, { error: '服务器已关闭公开注册，请联系管理员创建账号' });
      }
      const body = JSON.parse((await readBody(req, 64 * 1024)).toString('utf8') || '{}');
      const username = String(body.username || '').trim();
      const password = String(body.password || '');
      if (username.length < 3 || username.length > 64) {
        return sendJson(res, 400, { error: '用户名长度需为 3-64 个字符' });
      }
      if (password.length < 6 || password.length > 128) {
        return sendJson(res, 400, { error: '密码长度需为 6-128 个字符' });
      }
      const exists = db.prepare('SELECT id FROM users WHERE username = ?').get(username);
      if (exists) return sendJson(res, 409, { error: '用户名已存在' });
      const info = db
        .prepare('INSERT INTO users (username, password_hash, role, token_version, created_at) VALUES (?, ?, ?, 0, ?)')
        .run(username, hashPassword(password), 'user', Date.now());
      const userId = Number(info.lastInsertRowid);
      const token = signToken({ sub: userId, username, role: 'user', ver: 0 });
      return sendJson(res, 201, { token, username, role: 'user' });
    }

    const user = authenticate(req);
    if (!user) return sendJson(res, 401, { error: '登录已失效，请重新登录' });

    if ((method === 'GET' || method === 'POST') && path === '/api/user/auth/verify') {
      return sendJson(res, 200, { valid: true, username: user.username, role: user.role });
    }

    if (method === 'POST' && path === '/api/user/password') {
      const body = JSON.parse((await readBody(req, 64 * 1024)).toString('utf8') || '{}');
      const oldPassword = String(body.oldPassword || '');
      const newPassword = String(body.newPassword || '');
      if (newPassword.length < 6 || newPassword.length > 128) {
        return sendJson(res, 400, { error: '新密码长度需为 6-128 个字符' });
      }
      const row = db.prepare('SELECT password_hash FROM users WHERE id = ?').get(user.id);
      if (!row || !verifyPassword(oldPassword, row.password_hash)) {
        return sendJson(res, 401, { error: '当前密码不正确' });
      }
      db.prepare('UPDATE users SET password_hash = ? WHERE id = ?').run(hashPassword(newPassword), user.id);
      return sendJson(res, 200, { ok: true });
    }

    if (path.startsWith('/api/sync/files/')) {
      const name = safeName(path.slice('/api/sync/files/'.length));
      if (!name) return sendJson(res, 400, { error: '非法文件名' });

      if (method === 'HEAD') {
        const row = db.prepare('SELECT etag FROM sync_files WHERE user_id = ? AND name = ?').get(user.id, name);
        if (!row) {
          res.writeHead(404);
          return res.end();
        }
        res.writeHead(200, { ETag: row.etag });
        return res.end();
      }

      if (method === 'GET') {
        const row = db.prepare('SELECT content, etag FROM sync_files WHERE user_id = ? AND name = ?').get(user.id, name);
        if (!row) return sendJson(res, 404, { error: 'not_found' });
        const buf = Buffer.from(row.content, 'utf8');
        res.writeHead(200, {
          'Content-Type': 'application/json; charset=utf-8',
          'Content-Length': buf.length,
          ETag: row.etag,
        });
        return res.end(buf);
      }

      if (method === 'PUT') {
        const buf = await readBody(req, MAX_JSON_BYTES);
        const content = buf.toString('utf8');
        const current = db.prepare('SELECT etag FROM sync_files WHERE user_id = ? AND name = ?').get(user.id, name);
        const ifNoneMatch = req.headers['if-none-match'];
        const ifMatch = req.headers['if-match'];
        if (ifNoneMatch === '*' && current) {
          return sendJson(res, 412, { error: 'conflict' });
        }
        if (ifMatch && (!current || current.etag !== ifMatch)) {
          return sendJson(res, 412, { error: 'conflict' });
        }
        const etag = `"${createHash('sha256').update(buf).digest('hex').slice(0, 24)}"`;
        db.prepare(
          `INSERT INTO sync_files (user_id, name, content, etag, updated_at)
           VALUES (?, ?, ?, ?, ?)
           ON CONFLICT(user_id, name) DO UPDATE SET content = excluded.content, etag = excluded.etag, updated_at = excluded.updated_at`,
        ).run(user.id, name, content, etag, Date.now());
        return sendJson(res, 200, { ok: true, etag }, { ETag: etag });
      }

      if (method === 'DELETE') {
        db.prepare('DELETE FROM sync_files WHERE user_id = ? AND name = ?').run(user.id, name);
        res.writeHead(204);
        return res.end();
      }
    }

    if (path.startsWith('/api/sync/blobs/')) {
      const name = safeName(path.slice('/api/sync/blobs/'.length));
      if (!name) return sendJson(res, 400, { error: '非法文件名' });
      const target = blobPath(user.id, name);

      if (method === 'GET') {
        if (!existsSync(target)) return sendJson(res, 404, { error: 'not_found' });
        const stats = statSync(target);
        res.writeHead(200, {
          'Content-Type': 'application/octet-stream',
          'Content-Length': stats.size,
        });
        return res.end(readFileSync(target));
      }

      if (method === 'PUT') {
        const buf = await readBody(req, MAX_BLOB_BYTES);
        writeFileSync(target, buf);
        return sendJson(res, 200, { ok: true, size: buf.length });
      }

      if (method === 'DELETE') {
        if (existsSync(target)) unlinkSync(target);
        res.writeHead(204);
        return res.end();
      }
    }

    return sendJson(res, 404, { error: '接口不存在' });
  } catch (err) {
    const status = err && typeof err.status === 'number' ? err.status : 500;
    console.error('[sync-server] error:', err?.message || err);
    return sendJson(res, status, { error: status === 413 ? '请求体过大' : '服务器内部错误' });
  }
});

server.listen(PORT, HOST, () => {
  console.log(`[sync-server] Night-Reader sync server v${VERSION} listening on http://${HOST}:${PORT}`);
});
