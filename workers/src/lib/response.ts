export interface BlobStoreBinding {
  get(key: string): Promise<{ arrayBuffer(): Promise<ArrayBuffer>; size: number } | null>;
  put(key: string, value: ArrayBuffer | ReadableStream | Uint8Array): Promise<unknown>;
  delete(key: string): Promise<void>;
}

export interface Env {
  DB: D1Database;
  CACHE: KVNamespace;
  RATE_LIMITER: DurableObjectNamespace;
  BLOBS?: R2Bucket | BlobStoreBinding;
  ADMIN_USERNAME?: string;
  ADMIN_PASSWORD?: string;
  ALLOW_REGISTRATION?: string | boolean;
}

export function jsonResponse(
  data: unknown,
  status = 200,
  extraHeaders: Record<string, string> = {},
): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      ...extraHeaders,
    },
  });
}

export function internalServerError(
  error: unknown,
  context: { requestId: string; method: string; path: string },
): Response {
  const message = error instanceof Error ? error.message : String(error);
  console.error({
    event: 'unhandled_error',
    requestId: context.requestId,
    method: context.method,
    path: context.path,
    error: message,
  });
  return jsonResponse({ error: '服务器错误', requestId: context.requestId }, 500);
}
