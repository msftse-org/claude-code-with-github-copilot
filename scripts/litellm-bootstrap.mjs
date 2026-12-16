export const CREDENTIAL_NAME = 'github-copilot-user';
export const DEFAULT_MODELS = Object.freeze([
  'claude-sonnet-5.5',
  'claude-sonnet-5',
  'claude-opus-5.5',
  'claude-haiku-5.5',
  'claude-haiku-4.5',
  // Selectable option only; employee setup explicitly defaults to Sonnet 5.5.
  'claude-fable-5.2',
]);

const MODEL_PATTERN = /^claude-[a-z0-9.-]{1,64}$/;
export const DEFAULT_CODEX_MODEL = 'gpt-6.1-sol';
const CODEX_MODEL_PATTERN = /^gpt-[a-z0-9][a-z0-9.-]{1,63}$/;

// Anthropic safeguard classifiers can refuse a Claude request (stop_reason: "refusal")
// instead of erroring: https://platform.claude.com/docs/en/build-with-claude/refusals-and-fallback.
// LiteLLM's content_policy fallback retries a refused request on another deployment server-side,
// so the client never sees the refusal and the conversation's context is never broken.
// Order is priority: each model falls back to a comparable-or-stronger model first.
export const CONTENT_POLICY_FALLBACKS = Object.freeze({
  'claude-opus-5.5': Object.freeze(['claude-sonnet-5.5', 'claude-sonnet-5']),
  'claude-sonnet-5.5': Object.freeze(['claude-opus-5.5', 'claude-sonnet-5']),
  'claude-sonnet-5': Object.freeze(['claude-sonnet-5.5', 'claude-haiku-5.5']),
  'claude-haiku-5.5': Object.freeze(['claude-haiku-4.5', 'claude-sonnet-5']),
  'claude-haiku-4.5': Object.freeze(['claude-haiku-5.5']),
  'claude-fable-5.2': Object.freeze(['claude-sonnet-5.5', 'claude-sonnet-5']),
});

// Terminal link appended to every configured fallback chain below. When a refused request has
// also been refused by every deployed sibling Claude model, there is nothing left to retry: this
// synthetic, no-cost deployment is the last resort so the client still receives an ordinary
// assistant reply (HTTP 200, stop_reason "end_turn") instead of a raw 400 that breaks the turn
// and forces the user to rewind. `discoverable: false` keeps it out of per-user model pickers;
// its `mock_response` litellm_param answers instantly without ever calling a real model, so it
// cannot itself produce unsafe content or incur cost.
export const SAFEGUARD_DECLINE_MODEL = 'claude-safeguard-decline';
export const SAFEGUARD_DECLINE_MESSAGE = "I can't safely complete that request, and neither could "
  + 'any of the other models I checked with. Let\u2019s continue with something else.';

export function isCodexModel(model) {
  return typeof model === 'string' && CODEX_MODEL_PATTERN.test(model);
}

export function validateCodexModels(models) {
  if (!Array.isArray(models) || models.length > 100 || models.some(model => !isCodexModel(model))) {
    fail('Codex models must be a list of at most 100 explicit gpt- model IDs served by Copilot Responses.');
  }
  return [...new Set(models)];
}

function fail(message) {
  throw new Error(message);
}

export function litellmOrigin(value) {
  let url;
  try {
    url = new URL(value);
  } catch {
    fail('The LiteLLM URL must be an HTTPS origin.');
  }
  if (url.protocol !== 'https:' || url.username || url.password || url.pathname !== '/'
    || url.search || url.hash) {
    fail('The LiteLLM URL must be an HTTPS origin without credentials, path, query, or fragment.');
  }
  return url.origin;
}

export function validateModels(models) {
  if (!Array.isArray(models) || !models.length || models.length > 100
    || models.some(model => typeof model !== 'string' || !MODEL_PATTERN.test(model))) {
    fail('Models must be 1-100 Claude model IDs such as claude-sonnet-5.5.');
  }
  return [...new Set(models)];
}

async function request(fetcher, origin, masterKey, path, {
  method = 'GET', body, allowNotFound = false, retryableStatuses = [],
} = {}) {
  let response;
  try {
    response = await fetcher(new URL(path, origin), {
      method,
      headers: {
        accept: 'application/json',
        authorization: `Bearer ${masterKey}`,
        ...(body === undefined ? {} : { 'content-type': 'application/json' }),
      },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
      redirect: 'error',
      signal: AbortSignal.timeout(30_000),
    });
  } catch {
    fail(`LiteLLM ${method} ${path} could not be reached.`);
  }
  if (allowNotFound && response.status === 404) return undefined;
  const text = await response.text();
  if (!response.ok && retryableStatuses.includes(response.status)) return undefined;
  let value;
  try {
    value = text ? JSON.parse(text) : {};
  } catch {
    value = undefined;
  }
  if (!response.ok) {
    const detail = value?.error?.message ?? value?.detail ?? '';
    const safeDetail = typeof detail === 'string' ? detail.slice(0, 300).replace(/sk-[A-Za-z0-9._-]+/g, 'sk-***') : '';
    fail(`LiteLLM ${method} ${path} returned HTTP ${response.status}${safeDetail ? `: ${safeDetail}` : ''}.`);
  }
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    fail(`LiteLLM ${method} ${path} returned an invalid response.`);
  }
  return value;
}

function isPerUserCopilotRoute(deployment, model) {
  const params = deployment?.litellm_params ?? {};
  if (isCodexModel(model)) {
    return params.model === `github_copilot/${model}`
      && (params.custom_llm_provider === undefined || params.custom_llm_provider === 'github_copilot')
      && params.litellm_credential_name === CREDENTIAL_NAME
      && deployment?.model_info?.mode === 'responses';
  }
  return params.model === `github_copilot/${model}`
    && params.custom_llm_provider === 'github_copilot'
    && params.litellm_credential_name === CREDENTIAL_NAME;
}

async function ensureCredential(call) {
  const path = `/credentials/by_name/${CREDENTIAL_NAME}`;
  const existing = await call(path, { allowNotFound: true });
  if (!existing) {
    await call('/credentials', {
      method: 'POST',
      body: {
        credential_name: CREDENTIAL_NAME,
        display_name: 'GitHub Copilot per-user OAuth',
        credential_values: { github_copilot_auth_type: 'per_user_oauth' },
        credential_info: { custom_llm_provider: 'github_copilot' },
      },
    });
    return true;
  }
  if (existing.credential_values?.github_copilot_auth_type !== 'per_user_oauth'
    || existing.credential_info?.custom_llm_provider !== 'github_copilot') {
    fail(`LiteLLM credential ${CREDENTIAL_NAME} exists but is not a per-user GitHub Copilot credential.`);
  }
  return false;
}

async function ensureModels(call, models) {
  // LiteLLM answers /model/info with HTTP 500 until its first model exists, so an
  // empty model listing means there is nothing to inspect yet.
  const listed = await call('/v1/models');
  const info = Array.isArray(listed.data) && listed.data.length ? await call('/model/info') : { data: [] };
  const deployments = Array.isArray(info.data) ? info.data : [];
  const created = [];
  for (const model of models) {
    const existing = deployments.filter(deployment => deployment?.model_name === model);
    if (existing.length) {
      if (!existing.every(deployment => isPerUserCopilotRoute(deployment, model))) {
        fail(`LiteLLM model ${model} exists but is not routed only to ${CREDENTIAL_NAME}.`);
      }
      continue;
    }
    await call('/model/new', {
      method: 'POST',
      body: {
        model_name: model,
        litellm_params: {
          model: `github_copilot/${model}`,
          ...(!isCodexModel(model) && { custom_llm_provider: 'github_copilot' }),
          litellm_credential_name: CREDENTIAL_NAME,
        },
        ...(isCodexModel(model) && { model_info: { mode: 'responses' } }),
      },
    });
    created.push(model);
  }
  return created;
}

// Creates (or validates) the synthetic terminal deployment described above SAFEGUARD_DECLINE_MODEL.
// Idempotent: a pre-existing deployment is checked against the expected mock_response rather than
// recreated, so re-running bootstrap never duplicates or drifts it.
async function ensureSafeguardDeclineModel(call) {
  // LiteLLM answers /model/info with HTTP 500 until its first model exists.
  const listed = await call('/v1/models');
  const info = Array.isArray(listed.data) && listed.data.length ? await call('/model/info') : { data: [] };
  const deployments = Array.isArray(info.data) ? info.data : [];
  const existing = deployments.find(deployment => deployment?.model_name === SAFEGUARD_DECLINE_MODEL);
  if (existing) {
    if (existing.litellm_params?.mock_response !== SAFEGUARD_DECLINE_MESSAGE) {
      fail(`LiteLLM model ${SAFEGUARD_DECLINE_MODEL} exists but is not the expected mock decline deployment.`);
    }
    return false;
  }
  await call('/model/new', {
    method: 'POST',
    body: {
      model_name: SAFEGUARD_DECLINE_MODEL,
      litellm_params: {
        // A generic provider name: mock_response below short-circuits before any provider is
        // ever called, so this key is never sent anywhere and no real credential is required.
        model: `openai/${SAFEGUARD_DECLINE_MODEL}`,
        api_key: 'sk-unused-mock-response-only',
        mock_response: SAFEGUARD_DECLINE_MESSAGE,
      },
      model_info: { discoverable: false },
    },
  });
  return true;
}

// Configures each deployed Claude model to retry, server-side, on another deployed Claude
// model when Anthropic's safeguard classifier refuses a request, and ultimately on the
// SAFEGUARD_DECLINE_MODEL mock deployment if every deployed sibling also refuses. Idempotent:
// POST /fallback creates or replaces the rule.
async function ensureContentPolicyFallbacks(call, models) {
  const deployed = new Set(models);
  const configured = [];
  for (const model of models) {
    const chain = CONTENT_POLICY_FALLBACKS[model];
    if (!chain) continue;
    const fallbackModels = [...chain.filter(candidate => deployed.has(candidate)), SAFEGUARD_DECLINE_MODEL];
    await call('/fallback', {
      method: 'POST',
      body: { model, fallback_models: fallbackModels, fallback_type: 'content_policy' },
    });
    configured.push(model);
  }
  return configured;
}

// Models are stored in PostgreSQL; other replicas load them on their next database sync.
async function waitForModels(call, models, { attempts, delayMs, sleep }) {
  let missing = models;
  for (let attempt = 1; attempt <= attempts; attempt += 1) {
    const listed = await call('/v1/models');
    const available = new Set(Array.isArray(listed.data) ? listed.data.map(model => model?.id) : []);
    missing = models.filter(model => !available.has(model));
    if (!missing.length) return;
    if (attempt < attempts) await sleep(delayMs);
  }
  fail(`LiteLLM did not advertise these models: ${missing.join(', ')}.`);
}

export function parsePromptStorage(value) {
  if (value === undefined) return undefined;
  if (value === 'true') return true;
  if (value === 'false') return false;
  fail('--store-prompts-in-spend-logs must be true or false.');
}

function validateMasterKey(masterKey) {
  if (typeof masterKey !== 'string' || !/^sk-[A-Za-z0-9._-]{16,512}$/.test(masterKey)) {
    fail('The LiteLLM master key is missing or invalid.');
  }
}

export async function configurePromptStorage({
  litellmUrl,
  masterKey,
  enabled,
  fetcher = fetch,
  sleep = milliseconds => new Promise(resolve => setTimeout(resolve, milliseconds)),
  attempts = 24,
  delayMs = 5_000,
}) {
  const origin = litellmOrigin(litellmUrl);
  validateMasterKey(masterKey);
  if (typeof enabled !== 'boolean') fail('Prompt storage must be an explicit boolean.');
  const settings = { store_model_in_db: true, store_prompts_in_spend_logs: enabled };
  // LiteLLM merges only these fields into the PostgreSQL general_settings row.
  // Do not send a copy of the full config: it may contain unrelated secrets.
  await request(fetcher, origin, masterKey, '/config/update', {
    method: 'POST', body: { general_settings: settings },
  });
  const pending = new Set(Object.keys(settings));
  for (let attempt = 1; attempt <= attempts; attempt += 1) {
    for (const [field, expected] of Object.entries(settings)) {
      const result = await request(fetcher, origin, masterKey, `/config/field/info?field_name=${field}`, {
        retryableStatuses: [400, 404, 429, 500, 502, 503, 504],
      });
      if (result?.field_name === field && result.field_value === expected) pending.delete(field);
      else pending.add(field);
    }
    if (!pending.size) break;
    if (attempt < attempts) await sleep(delayMs);
  }
  if (pending.size) {
    fail(`LiteLLM did not confirm ${[...pending].join(', ')}; check Admin Settings before sending requests.`);
  }
  return { storeModelInDb: true, storePromptsInSpendLogs: enabled };
}

export async function bootstrapLiteLLM({
  litellmUrl,
  masterKey,
  models = DEFAULT_MODELS,
  codexModels = [],
  fetcher = fetch,
  sleep = milliseconds => new Promise(resolve => setTimeout(resolve, milliseconds)),
  attempts = 24,
  delayMs = 5_000,
  storePromptsInSpendLogs,
}) {
  const origin = litellmOrigin(litellmUrl);
  validateMasterKey(masterKey);
  const approved = [...validateModels([...models]), ...validateCodexModels(codexModels)];
  const call = (path, options) => request(fetcher, origin, masterKey, path, options);
  const createdCredential = await ensureCredential(call);
  const createdModels = await ensureModels(call, approved);
  await waitForModels(call, approved, { attempts, delayMs, sleep });
  const needsSafeguardDecline = approved.some(model => CONTENT_POLICY_FALLBACKS[model]);
  let createdSafeguardDeclineModel = false;
  if (needsSafeguardDecline) {
    createdSafeguardDeclineModel = await ensureSafeguardDeclineModel(call);
    await waitForModels(call, [SAFEGUARD_DECLINE_MODEL], { attempts, delayMs, sleep });
  }
  const contentPolicyFallbacks = await ensureContentPolicyFallbacks(call, approved);
  // Omission preserves existing UI/DB policy; a fresh gateway defaults to off.
  if (storePromptsInSpendLogs !== undefined) {
    await configurePromptStorage({
      litellmUrl: origin, masterKey, enabled: storePromptsInSpendLogs, fetcher, sleep, attempts, delayMs,
    });
  }
  return {
    createdCredential, createdModels, models: approved, contentPolicyFallbacks, createdSafeguardDeclineModel,
  };
}
