import { ensureGitHubMcp, GITHUB_MCP_ROUTES } from './github-mcp.mjs';
import { randomUUID } from 'node:crypto';
import { isCodexModel } from './litellm-bootstrap.mjs';

const CREDENTIAL_NAME = 'github-copilot-user';
const EMPLOYEE_KEY_ROUTES = [
  'llm_api_routes',
  'info_routes',
  '/credentials/user_connections',
  `/credentials/${CREDENTIAL_NAME}/user_connection`,
];

function fail(message) {
  throw new Error(message);
}

function validateLogin(value) {
  if (typeof value !== 'string' || !/^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$/.test(value)) {
    fail('github_username is not a valid GitHub username.');
  }
  return value;
}

function validateOrigin(value) {
  let url;
  try {
    url = new URL(value);
  } catch {
    fail('LITELLM_URL must be an HTTPS origin.');
  }
  if (url.protocol !== 'https:' || url.username || url.password || url.pathname !== '/'
    || url.search || url.hash) {
    fail('LITELLM_URL must be an HTTPS origin without credentials, path, query, or fragment.');
  }
  return url.origin;
}

function validateMasterKey(value) {
  if (typeof value !== 'string' || !/^sk-[A-Za-z0-9._-]{16,}$/.test(value) || value.length > 515) {
    fail('LITELLM_MASTER_KEY is missing or invalid.');
  }
  return value;
}

async function jsonRequest(fetcher, url, { masterKey, body, method = 'GET', allowNotFound = false } = {}) {
  const headers = { accept: 'application/json', 'user-agent': 'ccgc-employee-access' };
  if (masterKey) headers.authorization = `Bearer ${masterKey}`;
  if (body !== undefined) headers['content-type'] = 'application/json';
  let response;
  try {
    response = await fetcher(url, {
      method,
      headers,
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
      redirect: 'error',
      signal: AbortSignal.timeout(30_000),
    });
  } catch {
    fail('A required GitHub or LiteLLM request failed.');
  }
  if (allowNotFound && response.status === 404) return undefined;
  let value;
  try {
    value = await response.json();
  } catch {
    fail(`A required service returned invalid JSON (HTTP ${response.status}).`);
  }
  if (!response.ok) fail(`A required service returned HTTP ${response.status}.`);
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    fail('A required service returned an invalid response.');
  }
  return value;
}

async function githubAccount(fetcher, requestedLogin) {
  const account = await jsonRequest(fetcher, `https://api.github.com/users/${encodeURIComponent(requestedLogin)}`);
  const login = validateLogin(account.login);
  if (account.type !== 'User' || login.toLowerCase() !== requestedLogin.toLowerCase()
    || !Number.isSafeInteger(account.id) || account.id <= 0) {
    fail('GitHub returned an account that does not match the requested user.');
  }
  return { login, accountId: account.id };
}

async function findUser(fetcher, origin, masterKey, accountId) {
  let totalPages = 1;
  const matches = [];
  for (let page = 1; page <= totalPages; page += 1) {
    const url = new URL('/user/list', origin);
    url.searchParams.set('role', 'internal_user');
    url.searchParams.set('page', String(page));
    url.searchParams.set('page_size', '100');
    const result = await jsonRequest(fetcher, url, { masterKey });
    if (!Array.isArray(result.users) || !Number.isInteger(result.total_pages)
      || result.total_pages < 0 || result.total_pages > 100) {
      fail('LiteLLM returned an invalid user-list response.');
    }
    totalPages = Math.max(1, result.total_pages);
    for (const user of result.users) {
      if (String(user.metadata?.github_account_id ?? '') === String(accountId)) matches.push(user);
    }
  }
  if (matches.length > 1) fail('Multiple LiteLLM users are linked to this GitHub account; contact IT.');
  if (!matches.length) return undefined;
  const user = matches[0];
  if (typeof user.user_id !== 'string' || user.user_role !== 'internal_user') {
    fail('LiteLLM returned an invalid employee user record.');
  }
  return user;
}

async function modelsForUser(fetcher, origin, masterKey, client) {
  const result = await jsonRequest(fetcher, new URL('/v1/models', origin), { masterKey });
  if (!Array.isArray(result.data)) fail('LiteLLM returned an invalid model list.');
  const models = [...new Set(result.data
    .map(model => model?.id)
    .filter(model => client === 'codex' ? isCodexModel(model)
      : typeof model === 'string' && /^claude-[a-z0-9.-]+$/.test(model)))];
  if (!models.length) fail(`LiteLLM has no approved ${client === 'codex' ? 'Codex' : 'Claude'} models available.`);
  if (client === 'codex') {
    const info = await jsonRequest(fetcher, new URL('/model/info', origin), { masterKey });
    if (!Array.isArray(info.data)) fail('LiteLLM returned invalid model route information.');
    for (const model of models) {
      const routes = info.data.filter(route => route?.model_name === model);
      if (!routes.length || routes.some(route => route.litellm_params?.model !== `github_copilot/${model}`
        || route.litellm_params?.litellm_credential_name !== CREDENTIAL_NAME
        || ![undefined, 'github_copilot'].includes(route.litellm_params?.custom_llm_provider)
        || route.model_info?.mode !== 'responses')) {
        fail(`Codex model ${model} must use native Copilot Responses with ${CREDENTIAL_NAME}.`);
      }
    }
  }
  return models;
}

async function ensureUser(fetcher, origin, masterKey, account, models, existing) {
  if (existing) {
    const info = await jsonRequest(fetcher, new URL(`/user/info?user_id=${encodeURIComponent(existing.user_id)}`, origin), { masterKey });
    const previous = info.user_info;
    if (previous?.user_id !== existing.user_id || !Array.isArray(previous.models)
      || previous.models.some(model => typeof model !== 'string')) {
      fail('Cannot safely preserve the existing employee model grants.');
    }
    await jsonRequest(fetcher, new URL('/user/update', origin), {
      masterKey,
      method: 'POST',
      body: { user_id: existing.user_id, user_alias: account.login, models: [...new Set([...previous.models, ...models])] },
    });
    return existing.user_id;
  }
  const userId = randomUUID();
  await jsonRequest(fetcher, new URL('/user/new', origin), {
    masterKey,
    method: 'POST',
    body: {
      user_id: userId,
      user_alias: account.login,
      user_role: 'internal_user',
      models,
      auto_create_key: false,
      send_invite_email: false,
      metadata: {
        ccgc_managed: true,
        github_login: account.login,
        github_account_id: account.accountId,
      },
    },
  });
  return userId;
}

async function revokeUser(fetcher, origin, masterKey, userId) {
  const cleanup = await jsonRequest(fetcher, new URL('/key/generate', origin), {
    masterKey,
    method: 'POST',
    body: {
      user_id: userId,
      key_alias: `ccgc-offboard-${randomUUID()}`,
      duration: '10m',
      allowed_routes: [`/credentials/${CREDENTIAL_NAME}/user_connection`],
      metadata: { ccgc_purpose: 'offboarding' },
    },
  });
  if (typeof cleanup.key !== 'string' || !/^sk-[A-Za-z0-9._-]{16,}$/.test(cleanup.key)) {
    fail('LiteLLM returned an invalid temporary offboarding key.');
  }
  await jsonRequest(fetcher, new URL(`/credentials/${CREDENTIAL_NAME}/user_connection`, origin), {
    masterKey: cleanup.key,
    method: 'DELETE',
    allowNotFound: true,
  });
  await jsonRequest(fetcher, new URL('/user/delete', origin), {
    masterKey,
    method: 'POST',
    body: { user_ids: [userId] },
  });
}

async function revokeClient(fetcher, origin, masterKey, userId, client) {
  const result = await jsonRequest(fetcher, new URL(`/user/info?user_id=${encodeURIComponent(userId)}`, origin), { masterKey });
  if (result.user_id !== userId || !Array.isArray(result.keys) || result.keys.length > 10_000) {
    fail('Cannot safely identify the employee application keys.');
  }
  const keys = result.keys.filter(key => key?.metadata?.ccgc_purpose === client);
  if (keys.some(key => key.user_id !== userId || !/^[a-f0-9]{64}$/.test(key.token))) {
    fail('LiteLLM returned an invalid application key identifier.');
  }
  if (keys.length) {
    await jsonRequest(fetcher, new URL('/key/delete', origin), {
      masterKey, method: 'POST', body: { keys: keys.map(key => key.token) },
    });
  }
  return keys.length;
}

export async function manageEmployeeAccess({
  action,
  client = 'claude-code',
  githubLogin,
  litellmUrl,
  masterKey,
  fetcher = fetch,
}) {
  if (!['enroll', 'revoke', 'revoke-client'].includes(action)) fail('Unsupported action.');
  if (client !== 'claude-code' && client !== 'codex') fail('Client must be claude-code or codex.');
  const requestedLogin = validateLogin(githubLogin);
  const origin = validateOrigin(litellmUrl);
  const adminKey = validateMasterKey(masterKey);
  const account = await githubAccount(fetcher, requestedLogin);
  const existing = await findUser(fetcher, origin, adminKey, account.accountId);

  if (action === 'revoke') {
    if (existing) await revokeUser(fetcher, origin, adminKey, existing.user_id);
    return { action, githubLogin: account.login, deleted: existing ? 1 : 0 };
  }
  if (action === 'revoke-client') {
    const deletedKeys = existing ? await revokeClient(fetcher, origin, adminKey, existing.user_id, client) : 0;
    return { action, client, githubLogin: account.login, deletedKeys };
  }

  const mcp = await ensureGitHubMcp({ litellmUrl: origin, masterKey: adminKey, fetcher });
  const models = await modelsForUser(fetcher, origin, adminKey, client);
  const userId = await ensureUser(fetcher, origin, adminKey, account, models, existing);
  const keyAlias = `ccgc-${client === 'codex' ? 'codex' : 'claude'}-${randomUUID()}`;
  const generated = await jsonRequest(fetcher, new URL('/key/generate', origin), {
    masterKey: adminKey,
    method: 'POST',
    body: {
      user_id: userId,
      key_alias: keyAlias,
      models,
      duration: '90d',
      allowed_routes: [...EMPLOYEE_KEY_ROUTES, ...GITHUB_MCP_ROUTES],
      object_permission: { mcp_servers: [mcp.serverId], mcp_tool_permissions: { [mcp.serverId]: ['web_search'] } },
      metadata: {
        ccgc_purpose: client,
        github_login: account.login,
        github_account_id: account.accountId,
      },
    },
  });
  const expiresAt = typeof generated.expires === 'string' ? Date.parse(generated.expires) : NaN;
  if (typeof generated.key !== 'string' || !/^sk-[A-Za-z0-9._-]{16,}$/.test(generated.key)
    || !Number.isFinite(expiresAt) || expiresAt <= Date.now()) {
    fail('LiteLLM returned an invalid employee key.');
  }
  return {
    action,
    client,
    githubLogin: account.login,
    userId,
    key: generated.key,
    expiresAt: new Date(expiresAt).toISOString(),
    models,
    reusedUser: Boolean(existing),
    gateway: origin,
  };
}
