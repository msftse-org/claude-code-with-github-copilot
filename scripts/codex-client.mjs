import { execFile, spawn } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { chmod, copyFile, lstat, mkdir, mkdtemp, readFile, realpath, rename, rm, writeFile } from 'node:fs/promises';
import { homedir, tmpdir } from 'node:os';
import { dirname, isAbsolute, join, resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { pathToFileURL } from 'node:url';
import { promisify } from 'node:util';

const exec = promisify(execFile);
const MODEL = /^gpt-[a-z0-9][a-z0-9.-]{1,63}$/;
const PROVIDER = 'ccgc';
const MCP_MAX_IN_FLIGHT = 8;
const MCP_REQUEST_TIMEOUT_MS = 45_000;
const MCP_CANCEL_TIMEOUT_MS = 5_000;

function fail(message) {
  throw new Error(message);
}

function validateProfile(profile) {
  if (!/^https:\/\/[A-Za-z0-9.-]+(?::[0-9]+)?$/.test(profile?.gateway)
    || !Array.isArray(profile.models) || !profile.models.length
    || profile.models.some(model => typeof model !== 'string' || !MODEL.test(model))
    || !profile.models.includes(profile.defaultModel)
    || profile.copilotCredentialName !== 'github-copilot-user'
    || !/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(profile.liteLLMUserId)
    || !/^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$/.test(profile.githubLogin)
    || !/^[a-f0-9]{64}$/.test(profile.keychainId)
    || (profile.chatGptSignIn !== undefined && typeof profile.chatGptSignIn !== 'boolean')
    || ![profile.codexPath, profile.nodePath].every(path => typeof path === 'string' && isAbsolute(path))) {
    fail('Invalid Codex profile; rerun enrollment with a dedicated Codex key.');
  }
}

export function createCatalog(models, routes, builtin) {
  if (!Array.isArray(routes?.data) || !Array.isArray(builtin?.models)) fail('Invalid model catalog information.');
  return {
    models: models.map(model => {
      if (!MODEL.test(model)) fail('Only explicit GPT model IDs are supported by Codex setup.');
      const native = builtin.models.find(entry => entry.slug === model);
      if (!native || !Number.isSafeInteger(native.context_window) || native.context_window < 1) {
        fail(`Installed Codex has no native metadata for ${model}; update Codex. No substitute model metadata is used.`);
      }
      const deployments = routes.data.filter(route => route?.model_name === model);
      if (!deployments.length || deployments.some(route =>
        route.litellm_params?.model !== `github_copilot/${model}`
        || route.litellm_params?.litellm_credential_name !== 'github-copilot-user'
        || ![undefined, 'github_copilot'].includes(route.litellm_params?.custom_llm_provider)
        || route.model_info?.mode !== 'responses'
        || !Number.isSafeInteger(route.model_info?.max_input_tokens) || route.model_info.max_input_tokens < 1)) {
        fail(`${model} needs a per-user Copilot Responses route with a verified max_input_tokens limit.`);
      }
      const limit = Math.min(...deployments.map(route => route.model_info.max_input_tokens));
      const entry = {
        ...native,
        context_window: Math.min(native.context_window, limit),
        max_context_window: Math.min(native.max_context_window ?? native.context_window, limit),
        visibility: 'list',
        upgrade: null,
      };
      if (typeof entry.auto_compact_token_limit === 'number') {
        entry.auto_compact_token_limit = Math.min(entry.auto_compact_token_limit, Math.floor(entry.context_window * 0.85));
      }
      return entry;
    }),
  };
}

export function configurationEdits(profile, catalogPath, helperPath) {
  validateProfile(profile);
  const chatGptSignIn = profile.chatGptSignIn === true;
  return Object.entries({
    model: profile.defaultModel,
    model_provider: PROVIDER,
    model_catalog_json: catalogPath,
    model_context_window: null,
    model_auto_compact_token_limit: null,
    web_search: 'disabled',
    [`model_providers.${PROVIDER}`]: {
      name: 'GitHub Copilot through the enterprise gateway',
      base_url: `${profile.gateway}/v1`,
      wire_api: 'responses',
      requires_openai_auth: chatGptSignIn,
      supports_websockets: false,
      ...(chatGptSignIn ? {
        gateway_oauth: {
          delivery: { kind: 'header', name: 'x-litellm-api-key', scheme: 'Bearer' },
          credential_export: {
            command: '/bin/bash',
            args: [helperPath, 'token-for', profile.gateway, profile.liteLLMUserId],
            timeout_ms: 10_000,
          },
        },
      } : {
        auth: {
          command: '/bin/bash',
          args: [helperPath, 'token-for', profile.gateway, profile.liteLLMUserId],
          timeout_ms: 10_000,
          refresh_interval_ms: 300_000,
        },
      }),
    },
    'mcp_servers.ccgc_github': {
      command: '/bin/bash',
      args: [helperPath, 'mcp-for', profile.gateway, profile.liteLLMUserId],
      enabled: true,
      required: true,
      enabled_tools: ['github-web_search'],
      startup_timeout_sec: 60,
      tool_timeout_sec: 60,
    },
  }).map(([keyPath, value]) => ({ keyPath, value, mergeStrategy: 'replace' }));
}

async function secureFile(path, { optional = false, privateOnly = true } = {}) {
  let info;
  try {
    info = await lstat(path);
  } catch (error) {
    if (optional && error.code === 'ENOENT') return false;
    throw error;
  }
  if (!info.isFile() || info.uid !== process.getuid() || (info.mode & (privateOnly ? 0o077 : 0o022))) {
    fail(`Unsafe file permissions: ${path}`);
  }
  return true;
}

async function privateDirectory(path) {
  await mkdir(path, { recursive: true, mode: 0o700 });
  const info = await lstat(path);
  if (!info.isDirectory() || info.uid !== process.getuid() || (info.mode & 0o022)) {
    fail(`Unsafe configuration directory: ${path}`);
  }
}

async function jsonFile(path) {
  await secureFile(path);
  return JSON.parse(await readFile(path, 'utf8'));
}

export async function bundledModels(codexPath, nodePath) {
  if (!isAbsolute(nodePath)) fail('Codex model discovery requires the selected Node.js executable.');
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-models-'));
  try {
    const { stdout } = await exec(codexPath, ['debug', 'models'], {
      env: { HOME: home, CODEX_HOME: home, PATH: `${dirname(nodePath)}:/usr/bin:/bin` },
      timeout: 30_000, maxBuffer: 16 * 1024 * 1024,
    });
    return JSON.parse(stdout);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
}

export async function withCodexConfig(codexPath, home, operation) {
  const child = spawn(codexPath, ['app-server', '--listen', 'stdio://'], {
    cwd: home,
    env: { ...process.env, HOME: home, CODEX_HOME: join(home, '.codex') },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  child.stderr.resume();
  const pending = new Map();
  let sequence = 0;
  let closed = false;
  const stop = () => {
    closed = true;
    for (const entry of pending.values()) {
      clearTimeout(entry.timer);
      entry.reject(new Error('Codex configuration service stopped unexpectedly.'));
    }
    pending.clear();
  };
  child.on('error', stop);
  child.on('exit', stop);
  child.stdin.on('error', stop);
  const lines = createInterface({ input: child.stdout });
  lines.on('line', line => {
    let message;
    try { message = JSON.parse(line); } catch { return; }
    const entry = pending.get(message.id);
    if (!entry) return;
    pending.delete(message.id);
    clearTimeout(entry.timer);
    if (message.error) entry.reject(new Error(`Codex ${entry.method} failed (code ${message.error.code}).`));
    else entry.resolve(message.result);
  });
  const call = (method, params) => new Promise((resolveCall, reject) => {
    if (closed) { reject(new Error('Codex configuration service is unavailable.')); return; }
    const id = ++sequence;
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error(`Codex ${method} timed out.`));
    }, 30_000);
    pending.set(id, { method, resolve: resolveCall, reject, timer });
    child.stdin.write(`${JSON.stringify({ id, method, params })}\n`);
  });
  try {
    await call('initialize', { clientInfo: { name: 'ccgc_setup', version: '1.0.0' } });
    child.stdin.write('{"method":"initialized"}\n');
    return await operation(call);
  } finally {
    lines.close();
    child.stdin.end();
    child.kill('SIGTERM');
    stop();
  }
}

function atPath(value, path) {
  return path.split('.').reduce((current, key) => current?.[key], value);
}

function verifyConfiguration(config, edits, chatGptSignIn = false) {
  const matches = (actual, expected) => {
    if (expected === null || typeof expected !== 'object') return actual === expected;
    if (Array.isArray(expected)) return Array.isArray(actual) && actual.length === expected.length
      && expected.every((value, index) => matches(actual[index], value));
    return actual && typeof actual === 'object'
      && Object.entries(expected).every(([key, value]) => matches(actual[key], value));
  };
  const hasOnlyKeys = (actual, keys) => actual && typeof actual === 'object'
    && !Array.isArray(actual) && Object.keys(actual).sort().join(',') === [...keys].sort().join(',');
  for (const edit of edits) {
    const actual = atPath(config, edit.keyPath);
    if (edit.value === null) {
      if (actual !== null && actual !== undefined) fail(`Codex ${edit.keyPath} overrides the approved model limit.`);
    } else if (!matches(actual, edit.value)) {
      fail(`Codex ${edit.keyPath} differs from the enrolled gateway configuration; run configure.`);
    }
  }
  const provider = config.model_providers?.[PROVIDER];
  if (chatGptSignIn && provider?.auth != null) {
    fail('ChatGPT sign-in cannot use the provider auth setting; run configure.');
  }
  if (chatGptSignIn && (!hasOnlyKeys(provider?.gateway_oauth, ['credential_export', 'delivery'])
    || !hasOnlyKeys(provider.gateway_oauth.credential_export, ['command', 'args', 'timeout_ms'])
    || !hasOnlyKeys(provider.gateway_oauth.delivery, ['kind', 'name', 'scheme']))) {
    fail('Codex gateway authentication contains unexpected settings; run configure.');
  }
  if (!chatGptSignIn && provider?.gateway_oauth != null) {
    fail('Without ChatGPT sign-in, Codex must not use ChatGPT gateway settings; run configure.');
  }
  for (const field of ['env_key', 'experimental_bearer_token', 'http_headers', 'env_http_headers', 'query_params', 'model_catalog_url']) {
    if (provider?.[field] != null && JSON.stringify(provider[field]) !== '{}') {
      fail(`A conflicting Codex provider setting (${field}) remains; contact IT.`);
    }
  }
}

export async function installCodex(profile, routes, profilePath, home = homedir()) {
  validateProfile(profile);
  if (resolve(profilePath) !== join(home, '.local/share/ccgc/codex/profile.json')) fail('Unexpected Codex profile destination.');
  home = await realpath(home);
  profilePath = join(home, '.local/share/ccgc/codex/profile.json');
  const directory = dirname(profilePath);
  const configPath = join(home, '.codex/config.toml');
  const helper = join(directory, 'ccgc-codex-macos.sh');
  await privateDirectory(directory);
  await privateDirectory(dirname(configPath));
  await secureFile(profilePath, { optional: true });
  const hadConfig = await secureFile(configPath, { optional: true, privateOnly: false });
  const catalog = createCatalog(profile.models, routes, await bundledModels(profile.codexPath, profile.nodePath));
  const bytes = `${JSON.stringify(catalog, null, 2)}\n`;
  const catalogPath = join(directory, `models-${createHash('sha256').update(bytes).digest('hex')}.json`);
  if (!await secureFile(catalogPath, { optional: true })) {
    await writeFile(catalogPath, bytes, { flag: 'wx', mode: 0o600 });
  } else if (await readFile(catalogPath, 'utf8') !== bytes) {
    fail('The existing Codex catalog does not match its digest.');
  }
  const edits = configurationEdits(profile, catalogPath, helper);
  const staged = `${profilePath}.${randomUUID()}.tmp`;
  let backup;
  try {
    await writeFile(staged, `${JSON.stringify(profile, null, 2)}\n`, { flag: 'wx', mode: 0o600 });
    await withCodexConfig(profile.codexPath, home, async call => {
      const before = await call('config/read', { includeLayers: true });
      const layer = before.layers?.find(item => item.name?.type === 'user' && item.name.file === configPath && !item.name.profile);
      if (!layer || typeof layer.version !== 'string') fail('Codex did not supply a versioned user configuration layer.');
      if (hadConfig) {
        backup = `${configPath}.ccgc-backup-${randomUUID()}`;
        await copyFile(configPath, backup);
        await chmod(backup, 0o600);
      }
      const written = await call('config/batchWrite', {
        filePath: configPath, expectedVersion: layer.version, edits,
      });
      try {
        const after = await call('config/read', { includeLayers: true });
        verifyConfiguration(after.config, edits, profile.chatGptSignIn === true);
        await chmod(configPath, 0o600);
        await rename(staged, profilePath);
      } catch (error) {
        const restore = edits.map(edit => ({ ...edit, value: atPath(layer.config, edit.keyPath) ?? null }));
        try {
          if (typeof written.version !== 'string') fail('Missing configuration version.');
          await call('config/batchWrite', { filePath: configPath, expectedVersion: written.version, edits: restore });
        } catch {
          fail(`Codex configuration changed concurrently; restore the private backup ${backup ?? '(no previous config)'}.`);
        }
        throw error;
      }
    });
  } finally {
    await rm(staged, { force: true });
  }
  return { catalogPath, backup };
}

async function verifyCodex(profile, routes, profilePath) {
  validateProfile(profile);
  const expected = createCatalog(profile.models, routes, await bundledModels(profile.codexPath, profile.nodePath));
  await withCodexConfig(profile.codexPath, homedir(), async call => {
    const { config } = await call('config/read', { includeLayers: true });
    if (typeof config.model_catalog_json !== 'string' || dirname(config.model_catalog_json) !== dirname(profilePath)) {
      fail('Codex is not using its enrolled model catalog.');
    }
    const catalog = await jsonFile(config.model_catalog_json);
    if (JSON.stringify(catalog) !== JSON.stringify(expected)) fail('Codex model metadata changed; run configure.');
    verifyConfiguration(config, configurationEdits(profile, config.model_catalog_json, join(dirname(profilePath), 'ccgc-codex-macos.sh')), profile.chatGptSignIn === true);
  });
}

export async function readMcpResponse(response, id) {
  if (!response.ok) fail(`Gateway MCP returned HTTP ${response.status}.`);
  if (id === undefined) {
    await response.body?.cancel();
    return undefined;
  }
  if (response.status === 202) fail('Gateway MCP accepted a request without returning its required response.');
  const streaming = response.headers.get('content-type')?.includes('text/event-stream');
  const reader = response.body?.getReader();
  if (!reader) fail('Gateway MCP returned an empty response.');
  const decoder = new TextDecoder();
  let buffer = '';
  let size = 0;
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > 2 * 1024 * 1024) fail('Gateway MCP response exceeded the size limit.');
      buffer += decoder.decode(value, { stream: true });
      if (!streaming) continue;
      let separator;
      while ((separator = /\r?\n\r?\n/.exec(buffer))) {
        const block = buffer.slice(0, separator.index);
        buffer = buffer.slice(separator.index + separator[0].length);
        const data = block.split(/\r?\n/).filter(line => line.startsWith('data:')).map(line => line.slice(5).trimStart()).join('\n');
        if (!data || data === '[DONE]') continue;
        const message = JSON.parse(data);
        if (message.id === id) return message;
      }
    }
    if (!streaming) {
      const message = JSON.parse(buffer + decoder.decode());
      if (message.id === id) return message;
    }
    fail('Gateway MCP did not return the matching response.');
  } finally {
    await reader.cancel().catch(() => {});
  }
}

export async function forwardMcpRequest(request, {
  gateway, headers, sessionId, protocolVersion, fetcher = fetch, signal, timeoutMs = MCP_REQUEST_TIMEOUT_MS,
}) {
  const allowed = ['initialize', 'notifications/initialized', 'notifications/cancelled', 'ping', 'tools/list', 'tools/call'];
  if (request?.jsonrpc !== '2.0' || !allowed.includes(request.method)
    || (request.method === 'tools/call' && request.params?.name !== 'github-web_search')) {
    fail('Only the enrolled GitHub web-search MCP protocol is permitted.');
  }
  if (!/^https:\/\/[A-Za-z0-9.-]+(?::[0-9]+)?$/.test(gateway)) fail('Invalid MCP gateway.');
  const timeoutSignal = AbortSignal.timeout(timeoutMs);
  const response = await fetcher(`${gateway}/github/mcp`, {
    method: 'POST', redirect: 'error',
    signal: signal ? AbortSignal.any([signal, timeoutSignal]) : timeoutSignal,
    headers: {
      ...headers,
      'content-type': 'application/json',
      accept: 'application/json, text/event-stream',
      ...(sessionId && { 'mcp-session-id': sessionId }),
      ...(protocolVersion && { 'mcp-protocol-version': protocolVersion }),
    },
    body: JSON.stringify(request),
  });
  const message = await readMcpResponse(response, request.id);
  if (request.method === 'tools/list' && message?.result
    && (message.result.tools?.length !== 1 || message.result.tools[0].name !== 'github-web_search')) {
    fail('Gateway MCP must expose only github-web_search.');
  }
  return { message, sessionId: response.headers.get('mcp-session-id') ?? sessionId };
}

function sameMcpIdentity(sessionProfile, currentProfile) {
  return sessionProfile.gateway === currentProfile.gateway
    && sessionProfile.liteLLMUserId === currentProfile.liteLLMUserId
    && sessionProfile.githubLogin.toLowerCase() === currentProfile.githubLogin.toLowerCase();
}

async function mcpCredentialHeaders(profile, helper) {
  const { stdout } = await exec('/bin/bash', [
    helper, 'mcp-headers', profile.gateway, profile.liteLLMUserId, profile.githubLogin,
  ], { timeout: 20_000, maxBuffer: 16_384 });
  const headers = JSON.parse(stdout);
  for (const name of ['x-litellm-api-key', 'x-mcp-github-authorization']) {
    if (typeof headers[name] !== 'string' || !/^Bearer [A-Za-z0-9._-]+$/.test(headers[name])) {
      fail('Invalid MCP credential helper response.');
    }
  }
  return headers;
}

export async function runMcp(profilePath, {
  expectedGateway,
  expectedUserId,
  input = process.stdin,
  output = process.stdout,
  errorOutput = process.stderr,
  fetcher = fetch,
  credentialProvider = mcpCredentialHeaders,
} = {}) {
  if ((expectedGateway === undefined) !== (expectedUserId === undefined)) {
    fail('Codex MCP identity binding requires both the gateway and employee ID.');
  }
  const profile = await jsonFile(profilePath);
  validateProfile(profile);
  // The launcher validated the configured target earlier; this profile may have been replaced since.
  if (expectedGateway !== undefined
    && (profile.gateway !== expectedGateway || profile.liteLLMUserId !== expectedUserId)) {
    fail('Codex configuration targets a different gateway or employee; start a new session after configure.');
  }
  const helper = join(dirname(profilePath), 'ccgc-codex-macos.sh');
  if (credentialProvider === mcpCredentialHeaders) await secureFile(helper);

  const inFlight = new Map();
  const pending = new Set();
  const lines = createInterface({ input, crlfDelay: Infinity });
  let sessionId;
  let protocolVersion;
  let initialization;
  let initializedNotification;
  let initialized = false;
  let handshakeComplete = false;
  let activeRequests = 0;

  const writeError = (request, message, code = -32000) => {
    if (request?.id !== undefined) {
      output.write(`${JSON.stringify({
        jsonrpc: '2.0', id: request.id, error: { code, message },
      })}\n`);
    } else {
      errorOutput.write('Enterprise GitHub MCP notification failed.\n');
    }
  };
  const track = task => {
    const tracked = task.finally(() => pending.delete(tracked));
    pending.add(tracked);
  };

  const cancelRequest = async request => {
    const targetId = request.params?.requestId;
    if (typeof targetId !== 'string' && typeof targetId !== 'number') return;
    const state = inFlight.get(JSON.stringify(targetId));
    if (!state) return;
    state.cancelled = true;
    try {
      const headers = state.headers ?? await state.headersPromise;
      await forwardMcpRequest(request, {
        gateway: profile.gateway,
        headers,
        sessionId: state.sessionId ?? sessionId,
        protocolVersion: state.protocolVersion ?? protocolVersion,
        fetcher,
        timeoutMs: MCP_CANCEL_TIMEOUT_MS,
      });
    } catch {
      errorOutput.write('Enterprise GitHub MCP cancellation forwarding failed.\n');
    } finally {
      state.controller.abort(new Error('MCP request cancelled'));
    }
  };

  const dispatch = request => {
    if (request?.method === 'notifications/cancelled') {
      track(cancelRequest(request));
      return;
    }
    if (request?.method === 'initialize' && initialization) {
      writeError(request, 'MCP session is already initialized.');
      return;
    }
    if (request?.method === 'notifications/initialized' && (!initialization || initializedNotification)) {
      writeError(request, 'Unexpected MCP initialized notification.');
      return;
    }
    const requiresHandshake = !['initialize', 'notifications/initialized', 'ping'].includes(request?.method);
    if (requiresHandshake && !initializedNotification) {
      writeError(request, 'MCP initialization and initialized notification are required before tool requests.');
      return;
    }
    if (activeRequests >= MCP_MAX_IN_FLIGHT) {
      writeError(request, 'Too many concurrent enterprise MCP requests.');
      return;
    }
    const requestKey = request?.id === undefined ? undefined : JSON.stringify(request.id);
    if (requestKey !== undefined && inFlight.has(requestKey)) {
      writeError(request, 'Duplicate in-flight MCP request ID.');
      return;
    }
    activeRequests++;
    const controller = new AbortController();
    const state = {
      controller,
      cancelled: false,
      headers: undefined,
      sessionId: undefined,
      protocolVersion: undefined,
      headersPromise: undefined,
    };
    if (requestKey !== undefined) inFlight.set(requestKey, state);

    const waitForInitialization = request?.method === 'initialize' ? undefined : initialization;
    const waitForHandshake = requiresHandshake ? initializedNotification : undefined;
    state.headersPromise = (async () => {
      if (waitForInitialization) {
        await waitForInitialization;
        if (!initialized) fail('MCP initialization did not complete.');
      }
      if (waitForHandshake) {
        await waitForHandshake;
        if (!handshakeComplete) fail('MCP initialized notification did not complete.');
      }
      const currentProfile = await jsonFile(profilePath);
      validateProfile(currentProfile);
      if (!sameMcpIdentity(profile, currentProfile)) {
        fail('Codex MCP session targets a different gateway or employee; restart Codex after configure.');
      }
      return credentialProvider(profile, helper);
    })();

    const task = (async () => {
      try {
        state.headers = await state.headersPromise;
        state.sessionId = sessionId;
        state.protocolVersion = protocolVersion;
        const result = await forwardMcpRequest(request, {
          gateway: profile.gateway,
          headers: state.headers,
          sessionId: state.sessionId,
          protocolVersion: state.protocolVersion,
          fetcher,
          signal: controller.signal,
        });
        if (result.sessionId) sessionId = result.sessionId;
        if (request.method === 'initialize') {
          protocolVersion = result.message?.result?.protocolVersion;
          if (result.message?.error || typeof protocolVersion !== 'string' || !protocolVersion) {
            fail('Gateway MCP initialization did not succeed.');
          }
          initialized = true;
        }
        if (request.method === 'notifications/initialized') handshakeComplete = true;
        if (result.message) output.write(`${JSON.stringify(result.message)}\n`);
      } catch {
        writeError(
          request,
          state.cancelled ? 'MCP request cancelled.' : 'Enterprise GitHub MCP failed. Run the Codex helper doctor; no direct-GitHub fallback was used.',
          state.cancelled ? -32800 : -32000,
        );
      } finally {
        if (requestKey !== undefined) inFlight.delete(requestKey);
        activeRequests--;
      }
    })();
    if (request?.method === 'initialize') {
      initialization = task;
    } else if (request?.method === 'notifications/initialized') {
      initializedNotification = task;
    }
    track(task);
  };

  for await (const line of lines) {
    try {
      if (line.length > 1024 * 1024) fail('MCP request exceeded the size limit.');
      dispatch(JSON.parse(line));
    } catch {
      errorOutput.write('Enterprise GitHub MCP request was invalid.\n');
    }
  }
  await Promise.all(pending);
}

async function main() {
  const [command, path, routesPath, profilePath] = process.argv.slice(2);
  if (command === 'mcp') {
    return runMcp(path, routesPath === undefined && profilePath === undefined
      ? {}
      : { expectedGateway: routesPath, expectedUserId: profilePath });
  }
  const value = await jsonFile(path);
  if (command === 'check-response') {
    const text = (value.output ?? []).flatMap(item => item.content ?? [])
      .filter(item => item.type === 'output_text').map(item => item.text).join('');
    if (value.status !== 'completed' || text.trim() !== 'CCGC_CODEX_READY') fail('The Copilot Responses probe did not complete with the expected output.');
    return;
  }
  const routes = await jsonFile(routesPath);
  if (command === 'verify') return verifyCodex(value, routes, path);
  if (command !== 'install') fail('Unknown Codex helper command.');
  const result = await installCodex(value, routes, profilePath);
  if (result.backup) process.stdout.write(`Private Codex configuration backup: ${result.backup}\n`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  main().catch(error => {
    // Subprocess failures can contain credential-bearing stdout/stderr.
    console.error(error?.cmd || error?.stdout || error?.stderr
      ? 'ERROR: Codex helper failed; check the official CLI and Node.js installation.'
      : `ERROR: ${error instanceof Error ? error.message : 'Codex helper failed.'}`);
    process.exitCode = 1;
  });
}
