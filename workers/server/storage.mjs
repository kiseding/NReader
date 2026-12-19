import {
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { RateLimiterDO } from '../src/middleware/rateLimitDO';

function transaction(db, action) {
  db.exec('BEGIN IMMEDIATE');
  try {
    const result = action();
    db.exec('COMMIT');
    return result;
  } catch (error) {
    db.exec('ROLLBACK');
    throw error;
  }
}

function migrate(db) {
  const dir = new URL('../migrations/', import.meta.url);
  transaction(db, () => {
    db.exec(`
      CREATE TABLE IF NOT EXISTS local_migrations (name TEXT PRIMARY KEY);
      CREATE TABLE IF NOT EXISTS local_kv (key TEXT PRIMARY KEY, value TEXT NOT NULL, expires INTEGER);
      CREATE INDEX IF NOT EXISTS local_kv_expiry ON local_kv(expires) WHERE expires IS NOT NULL;
    `);
    const applied = db.prepare('SELECT 1 FROM local_migrations WHERE name = ?');
    const record = db.prepare('INSERT INTO local_migrations(name) VALUES (?)');
    for (const name of readdirSync(dir).filter((n) => n.endsWith('.sql')).sort()) {
      if (applied.get(name)) continue;
      db.exec(readFileSync(new URL(name, dir), 'utf8'));
      record.run(name);
    }
  });
}

function databaseBinding(db) {
  function prepare(sql, args = []) {
    function execute() {
      const stmt = db.prepare(sql);
      if (stmt.columns().length) return { success: true, results: stmt.all(...args), meta: {} };
      const { changes, lastInsertRowid } = stmt.run(...args);
      return {
        success: true,
        results: [],
        meta: { changes, last_row_id: Number(lastInsertRowid) },
      };
    }
    return {
      bind: (...values) => prepare(sql, values),
      async first() {
        return db.prepare(sql).get(...args) ?? null;
      },
      async all() {
        return execute();
      },
      async run() {
        return execute();
      },
      execute,
    };
  }
  return {
    prepare,
    async batch(statements) {
      return transaction(db, () => statements.map((stmt) => stmt.execute()));
    },
  };
}

function cacheBinding(db) {
  const read = db.prepare(
    'SELECT value FROM local_kv WHERE key = ? AND (expires IS NULL OR expires > ?)',
  );
  const write = db.prepare(
    'INSERT OR REPLACE INTO local_kv(key, value, expires) VALUES (?, ?, ?)',
  );
  const remove = db.prepare('DELETE FROM local_kv WHERE key = ?');
  return {
    async get(key, type) {
      const raw = read.get(key, Date.now())?.value ?? null;
      if (raw == null) return null;
      if (type === 'arrayBuffer') {
        const buf = Buffer.from(raw, 'base64');
        return buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength);
      }
      return raw;
    },
    async put(key, value, { expirationTtl } = {}) {
      const encoded =
        value instanceof ArrayBuffer
          ? Buffer.from(value).toString('base64')
          : ArrayBuffer.isView(value)
            ? Buffer.from(value.buffer, value.byteOffset, value.byteLength).toString('base64')
            : String(value);
      write.run(
        key,
        encoded,
        expirationTtl == null ? null : Date.now() + expirationTtl * 1000,
      );
    },
    async delete(key) {
      remove.run(key);
    },
  };
}

function diskBlobsBinding(blobsDir) {
  mkdirSync(blobsDir, { recursive: true, mode: 0o700 });
  const filePath = (key) => join(blobsDir, key.replace(/[^a-zA-Z0-9._-]/g, '_'));
  return {
    async get(key) {
      const target = filePath(key);
      if (!existsSync(target)) return null;
      const stats = statSync(target);
      return {
        size: stats.size,
        async arrayBuffer() {
          const buf = readFileSync(target);
          return buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength);
        },
      };
    },
    async put(key, value) {
      const target = filePath(key);
      const buf =
        value instanceof ArrayBuffer
          ? Buffer.from(value)
          : ArrayBuffer.isView(value)
            ? Buffer.from(value.buffer, value.byteOffset, value.byteLength)
            : Buffer.from(await new Response(value).arrayBuffer());
      writeFileSync(target, buf);
    },
    async delete(key) {
      const target = filePath(key);
      if (existsSync(target)) unlinkSync(target);
    },
  };
}

function rateLimiterBinding(cache) {
  const pending = new Map();
  async function dispatch(key, request) {
    const entries = JSON.parse((await cache.get(key)) ?? '[]');
    const buckets = new Map(entries.filter(([, v]) => v.resetAt > Date.now()));
    const storage = {
      get: (name) => buckets.get(name),
      list: ({ prefix, startAfter = '', limit }) =>
        new Map(
          [...buckets]
            .filter(([name]) => name.startsWith(prefix) && name > startAfter)
            .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
            .slice(0, limit),
        ),
      put: (values) => Object.entries(values).forEach(([name, v]) => buckets.set(name, v)),
      delete: (names) => names.forEach((name) => buckets.delete(name)),
      deleteAll: () => buckets.clear(),
      setAlarm() {},
      deleteAlarm() {},
    };
    const response = await new RateLimiterDO({ storage }).fetch(request);
    if (buckets.size === 0) await cache.delete(key);
    else {
      const expiry = Math.max(...[...buckets.values()].map((v) => v.resetAt));
      await cache.put(key, JSON.stringify([...buckets]), {
        expirationTtl: Math.ceil((expiry - Date.now()) / 1000),
      });
    }
    return response;
  }
  return {
    idFromName: (name) => `local:rate:${name}`,
    get: (key) => ({
      async fetch(url, init) {
        const previous = pending.get(key) ?? Promise.resolve();
        const current = previous
          .catch(() => {})
          .then(() => dispatch(key, new Request(url, init)));
        pending.set(key, current);
        try {
          return await current;
        } finally {
          if (pending.get(key) === current) pending.delete(key);
        }
      },
    }),
  };
}

export function openStorage(directory) {
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const db = new DatabaseSync(join(directory, 'night_reader_sync.sqlite'));
  db.exec('PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;');
  migrate(db);
  const cache = cacheBinding(db);
  const clean = db.prepare('DELETE FROM local_kv WHERE expires <= ?');
  const timer = setInterval(() => clean.run(Date.now()), 60_000).unref();
  return {
    bindings: {
      DB: databaseBinding(db),
      CACHE: cache,
      BLOBS: diskBlobsBinding(join(directory, 'blobs')),
      RATE_LIMITER: rateLimiterBinding(cache),
    },
    close() {
      clearInterval(timer);
      db.close();
    },
  };
}
