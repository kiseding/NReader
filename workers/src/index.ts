/**
 * night-reader-sync — Cloudflare Workers & Self-Host Sync Server
 *
 * 与 Night-Reader 的 CloudSyncClient / CloudSyncStore 完全对接，参考 koyze-music/workers 架构：
 *   - 账号认证：/api/user/login, /api/user/register, /api/user/auth/verify, /api/user/password
 *   - 管理员用户管理：/api/admin/users
 *   - ETag 乐观锁同步文件：/api/sync/files/:name
 *   - 本地书二进制原文件同步：/api/sync/blobs/:name
 */
import { checkSchemaReady } from './db/schema';
import { BUILD_DATE, BUILD_SHA } from './generated/version';
import { type Env, internalServerError, jsonResponse } from './lib/response';
import {
  handleAdminUsers,
  handleChangePassword,
  handleUserLogin,
  handleUserRegister,
  handleUserVerify,
  seedAdminUser,
} from './routes/auth';
import {
  handleAccountStatus,
  handleSyncBlob,
  handleSyncFile,
} from './routes/sync';

export { RateLimiterDO } from './middleware/rateLimitDO';

const VERSION = `${BUILD_SHA} (${BUILD_DATE})`;

function corsResponse(resp: Response, request: Request): Response {
  const headers = new Headers(resp.headers);
  const origin = request.headers.get('Origin');
  headers.set('Access-Control-Allow-Origin', origin || '*');
  if (origin) headers.set('Vary', 'Origin');
  headers.set('Access-Control-Allow-Methods', 'GET, HEAD, POST, PUT, DELETE, OPTIONS');
  headers.set(
    'Access-Control-Allow-Headers',
    'Content-Type, Authorization, If-Match, If-None-Match',
  );
  headers.set('Access-Control-Expose-Headers', 'ETag, X-Request-ID');
  headers.set('Access-Control-Max-Age', '86400');
  headers.set('X-Content-Type-Options', 'nosniff');
  return new Response(resp.body, { status: resp.status, headers });
}

function withRequestId(response: Response, requestId: string): Response {
  if (response.headers.get('X-Request-ID')) return response;
  const headers = new Headers(response.headers);
  headers.set('X-Request-ID', requestId);
  return new Response(response.body, { status: response.status, headers });
}

const seedPaths = new Set([
  '/api/user/login',
  '/api/user/register',
  '/api/user/auth/verify',
]);

export default {
  async fetch(request: Request, env: Env, _ctx?: ExecutionContext): Promise<Response> {
    const requestId = request.headers.get('X-Request-ID') || crypto.randomUUID();
    const url = new URL(request.url);
    const finish = (response: Response): Response =>
      corsResponse(withRequestId(response, requestId), request);

    const pathname = url.pathname.replace(/\/$/, '') || '/';
    const method = request.method.toUpperCase();

    if (method === 'OPTIONS') return finish(new Response(null, { status: 204 }));

    if (!pathname.startsWith('/api/')) {
      return finish(
        jsonResponse({
          name: 'night-reader-sync',
          version: VERSION,
          hint: '请在 Night-Reader 的「备份与同步 → 同步服务器」中填写此地址',
          endpoints: [
            '/api/health',
            '/api/user/login',
            '/api/user/register',
            '/api/sync/files/:name',
            '/api/sync/blobs/:name',
          ],
        }),
      );
    }

    if (method === 'GET' && pathname === '/api/ping') {
      return finish(jsonResponse({ ok: true, service: 'night-reader-sync' }));
    }
    if (method === 'GET' && pathname === '/api/version') {
      return finish(jsonResponse({ version: VERSION }));
    }

    const readiness = await checkSchemaReady(env);
    if (!readiness.ready) {
      console.error({
        event: 'schema_not_ready',
        requestId,
        method,
        path: pathname,
        reason: readiness.reason,
      });
      return finish(jsonResponse({ error: '服务尚未完成数据库迁移', requestId }, 503));
    }

    if (method === 'GET' && pathname === '/api/health') {
      return finish(jsonResponse({ status: 'ok', service: 'night-reader-sync', version: VERSION }));
    }

    let response: Response;
    try {
      if (seedPaths.has(pathname)) {
        const bootstrap = await seedAdminUser(env);
        if (pathname === '/api/user/register' && !bootstrap.ready) {
          return finish(
            jsonResponse({ error: '管理员尚未初始化，请先配置 ADMIN_USERNAME / ADMIN_PASSWORD' }, 503),
          );
        }
      }

      if (pathname === '/api/user/login' && method === 'POST') {
        response = await handleUserLogin(request, env);
      } else if (pathname === '/api/user/register' && method === 'POST') {
        response = await handleUserRegister(request, env);
      } else if (
        pathname === '/api/user/auth/verify' &&
        (method === 'GET' || method === 'POST')
      ) {
        response = await handleUserVerify(request, env);
      } else if (pathname === '/api/user/password' && method === 'POST') {
        response = await handleChangePassword(request, env);
      } else if (pathname === '/api/sync/account-status' && method === 'GET') {
        response = await handleAccountStatus(request, env);
      } else if (pathname.startsWith('/api/admin/users')) {
        response = await handleAdminUsers(request, url, env);
      } else if (pathname.startsWith('/api/sync/files/')) {
        const rawName = pathname.slice('/api/sync/files/'.length);
        response = await handleSyncFile(request, rawName, env);
      } else if (pathname.startsWith('/api/sync/blobs/')) {
        const rawName = pathname.slice('/api/sync/blobs/'.length);
        response = await handleSyncBlob(request, rawName, env);
      } else {
        response = jsonResponse({ error: '接口不存在', method, path: pathname }, 404);
      }
    } catch (error: unknown) {
      response = internalServerError(error, { requestId, method, path: pathname });
    }

    return finish(response);
  },
};
