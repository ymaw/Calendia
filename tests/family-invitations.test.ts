import test from 'node:test';
import assert from 'node:assert/strict';
import handler from '../api/family-invitations.ts';

test('crea la invitación con credenciales de servidor después de validar al titular', async () => {
  const previousFetch = globalThis.fetch;
  const previousEnv = {
    SUPABASE_URL: process.env.SUPABASE_URL,
    SUPABASE_PUBLISHABLE_KEY: process.env.SUPABASE_PUBLISHABLE_KEY,
    SUPABASE_SERVICE_ROLE_KEY: process.env.SUPABASE_SERVICE_ROLE_KEY,
    BREVO_API_KEY: process.env.BREVO_API_KEY,
    BREVO_SENDER_EMAIL: process.env.BREVO_SENDER_EMAIL,
    BREVO_SENDER_NAME: process.env.BREVO_SENDER_NAME,
    APP_BASE_URL: process.env.APP_BASE_URL
  };
  const calls: Array<{ url: string; init?: RequestInit }> = [];

  Object.assign(process.env, {
    SUPABASE_URL: 'https://example.supabase.co',
    SUPABASE_PUBLISHABLE_KEY: 'sb_publishable_test',
    SUPABASE_SERVICE_ROLE_KEY: 'server_only_service_role_test',
    BREVO_API_KEY: 'brevo_test_key',
    BREVO_SENDER_EMAIL: 'calendia@example.com',
    BREVO_SENDER_NAME: 'Calendia',
    APP_BASE_URL: 'https://calendiapp.example'
  });

  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input);
    calls.push({ url, init });
    if (url.endsWith('/auth/v1/user')) {
      return new Response(JSON.stringify({
        id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
        email: 'owner@example.com',
        email_confirmed_at: '2026-12-24T12:00:00.000Z'
      }), { status: 200, headers: { 'Content-Type': 'application/json' } });
    }
    if (url.endsWith('/rest/v1/rpc/create_family_invitation')) {
      const rpcCalls = calls.filter((call) => call.url.endsWith('/rest/v1/rpc/create_family_invitation')).length;
      if (rpcCalls === 1) return new Response('permission denied for function create_family_invitation', { status: 403 });
      return new Response(JSON.stringify('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'), { status: 200 });
    }
    if (url === 'https://api.brevo.com/v3/smtp/email') {
      return new Response(JSON.stringify({ messageId: 'test' }), { status: 201 });
    }
    return new Response('unexpected request', { status: 500 });
  }) as typeof fetch;

  const response = {
    statusCode: 0,
    body: '',
    headers: {} as Record<string, string>,
    status(code: number) { this.statusCode = code; return this; },
    setHeader(name: string, value: string) { this.headers[name] = value; return this; },
    end(body: string) { this.body = body; }
  };

  try {
    await handler({
      method: 'POST',
      headers: { authorization: 'Bearer owner-access-token' },
      body: {
        family_member_id: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
        email: 'delegate@example.com',
        can_view: true,
        can_create: true,
        can_update: false,
        can_cancel: false
      }
    }, response);

    assert.equal(response.statusCode, 200);
    assert.equal(calls.length, 4);
    const ownerRpcHeaders = calls[1].init?.headers as Record<string, string>;
    assert.equal(ownerRpcHeaders.apikey, 'sb_publishable_test');
    assert.equal(ownerRpcHeaders.Authorization, 'Bearer owner-access-token');
    const serverRpcHeaders = calls[2].init?.headers as Record<string, string>;
    assert.equal(serverRpcHeaders.apikey, 'server_only_service_role_test');
    assert.equal(serverRpcHeaders.Authorization, 'Bearer server_only_service_role_test');
    const rpcBody = JSON.parse(String(calls[2].init?.body)) as { p_token_hash: string };
    assert.match(rpcBody.p_token_hash, /^\\x[0-9a-f]{64}$/);
    assert.equal(calls[3].url, 'https://api.brevo.com/v3/smtp/email');
  } finally {
    globalThis.fetch = previousFetch;
    for (const [key, value] of Object.entries(previousEnv)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});
