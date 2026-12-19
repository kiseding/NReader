import type { Env } from '../lib/response';
import { verifyToken } from './jwt';

export interface AuthUser {
  id: number;
  username: string;
  role: 'admin' | 'user';
  tokenVersion: number;
}

export async function authenticateRequest(
  request: Request,
  env: Env,
): Promise<AuthUser | null> {
  const header = request.headers.get('Authorization') || '';
  const match = /^Bearer\s+(.+)$/i.exec(header.trim());
  if (!match) return null;

  const claims = await verifyToken(match[1], env);
  if (!claims || typeof claims.sub !== 'number') return null;

  const row = await env.DB.prepare(
    'SELECT id, username, role, token_version FROM users WHERE id = ?',
  )
    .bind(claims.sub)
    .first<{ id: number; username: string; role: string; token_version: number }>();

  if (!row) return null;
  if (typeof claims.ver !== 'number' || row.token_version !== claims.ver) return null;

  return {
    id: row.id,
    username: row.username,
    role: row.role === 'admin' ? 'admin' : 'user',
    tokenVersion: row.token_version,
  };
}
