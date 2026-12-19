import { type Env, jsonResponse } from '../lib/response';
import { authenticateRequest } from '../utils/auth';

const MAX_SYNC_FILE_BYTES = 16 * 1024 * 1024;
const MAX_KV_BLOB_BYTES = 20 * 1024 * 1024;
const MAX_R2_BLOB_BYTES = 256 * 1024 * 1024;

function parseSafeName(raw: string): string | null {
  try {
    const name = decodeURIComponent(raw).trim();
    if (
      !name ||
      name.length > 180 ||
      name.includes('..') ||
      name.includes('/') ||
      name.includes('\\')
    ) {
      return null;
    }
    return name;
  } catch {
    return null;
  }
}

async function computeEtag(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', bytes as BufferSource);
  const hex = Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
    .slice(0, 24);
  return `"${hex}"`;
}

async function blobKey(userId: number, name: string): Promise<string> {
  const digest = await crypto.subtle.digest(
    'SHA-256',
    new TextEncoder().encode(name) as BufferSource,
  );
  const hex = Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
  return `blob:${userId}:${hex}`;
}

export async function handleSyncFile(
  request: Request,
  rawName: string,
  env: Env,
): Promise<Response> {
  const user = await authenticateRequest(request, env);
  if (!user) return jsonResponse({ error: '登录已失效，请重新登录' }, 401);

  const name = parseSafeName(rawName);
  if (!name) return jsonResponse({ error: '非法文件名' }, 400);

  const method = request.method.toUpperCase();

  if (method === 'HEAD') {
    const row = await env.DB.prepare(
      'SELECT etag FROM sync_files WHERE user_id = ? AND name = ?',
    )
      .bind(user.id, name)
      .first<{ etag: string }>();
    if (!row) return new Response(null, { status: 404 });
    return new Response(null, { status: 200, headers: { ETag: row.etag } });
  }

  if (method === 'GET') {
    const row = await env.DB.prepare(
      'SELECT content, etag FROM sync_files WHERE user_id = ? AND name = ?',
    )
      .bind(user.id, name)
      .first<{ content: string; etag: string }>();
    if (!row) return jsonResponse({ error: 'not_found' }, 404);
    return new Response(row.content, {
      status: 200,
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        ETag: row.etag,
      },
    });
  }

  if (method === 'PUT') {
    const buf = new Uint8Array(await request.arrayBuffer());
    if (buf.byteLength > MAX_SYNC_FILE_BYTES) {
      return jsonResponse({ error: '同步文件超出大小限制' }, 413);
    }
    const content = new TextDecoder().decode(buf);
    const etag = await computeEtag(buf);
    const now = Date.now();
    const ifNoneMatch = request.headers.get('If-None-Match');
    const ifMatch = request.headers.get('If-Match');

    if (ifNoneMatch === '*') {
      const inserted = await env.DB.prepare(
        `INSERT OR IGNORE INTO sync_files (user_id, name, content, etag, updated_at)
         VALUES (?, ?, ?, ?, ?)`,
      )
        .bind(user.id, name, content, etag, now)
        .run();
      if ((inserted.meta.changes ?? 0) === 0) {
        return jsonResponse({ error: 'conflict' }, 412);
      }
      return jsonResponse({ ok: true, etag }, 200, { ETag: etag });
    }

    if (ifMatch) {
      const updated = await env.DB.prepare(
        `UPDATE sync_files SET content = ?, etag = ?, updated_at = ?
         WHERE user_id = ? AND name = ? AND etag = ?`,
      )
        .bind(content, etag, now, user.id, name, ifMatch)
        .run();
      if ((updated.meta.changes ?? 0) === 0) {
        return jsonResponse({ error: 'conflict' }, 412);
      }
      return jsonResponse({ ok: true, etag }, 200, { ETag: etag });
    }

    await env.DB.prepare(
      `INSERT INTO sync_files (user_id, name, content, etag, updated_at)
       VALUES (?, ?, ?, ?, ?)
       ON CONFLICT(user_id, name) DO UPDATE SET
         content = excluded.content,
         etag = excluded.etag,
         updated_at = excluded.updated_at`,
    )
      .bind(user.id, name, content, etag, now)
      .run();
    return jsonResponse({ ok: true, etag }, 200, { ETag: etag });
  }

  if (method === 'DELETE') {
    await env.DB.prepare('DELETE FROM sync_files WHERE user_id = ? AND name = ?')
      .bind(user.id, name)
      .run();
    return new Response(null, { status: 204 });
  }

  return jsonResponse({ error: 'Method Not Allowed' }, 405);
}

export async function handleSyncBlob(
  request: Request,
  rawName: string,
  env: Env,
): Promise<Response> {
  const user = await authenticateRequest(request, env);
  if (!user) return jsonResponse({ error: '登录已失效，请重新登录' }, 401);

  const name = parseSafeName(rawName);
  if (!name) return jsonResponse({ error: '非法文件名' }, 400);

  const key = await blobKey(user.id, name);
  const method = request.method.toUpperCase();

  // 优先使用 R2 / 自建磁盘 BLOBS 绑定；未绑定时对 ≤20 MiB 文件自动回退 KV 存储。
  if (env.BLOBS) {
    if (method === 'GET') {
      const obj = await env.BLOBS.get(key);
      if (!obj) return jsonResponse({ error: 'not_found' }, 404);
      const data = await obj.arrayBuffer();
      return new Response(data, {
        status: 200,
        headers: {
          'Content-Type': 'application/octet-stream',
          'Content-Length': String(data.byteLength),
        },
      });
    }
    if (method === 'PUT') {
      const data = await request.arrayBuffer();
      if (data.byteLength > MAX_R2_BLOB_BYTES) {
        return jsonResponse({ error: '本地书文件超出大小限制' }, 413);
      }
      await env.BLOBS.put(key, data);
      return jsonResponse({ ok: true, size: data.byteLength });
    }
    if (method === 'DELETE') {
      await env.BLOBS.delete(key);
      return new Response(null, { status: 204 });
    }
    return jsonResponse({ error: 'Method Not Allowed' }, 405);
  }

  if (method === 'GET') {
    const data = await env.CACHE.get(key, 'arrayBuffer');
    if (!data) return jsonResponse({ error: 'not_found' }, 404);
    return new Response(data, {
      status: 200,
      headers: {
        'Content-Type': 'application/octet-stream',
        'Content-Length': String(data.byteLength),
      },
    });
  }

  if (method === 'PUT') {
    const data = await request.arrayBuffer();
    if (data.byteLength > MAX_KV_BLOB_BYTES) {
      return jsonResponse(
        { error: '文件超过 20 MiB，请在 wrangler.toml 中绑定 R2 存储桶 BLOBS' },
        413,
      );
    }
    await env.CACHE.put(key, data);
    return jsonResponse({ ok: true, size: data.byteLength });
  }

  if (method === 'DELETE') {
    await env.CACHE.delete(key);
    return new Response(null, { status: 204 });
  }

  return jsonResponse({ error: 'Method Not Allowed' }, 405);
}

export async function handleAccountStatus(request: Request, env: Env): Promise<Response> {
  const user = await authenticateRequest(request, env);
  if (!user) return jsonResponse({ error: '登录已失效，请重新登录' }, 401);
  const rows = await env.DB.prepare(
    'SELECT name, etag, updated_at FROM sync_files WHERE user_id = ? ORDER BY name ASC',
  )
    .bind(user.id)
    .all<{ name: string; etag: string; updated_at: number }>();
  return jsonResponse({
    username: user.username,
    role: user.role,
    files: rows.results ?? [],
    blobBackend: env.BLOBS ? 'r2' : 'kv',
  });
}
