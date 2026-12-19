import type { Env } from '../lib/response';

let schemaVerified = false;

export function __resetSchemaReadyCache(): void {
  schemaVerified = false;
}

export async function checkSchemaReady(
  env: Env,
): Promise<{ ready: true } | { ready: false; reason: string }> {
  if (schemaVerified) return { ready: true };
  try {
    const tables = await env.DB.prepare(
      `SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('users', 'system_settings', 'sync_files')`,
    ).all<{ name: string }>();
    const names = new Set((tables.results ?? []).map((row) => row.name));
    for (const required of ['users', 'system_settings', 'sync_files']) {
      if (!names.has(required)) {
        return { ready: false, reason: `missing table: ${required}` };
      }
    }
    schemaVerified = true;
    return { ready: true };
  } catch (error: unknown) {
    return {
      ready: false,
      reason: error instanceof Error ? error.message : String(error),
    };
  }
}
