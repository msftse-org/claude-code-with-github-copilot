import assert from 'node:assert/strict';
import test from 'node:test';
import { bootstrapLiteLLM, SAFEGUARD_DECLINE_MODEL, SAFEGUARD_DECLINE_MESSAGE } from '../scripts/litellm-bootstrap.mjs';

const masterKey = `sk-${'m'.repeat(32)}`;
const litellmUrl = 'https://litellm.example';

interface Deployment {
  model_name: string;
  litellm_params: Record<string, string>;
  model_info?: Record<string, unknown>;
}

function json(value: unknown, status = 200) {
  return new Response(JSON.stringify(value), { status, headers: { 'content-type': 'application/json' } });
}

function safeguardDeclineRoute(): Deployment {
  return {
    model_name: SAFEGUARD_DECLINE_MODEL,
    litellm_params: {
      model: `openai/${SAFEGUARD_DECLINE_MODEL}`,
      api_key: 'sk-unused-mock-response-only',
      mock_response: SAFEGUARD_DECLINE_MESSAGE,
    },
    model_info: { discoverable: false },
  };
}

function copilotRoute(model: string): Deployment {
  return {
    model_name: model,
    litellm_params: {
      model: `github_copilot/${model}`,
      custom_llm_provider: 'github_copilot',
      litellm_credential_name: 'github-copilot-user',
    },
  };
}

function fakeLiteLLM({ credential, deployments = [], advertiseFrom = 1 }: {
  credential?: object;
  deployments?: Deployment[];
  advertiseFrom?: number;
}) {
  const calls: Array<{ method: string; url: URL; body?: Record<string, unknown>; authorization: string | null }> = [];
  const models = [...deployments];
  let listings = 0;
  const fetcher = async (input: string | URL | Request, init?: RequestInit) => {
    const url = new URL(input instanceof Request ? input.url : input.toString());
    const method = init?.method ?? 'GET';
    const body = typeof init?.body === 'string' ? JSON.parse(init.body) as Record<string, unknown> : undefined;
    calls.push({ method, url, body, authorization: new Headers(init?.headers).get('authorization') });
    if (url.pathname === '/credentials/by_name/github-copilot-user') {
      return credential ? json(credential) : json({ detail: 'Credential not found' }, 404);
    }
    if (url.pathname === '/credentials' && method === 'POST') return json({ success: true });
    if (url.pathname === '/model/info') {
      // Like LiteLLM, fail until the first model exists.
      return models.length
        ? json({ data: models })
        : json({ detail: { error: 'LLM Model List not loaded in.' } }, 500);
    }
    if (url.pathname === '/model/new' && method === 'POST') {
      models.push(body as unknown as Deployment);
      return json({ model_id: 'generated' });
    }
    if (url.pathname === '/v1/models') {
      // Existing models are listed at once; new ones reach every replica after a few listings.
      listings += 1;
      return json({ data: (listings >= advertiseFrom ? models : deployments).map(model => ({ id: model.model_name })) });
    }
    if (url.pathname === '/fallback' && method === 'POST') {
      return json({
        model: body?.model, fallback_models: body?.fallback_models, fallback_type: body?.fallback_type,
        message: 'Fallback configuration created successfully',
      });
    }
    return json({ error: { message: 'unexpected request' } }, 500);
  };
  return { calls, fetcher };
}

const noWait = async () => {};

test('Codex is opt-in and adds native Responses without changing existing Claude routes', async () => {
  const litellm = fakeLiteLLM({ deployments: [copilotRoute('claude-sonnet-5.5')] });
  const result = await bootstrapLiteLLM({
    litellmUrl, masterKey, models: ['claude-sonnet-5.5'], codexModels: ['gpt-6.1-sol'],
    fetcher: litellm.fetcher, sleep: noWait,
  });
  assert.deepEqual(result.createdModels, ['gpt-6.1-sol']);
  assert.deepEqual(litellm.calls.find(call => call.url.pathname === '/model/new')?.body, {
    model_name: 'gpt-6.1-sol',
    litellm_params: { model: 'github_copilot/gpt-6.1-sol', litellm_credential_name: 'github-copilot-user' },
    model_info: { mode: 'responses' },
  });
  const bridge = fakeLiteLLM({ deployments: [{
    ...copilotRoute('gpt-6.1-sol'), model_info: { mode: 'chat' },
  }] });
  await assert.rejects(bootstrapLiteLLM({
    litellmUrl, masterKey, models: ['claude-sonnet-5.5'], codexModels: ['gpt-6.1-sol'],
    fetcher: bridge.fetcher, sleep: noWait,
  }), /not routed only/);
});

test('the provisioned catalog maps Fable as an available per-user Copilot option', async () => {
  const litellm = fakeLiteLLM({});
  const result = await bootstrapLiteLLM({ litellmUrl, masterKey, fetcher: litellm.fetcher, sleep: noWait });
  assert.ok(result.models.includes('claude-sonnet-5.5'));
  assert.ok(result.models.includes('claude-fable-5.2'));
  const fable = litellm.calls.find(call => call.url.pathname === '/model/new'
    && call.body?.model_name === 'claude-fable-5.2');
  assert.deepEqual(fable?.body, copilotRoute('claude-fable-5.2'));
});

test('bootstrap applies an explicit logging policy after model discovery', async () => {
  const litellm = fakeLiteLLM({});
  const settings: Record<string, boolean> = {};
  let writes = 0;
  const fetcher: typeof fetch = async (input, init) => {
    const url = new URL(String(input));
    if (url.pathname === '/config/update') {
      assert.ok(litellm.calls.some(call => call.url.pathname === '/model/new'));
      Object.assign(settings, JSON.parse(String(init?.body)).general_settings);
      writes += 1;
      return json({ message: 'updated' });
    }
    if (url.pathname === '/config/field/info') {
      const field = url.searchParams.get('field_name')!;
      return json({ field_name: field, field_value: settings[field] });
    }
    return litellm.fetcher(input, init);
  };
  await bootstrapLiteLLM({ litellmUrl, masterKey, models: ['claude-sonnet-5.5'], fetcher,
    storePromptsInSpendLogs: false, sleep: noWait });
  assert.equal(writes, 1);
  assert.deepEqual(settings, { store_model_in_db: true, store_prompts_in_spend_logs: false });
});

test('bootstrap creates the per-user Copilot credential and only missing routes, then waits for discovery', async () => {
  const litellm = fakeLiteLLM({ deployments: [copilotRoute('claude-sonnet-5.5')], advertiseFrom: 3 });
  const result = await bootstrapLiteLLM({
    litellmUrl,
    masterKey,
    models: ['claude-sonnet-5.5', 'claude-haiku-4.5'],
    fetcher: litellm.fetcher,
    sleep: noWait,
    attempts: 3,
  });
  assert.deepEqual(result, {
    createdCredential: true,
    createdModels: ['claude-haiku-4.5'],
    models: ['claude-sonnet-5.5', 'claude-haiku-4.5'],
    contentPolicyFallbacks: ['claude-sonnet-5.5', 'claude-haiku-4.5'],
    createdSafeguardDeclineModel: true,
  });
  const credential = litellm.calls.find(call => call.url.pathname === '/credentials');
  assert.deepEqual(credential?.body?.credential_values, { github_copilot_auth_type: 'per_user_oauth' });
  assert.deepEqual(credential?.body?.credential_info, { custom_llm_provider: 'github_copilot' });
  const created = litellm.calls.filter(call => call.url.pathname === '/model/new');
  assert.deepEqual(created.map(call => call.body), [copilotRoute('claude-haiku-4.5'), safeguardDeclineRoute()]);
  assert.equal(litellm.calls.filter(call => call.url.pathname === '/v1/models').length, 5);
  for (const call of litellm.calls) {
    assert.equal(call.url.origin, litellmUrl);
    assert.equal(call.authorization, `Bearer ${masterKey}`);
  }
  assert.equal(litellm.calls.some(call => call.url.pathname.startsWith('/config/')), false,
    'omitting the logging flag must preserve the existing policy');
});

test('bootstrap configures a safeguard-refusal fallback, ending in the decline model, for every deployed Claude model', async () => {
  const litellm = fakeLiteLLM({});
  const result = await bootstrapLiteLLM({ litellmUrl, masterKey, fetcher: litellm.fetcher, sleep: noWait });
  // All 6 default Claude models are deployed, so every model's preferred fallback chain is fully present,
  // and SAFEGUARD_DECLINE_MODEL is always appended as the last-resort link.
  assert.deepEqual(result.contentPolicyFallbacks, [
    'claude-sonnet-5.5', 'claude-sonnet-5', 'claude-opus-5.5', 'claude-haiku-5.5', 'claude-haiku-4.5', 'claude-fable-5.2',
  ]);
  const fallbackCalls = litellm.calls.filter(call => call.url.pathname === '/fallback');
  assert.deepEqual(
    fallbackCalls.map(call => call.body),
    [
      { model: 'claude-sonnet-5.5', fallback_models: ['claude-opus-5.5', 'claude-sonnet-5', SAFEGUARD_DECLINE_MODEL], fallback_type: 'content_policy' },
      { model: 'claude-sonnet-5', fallback_models: ['claude-sonnet-5.5', 'claude-haiku-5.5', SAFEGUARD_DECLINE_MODEL], fallback_type: 'content_policy' },
      { model: 'claude-opus-5.5', fallback_models: ['claude-sonnet-5.5', 'claude-sonnet-5', SAFEGUARD_DECLINE_MODEL], fallback_type: 'content_policy' },
      { model: 'claude-haiku-5.5', fallback_models: ['claude-haiku-4.5', 'claude-sonnet-5', SAFEGUARD_DECLINE_MODEL], fallback_type: 'content_policy' },
      { model: 'claude-haiku-4.5', fallback_models: ['claude-haiku-5.5', SAFEGUARD_DECLINE_MODEL], fallback_type: 'content_policy' },
      { model: 'claude-fable-5.2', fallback_models: ['claude-sonnet-5.5', 'claude-sonnet-5', SAFEGUARD_DECLINE_MODEL], fallback_type: 'content_policy' },
    ],
  );
  // All /fallback calls happen after model discovery, so the router already knows every model name.
  const lastModelCall = Math.max(...litellm.calls
    .map((call, index) => (call.url.pathname === '/model/new' ? index : -1)));
  assert.ok(fallbackCalls.every(call => litellm.calls.indexOf(call) > lastModelCall));
});

test('bootstrap falls back straight to the decline model when no preferred Claude sibling is deployed', async () => {
  const litellm = fakeLiteLLM({});
  const result = await bootstrapLiteLLM({
    litellmUrl, masterKey, models: ['claude-sonnet-5.5', 'claude-haiku-4.5'], fetcher: litellm.fetcher, sleep: noWait,
  });
  assert.deepEqual(result.contentPolicyFallbacks, ['claude-sonnet-5.5', 'claude-haiku-4.5']);
  const fallbackCalls = litellm.calls.filter(call => call.url.pathname === '/fallback');
  assert.deepEqual(fallbackCalls.map(call => call.body), [
    { model: 'claude-sonnet-5.5', fallback_models: [SAFEGUARD_DECLINE_MODEL], fallback_type: 'content_policy' },
    { model: 'claude-haiku-4.5', fallback_models: [SAFEGUARD_DECLINE_MODEL], fallback_type: 'content_policy' },
  ]);
});

test('bootstrap does not recreate an already-provisioned decline model', async () => {
  const litellm = fakeLiteLLM({ deployments: [copilotRoute('claude-sonnet-5.5'), safeguardDeclineRoute()] });
  const result = await bootstrapLiteLLM({
    litellmUrl, masterKey, models: ['claude-sonnet-5.5'], fetcher: litellm.fetcher, sleep: noWait,
  });
  assert.equal(result.createdSafeguardDeclineModel, false);
  assert.equal(litellm.calls.some(call => call.url.pathname === '/model/new'
    && call.body?.model_name === SAFEGUARD_DECLINE_MODEL), false);
});

test('bootstrap fails closed when the decline model exists but answers something other than the expected message', async () => {
  const litellm = fakeLiteLLM({
    deployments: [copilotRoute('claude-sonnet-5.5'), {
      model_name: SAFEGUARD_DECLINE_MODEL,
      litellm_params: { model: `openai/${SAFEGUARD_DECLINE_MODEL}`, mock_response: 'something else entirely' },
    }],
  });
  await assert.rejects(
    bootstrapLiteLLM({ litellmUrl, masterKey, models: ['claude-sonnet-5.5'], fetcher: litellm.fetcher, sleep: noWait }),
    /claude-safeguard-decline exists but is not the expected mock decline deployment/,
  );
});


test('bootstrap provisions a fresh LiteLLM that has no models yet', async () => {
  const litellm = fakeLiteLLM({});
  const result = await bootstrapLiteLLM({
    litellmUrl,
    masterKey,
    models: ['claude-sonnet-5.5', 'claude-haiku-4.5'],
    fetcher: litellm.fetcher,
    sleep: noWait,
  });
  assert.equal(result.createdCredential, true);
  assert.deepEqual(result.createdModels, ['claude-sonnet-5.5', 'claude-haiku-4.5']);
  assert.deepEqual(
    litellm.calls.filter(call => call.url.pathname === '/model/new').map(call => call.body),
    [copilotRoute('claude-sonnet-5.5'), copilotRoute('claude-haiku-4.5'), safeguardDeclineRoute()],
  );
});

test('bootstrap fails closed on a non-Copilot credential or a model routed elsewhere', async () => {
  const wrongCredential = fakeLiteLLM({
    credential: { credential_values: { api_key: 'redacted' }, credential_info: { custom_llm_provider: 'openai' } },
  });
  await assert.rejects(
    bootstrapLiteLLM({ litellmUrl, masterKey, fetcher: wrongCredential.fetcher, sleep: noWait }),
    /not a per-user GitHub Copilot credential/,
  );
  assert.equal(wrongCredential.calls.some(call => call.method === 'POST'), false);

  const mixedRoute = fakeLiteLLM({
    credential: {
      credential_values: { github_copilot_auth_type: 'per_user_oauth' },
      credential_info: { custom_llm_provider: 'github_copilot' },
    },
    deployments: [
      copilotRoute('claude-sonnet-5.5'),
      { model_name: 'claude-sonnet-5.5', litellm_params: { model: 'anthropic/claude-sonnet-5.5' } },
    ],
  });
  await assert.rejects(
    bootstrapLiteLLM({ litellmUrl, masterKey, models: ['claude-sonnet-5.5'], fetcher: mixedRoute.fetcher, sleep: noWait }),
    /claude-sonnet-5\.5 exists but is not routed only to github-copilot-user/,
  );
  assert.equal(mixedRoute.calls.some(call => call.method === 'POST'), false);
});

test('bootstrap reports models that LiteLLM never advertises', async () => {
  const litellm = fakeLiteLLM({ advertiseFrom: Number.POSITIVE_INFINITY });
  await assert.rejects(
    bootstrapLiteLLM({
      litellmUrl,
      masterKey,
      models: ['claude-haiku-4.5'],
      fetcher: litellm.fetcher,
      sleep: noWait,
      attempts: 2,
    }),
    /did not advertise these models: claude-haiku-4\.5/,
  );
});
