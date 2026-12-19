import type { Env } from '../lib/response';

export interface RateLimitRule {
  key: string;
  max: number;
  windowSeconds: number;
}

export interface RateLimitDecision {
  allowed: boolean;
  remaining: number;
  resetAt: number;
  limitedBy?: string;
}

export function clientIp(request: Request): string {
  const ip =
    request.headers.get('CF-Connecting-IP') ||
    request.headers.get('X-Forwarded-For')?.split(',')[0]?.trim() ||
    'unknown';
  return ip.slice(0, 64);
}

export async function checkRateLimit(
  env: Env,
  shardName: string,
  limits: RateLimitRule[],
): Promise<RateLimitDecision> {
  try {
    const id = env.RATE_LIMITER.idFromName(shardName);
    const stub = env.RATE_LIMITER.get(id);
    const resp = await stub.fetch('https://rate-limiter/check', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ limits }),
    });
    if (!resp.ok) {
      return { allowed: true, remaining: 1, resetAt: Date.now() + 60_000 };
    }
    return await resp.json<RateLimitDecision>();
  } catch {
    return { allowed: true, remaining: 1, resetAt: Date.now() + 60_000 };
  }
}

export async function resetRateLimit(
  env: Env,
  shardName: string,
  keys: string[],
): Promise<void> {
  try {
    const id = env.RATE_LIMITER.idFromName(shardName);
    const stub = env.RATE_LIMITER.get(id);
    await stub.fetch('https://rate-limiter/reset', {
      method: 'DELETE',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ keys }),
    });
  } catch {
    // Best effort reset after successful login.
  }
}
