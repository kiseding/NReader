import { env, SELF } from 'cloudflare:test';
import { beforeAll, describe, expect, it } from 'vitest';
import { __resetSchemaReadyCache } from '../src/db/schema';
import { __resetAdminSeedCache } from '../src/routes/auth';
import { __resetJwtSecretCache } from '../src/utils/jwt';

const INIT_SQL = [
  `CREATE TABLE IF NOT EXISTS system_settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)`,
  `CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY AUTOINCREMENT, username TEXT NOT NULL UNIQUE COLLATE NOCASE, password_hash TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'user', token_version INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL)`,
  `CREATE TABLE IF NOT EXISTS sync_files (user_id INTEGER NOT NULL, name TEXT NOT NULL, content TEXT NOT NULL, etag TEXT NOT NULL, updated_at INTEGER NOT NULL, PRIMARY KEY (user_id, name), FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE)`,
];

describe('night-reader-sync worker', () => {
  let token = '';

  beforeAll(async () => {
    __resetSchemaReadyCache();
    __resetAdminSeedCache();
    __resetJwtSecretCache();
    for (const stmt of INIT_SQL) {
      await env.DB.prepare(stmt).run();
    }
    env.ADMIN_USERNAME = 'admin';
    env.ADMIN_PASSWORD = 'admin-password-123456';
    env.ALLOW_REGISTRATION = 'true';
  });

  it('responds to /api/health and /api/ping', async () => {
    const health = await SELF.fetch('http://localhost/api/health');
    expect(health.status).toBe(200);
    const data = await health.json<{ status: string }>();
    expect(data.status).toBe('ok');

    const ping = await SELF.fetch('http://localhost/api/ping');
    expect(ping.status).toBe(200);
  });

  it('logs in seeded admin and verifies Bearer token', async () => {
    const login = await SELF.fetch('http://localhost/api/user/login', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username: 'admin', password: 'admin-password-123456' }),
    });
    expect(login.status).toBe(200);
    const body = await login.json<{ token: string; username: string; role: string }>();
    expect(body.token.length).toBeGreaterThan(20);
    expect(body.username).toBe('admin');
    expect(body.role).toBe('admin');
    token = body.token;

    const verify = await SELF.fetch('http://localhost/api/user/auth/verify', {
      headers: { Authorization: `Bearer ${token}` },
    });
    expect(verify.status).toBe(200);
    const verified = await verify.json<{ valid: boolean }>();
    expect(verified.valid).toBe(true);
  });

  it('supports ETag optimistic locking for /api/sync/files/:name', async () => {
    const missing = await SELF.fetch('http://localhost/api/sync/files/bookshelf.json', {
      headers: { Authorization: `Bearer ${token}` },
    });
    expect(missing.status).toBe(404);

    // First write with If-None-Match: * succeeds
    const put1 = await SELF.fetch('http://localhost/api/sync/files/bookshelf.json', {
      method: 'PUT',
      headers: {
        Authorization: `Bearer ${token}`,
        'Content-Type': 'application/json',
        'If-None-Match': '*',
      },
      body: JSON.stringify({ books: ['A'] }),
    });
    expect(put1.status).toBe(200);
    const etag1 = put1.headers.get('ETag');
    expect(etag1).toBeTruthy();

    // Duplicate If-None-Match: * conflicts with 412
    const conflictCreate = await SELF.fetch('http://localhost/api/sync/files/bookshelf.json', {
      method: 'PUT',
      headers: {
        Authorization: `Bearer ${token}`,
        'Content-Type': 'application/json',
        'If-None-Match': '*',
      },
      body: JSON.stringify({ books: ['B'] }),
    });
    expect(conflictCreate.status).toBe(412);

    // Wrong If-Match conflicts with 412
    const conflictUpdate = await SELF.fetch('http://localhost/api/sync/files/bookshelf.json', {
      method: 'PUT',
      headers: {
        Authorization: `Bearer ${token}`,
        'Content-Type': 'application/json',
        'If-Match': '"stale-etag"',
      },
      body: JSON.stringify({ books: ['B'] }),
    });
    expect(conflictUpdate.status).toBe(412);

    // Matching If-Match succeeds
    const put2 = await SELF.fetch('http://localhost/api/sync/files/bookshelf.json', {
      method: 'PUT',
      headers: {
        Authorization: `Bearer ${token}`,
        'Content-Type': 'application/json',
        'If-Match': etag1!,
      },
      body: JSON.stringify({ books: ['A', 'B'] }),
    });
    expect(put2.status).toBe(200);

    const head = await SELF.fetch('http://localhost/api/sync/files/bookshelf.json', {
      method: 'HEAD',
      headers: { Authorization: `Bearer ${token}` },
    });
    expect(head.status).toBe(200);
    expect(head.headers.get('ETag')).toBe(put2.headers.get('ETag'));
  });

  it('stores and retrieves binary blobs via /api/sync/blobs/:name', async () => {
    const payload = new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8]);
    const upload = await SELF.fetch('http://localhost/api/sync/blobs/book1.epub', {
      method: 'PUT',
      headers: {
        Authorization: `Bearer ${token}`,
        'Content-Type': 'application/octet-stream',
      },
      body: payload,
    });
    expect(upload.status).toBe(200);

    const download = await SELF.fetch('http://localhost/api/sync/blobs/book1.epub', {
      headers: { Authorization: `Bearer ${token}` },
    });
    expect(download.status).toBe(200);
    const bytes = new Uint8Array(await download.arrayBuffer());
    expect(Array.from(bytes)).toEqual([1, 2, 3, 4, 5, 6, 7, 8]);
  });
});
