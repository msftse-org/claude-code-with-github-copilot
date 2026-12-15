import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { chmod, mkdir, mkdtemp, readFile, readdir, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { Readable, Writable } from 'node:stream';
import test from 'node:test';
import { writeInstaller } from '../scripts/build-installer.mjs';
import {
  bundledModels, createCatalog, configurationEdits, forwardMcpRequest, installCodex, readMcpResponse, runMcp, withCodexConfig,
} from '../scripts/codex-client.mjs';
import type { CodexProfile, ModelRoutes } from '../scripts/codex-client.mjs';

const model = 'gpt-6.1-sol';
const profile: CodexProfile = {
  gateway: 'https://litellm.example', models: [model], defaultModel: model,
  githubLogin: 'employee',
  copilotCredentialName: 'github-copilot-user', keychainId: 'a'.repeat(64),
  liteLLMUserId: '12345678-1234-4234-8234-123456789012',
  nodePath: process.execPath, codexPath: '/usr/local/bin/codex',
};
const routes: ModelRoutes = { data: [{
  model_name: model,
  litellm_params: { model: `github_copilot/${model}`, litellm_credential_name: 'github-copilot-user' },
  model_info: { mode: 'responses', max_input_tokens: 200_000 },
}] };
const builtin = { models: [{ slug: model, context_window: 500_000, max_context_window: 872_000, base_instructions: 'native instructions' }] };

test('Codex metadata retains exact native instructions while capping Copilot context limits', () => {
  const catalog = createCatalog([model], routes, builtin);
  assert.equal(catalog.models[0]?.context_window, 200_000);
  assert.equal(catalog.models[0]?.max_context_window, 200_000);
  assert.equal(catalog.models[0]?.base_instructions, 'native instructions');
  assert.throws(() => createCatalog([model], routes, { models: [] }), /No substitute model metadata/);
  const bad = structuredClone(routes);
  bad.data[0]!.model_info.mode = 'chat';
  assert.throws(() => createCatalog([model], bad, builtin), /per-user Copilot Responses/);
});

test('configuration uses command-backed Keychain auth and a restricted stdio MCP helper, never a local model gateway', () => {
  const edits = configurationEdits(profile, '/private/models.json', '/private/helper.sh');
  const provider = edits.find(edit => edit.keyPath === 'model_providers.ccgc')?.value as Record<string, unknown>;
  assert.equal(provider.base_url, 'https://litellm.example/v1');
  assert.equal(provider.wire_api, 'responses');
  assert.equal(provider.supports_websockets, false);
  assert.deepEqual(provider.auth, { command: '/bin/bash', args: ['/private/helper.sh', 'token-for', profile.gateway, profile.liteLLMUserId], timeout_ms: 10000, refresh_interval_ms: 300000 });
  assert.equal('env_key' in provider, false);
  assert.equal(edits.find(edit => edit.keyPath === 'web_search')?.value, 'disabled');
  assert.ok(edits.every(edit => !edit.keyPath.startsWith('approval_policy') && !edit.keyPath.startsWith('sandbox')));
});

test('ChatGPT sign-in sends the Keychain gateway key through a separate credential-export header', () => {
  const edits = configurationEdits({ ...profile, chatGptSignIn: true }, '/private/models.json', '/private/helper.sh');
  const provider = edits.find(edit => edit.keyPath === 'model_providers.ccgc')?.value as Record<string, unknown>;
  assert.equal(provider.requires_openai_auth, true);
  assert.equal('auth' in provider, false);
  assert.deepEqual(provider.gateway_oauth, {
    delivery: { kind: 'header', name: 'x-litellm-api-key', scheme: 'Bearer' },
    credential_export: {
      command: '/bin/bash',
      args: ['/private/helper.sh', 'token-for', profile.gateway, profile.liteLLMUserId],
      timeout_ms: 10_000,
    },
  });
});

test('npm Codex launcher resolves its Node shebang using the selected Node executable path', async () => {
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-npm-launcher-'));
  try {
    const launcher = join(home, 'codex');
    await writeFile(launcher, '#!/usr/bin/env node\nprocess.stdout.write(JSON.stringify({ models: [] }));\n', { mode: 0o700 });
    assert.deepEqual(await bundledModels(launcher, process.execPath), { models: [] });
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('MCP forwarding carries separate per-user credentials to Azure and only permits web search', async () => {
  const headers = { 'x-litellm-api-key': 'Bearer synthetic-key', 'x-mcp-github-authorization': 'Bearer synthetic-github' };
  let calls = 0;
  const fetcher: typeof fetch = async (url, init) => {
    calls++;
    assert.equal(url, 'https://litellm.example/github/mcp');
    assert.equal(init?.redirect, 'error');
    assert.equal(new Headers(init?.headers).get('x-litellm-api-key'), headers['x-litellm-api-key']);
    assert.equal(new Headers(init?.headers).get('mcp-session-id'), 'session-one');
    return Response.json({ jsonrpc: '2.0', id: 2, result: { tools: [{ name: 'github-web_search' }] } });
  };
  const result = await forwardMcpRequest({ jsonrpc: '2.0', id: 2, method: 'tools/list' }, {
    gateway: profile.gateway, headers, sessionId: 'session-one', fetcher,
  });
  assert.equal(result.message?.id, 2);
  await assert.rejects(forwardMcpRequest({
    jsonrpc: '2.0', id: 3, method: 'tools/call', params: { name: 'create_issue' },
  }, { gateway: profile.gateway, headers, fetcher }), /Only the enrolled/);
  assert.equal(calls, 1);
});

test('MCP handles SSE responses without waiting for a long-lived connection to close', async () => {
  let cancelled = false;
  const body = new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(': keepalive\r\n\r\ndata: {"jsonrpc":"2.0","id":1,"result":{"ok":true}}\r\n\r\n'));
    },
    cancel() { cancelled = true; },
  });
  const result = await readMcpResponse(new Response(body, { headers: { 'content-type': 'text/event-stream' } }), 1);
  assert.equal(result?.result.ok, true);
  assert.equal(cancelled, true);
});

function captureMcpOutput() {
  const chunks: Buffer[] = [];
  const stream = new Writable({
    write(chunk, _encoding, callback) {
      chunks.push(Buffer.from(chunk));
      callback();
    },
  });
  return { stream, text: () => Buffer.concat(chunks).toString('utf8') };
}

function mcpInitialize(id: number) {
  return { jsonrpc: '2.0', id, method: 'initialize', params: {
    protocolVersion: '2025-03-26', capabilities: {}, clientInfo: { name: 'test', version: '1' },
  } };
}

function mcpInitializeResponse(id: number) {
  return Response.json({
    jsonrpc: '2.0', id, result: {
      protocolVersion: '2025-03-26', capabilities: {}, serverInfo: { name: 'test', version: '1' },
    },
  }, { headers: { 'mcp-session-id': 'session-one' } });
}

function mcpInitialized() {
  return { jsonrpc: '2.0', method: 'notifications/initialized' };
}

test('MCP handshake finishes before tool requests despite delayed notification credentials and acknowledgement', async () => {
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-mcp-handshake-'));
  try {
    const profilePath = join(home, 'profile.json');
    await writeFile(profilePath, JSON.stringify(profile), { mode: 0o600 });
    const output = captureMcpOutput();
    const events: string[] = [];
    let credentialCalls = 0;
    let ready = false;
    const fetcher: typeof fetch = async (_url, init) => {
      const request = JSON.parse(String(init?.body));
      events.push(request.method);
      if (request.method === 'initialize') return mcpInitializeResponse(request.id);
      if (request.method === 'notifications/initialized') {
        assert.equal(new Headers(init?.headers).get('mcp-session-id'), 'session-one');
        await new Promise(resolve => setTimeout(resolve, 30));
        ready = true;
        events.push('handshake-complete');
        return new Response(null, { status: 202 });
      }
      if (!ready) return new Response(null, { status: 409 });
      return Response.json({ jsonrpc: '2.0', id: request.id, result: { tools: [{ name: 'github-web_search' }] } });
    };
    await runMcp(profilePath, {
      input: Readable.from([
        `${JSON.stringify(mcpInitialize(1))}\n`,
        `${JSON.stringify(mcpInitialized())}\n`,
        `${JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list' })}\n`,
      ]),
      output: output.stream,
      credentialProvider: async () => {
        if (++credentialCalls === 2) await new Promise(resolve => setTimeout(resolve, 30));
        return { 'x-litellm-api-key': 'Bearer synthetic-key', 'x-mcp-github-authorization': 'Bearer synthetic-github' };
      },
      fetcher,
    });
    assert.deepEqual(events, ['initialize', 'notifications/initialized', 'handshake-complete', 'tools/list']);
    assert.equal(output.text().includes('"id":2,"result"'), true);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('MCP refuses tool requests when either handshake phase fails or the notification is missing', async () => {
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-mcp-handshake-failure-'));
  try {
    const profilePath = join(home, 'profile.json');
    await writeFile(profilePath, JSON.stringify(profile), { mode: 0o600 });
    for (const failure of ['initialize', 'notifications/initialized', 'missing-notification', 'missing-initialize']) {
      const output = captureMcpOutput();
      const errors = captureMcpOutput();
      const events: string[] = [];
      const fetcher: typeof fetch = async (_url, init) => {
        const request = JSON.parse(String(init?.body));
        events.push(request.method);
        if (request.method === 'initialize') {
          if (failure === 'initialize') return Response.json({ jsonrpc: '2.0', id: request.id, error: { code: -32603, message: 'synthetic' } });
          return mcpInitializeResponse(request.id);
        }
        if (request.method === 'notifications/initialized') return new Response(null, { status: 503 });
        return Response.json({ jsonrpc: '2.0', id: request.id, result: { tools: [{ name: 'github-web_search' }] } });
      };
      await runMcp(profilePath, {
        input: Readable.from([
          ...(failure === 'missing-initialize' ? [] : [`${JSON.stringify(mcpInitialize(1))}\n`]),
          ...(failure === 'missing-notification' ? [] : [`${JSON.stringify(mcpInitialized())}\n`]),
          `${JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list' })}\n`,
        ]),
        output: output.stream,
        errorOutput: errors.stream,
        credentialProvider: async () => ({
          'x-litellm-api-key': 'Bearer synthetic-key', 'x-mcp-github-authorization': 'Bearer synthetic-github',
        }),
        fetcher,
      });
      assert.equal(events.includes('tools/list'), false, failure);
      assert.equal(events.includes('notifications/initialized'), failure === 'notifications/initialized', failure);
      assert.equal(output.text().includes('"id":2,"error"'), true, failure);
    }
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('running MCP session refuses credentials after gateway or employee identity changes', async () => {
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-mcp-binding-'));
  try {
    const changes = [
      { gateway: 'https://other.example' },
      { liteLLMUserId: '22345678-1234-4234-8234-123456789012' },
      { githubLogin: 'another-employee' },
    ];
    for (const [index, change] of changes.entries()) {
      const profilePath = join(home, `profile-${index}.json`);
      await writeFile(profilePath, JSON.stringify(profile), { mode: 0o600 });
      const output = captureMcpOutput();
      let credentialCalls = 0;
      let fetchCalls = 0;
      const fetcher: typeof fetch = async (_url, init) => {
        fetchCalls++;
        const request = JSON.parse(String(init?.body));
        await writeFile(profilePath, JSON.stringify({ ...profile, ...change }), { mode: 0o600 });
        return mcpInitializeResponse(request.id);
      };
      await runMcp(profilePath, {
        input: Readable.from([
          `${JSON.stringify(mcpInitialize(1))}\n`,
          `${JSON.stringify(mcpInitialized())}\n`,
          `${JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list' })}\n`,
        ]),
        output: output.stream,
        credentialProvider: async () => {
          credentialCalls++;
          return { 'x-litellm-api-key': 'Bearer synthetic-key', 'x-mcp-github-authorization': 'Bearer synthetic-github' };
        },
        fetcher,
      });
      const messages = output.text().trim().split('\n').map(line => JSON.parse(line));
      assert.equal(credentialCalls, 1);
      assert.equal(fetchCalls, 1);
      assert.equal(messages.some(message => message.id === 2 && message.error), true);
    }

    const profilePath = join(home, 'profile-renewed.json');
    await writeFile(profilePath, JSON.stringify(profile), { mode: 0o600 });
    const output = captureMcpOutput();
    let credentialCalls = 0;
    const fetcher: typeof fetch = async (_url, init) => {
      const request = JSON.parse(String(init?.body));
      if (request.method === 'initialize') {
        await writeFile(profilePath, JSON.stringify({ ...profile, keychainId: 'b'.repeat(64) }), { mode: 0o600 });
        return mcpInitializeResponse(request.id);
      }
      if (request.method === 'notifications/initialized') return new Response(null, { status: 202 });
      return Response.json({ jsonrpc: '2.0', id: request.id, result: { tools: [{ name: 'github-web_search' }] } });
    };
    await runMcp(profilePath, {
      input: Readable.from([
        `${JSON.stringify(mcpInitialize(1))}\n`,
        `${JSON.stringify(mcpInitialized())}\n`,
        `${JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list' })}\n`,
      ]),
      output: output.stream,
      credentialProvider: async () => {
        credentialCalls++;
        return { 'x-litellm-api-key': 'Bearer synthetic-key', 'x-mcp-github-authorization': 'Bearer synthetic-github' };
      },
      fetcher,
    });
    assert.equal(credentialCalls, 3);
    assert.equal(output.text().includes('"id":2,"result"'), true);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('independent MCP requests dispatch concurrently', async () => {
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-mcp-concurrency-'));
  try {
    const profilePath = join(home, 'profile.json');
    await writeFile(profilePath, JSON.stringify(profile), { mode: 0o600 });
    const output = captureMcpOutput();
    let active = 0;
    let maximumActive = 0;
    const fetcher: typeof fetch = async (_url, init) => {
      const request = JSON.parse(String(init?.body));
      if (request.method === 'initialize') return mcpInitializeResponse(request.id);
      if (request.method === 'notifications/initialized') return new Response(null, { status: 202 });
      active++;
      maximumActive = Math.max(maximumActive, active);
      await new Promise(resolve => setTimeout(resolve, 40));
      active--;
      return Response.json({ jsonrpc: '2.0', id: request.id, result: { content: [] } });
    };
    await runMcp(profilePath, {
      input: Readable.from([
        `${JSON.stringify(mcpInitialize(1))}\n`,
        `${JSON.stringify(mcpInitialized())}\n`,
        `${JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name: 'github-web_search' } })}\n`,
        `${JSON.stringify({ jsonrpc: '2.0', id: 3, method: 'tools/call', params: { name: 'github-web_search' } })}\n`,
      ]),
      output: output.stream,
      credentialProvider: async () => ({
        'x-litellm-api-key': 'Bearer synthetic-key', 'x-mcp-github-authorization': 'Bearer synthetic-github',
      }),
      fetcher,
    });
    assert.equal(maximumActive, 2);
    const messages = output.text().trim().split('\n').map(line => JSON.parse(line));
    assert.deepEqual(messages.map(message => message.id).sort(), [1, 2, 3]);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('MCP cancellation reaches the gateway before aborting the outstanding request', async () => {
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-mcp-cancel-'));
  try {
    const profilePath = join(home, 'profile.json');
    await writeFile(profilePath, JSON.stringify(profile), { mode: 0o600 });
    const output = captureMcpOutput();
    const events: string[] = [];
    const fetcher: typeof fetch = async (_url, init) => {
      const request = JSON.parse(String(init?.body));
      if (request.method === 'initialize') return mcpInitializeResponse(request.id);
      if (request.method === 'notifications/initialized') return new Response(null, { status: 202 });
      if (request.method === 'notifications/cancelled') {
        events.push('cancel-forwarded');
        return new Response(null, { status: 202 });
      }
      return new Promise((_resolve, reject) => {
        const signal = init?.signal;
        const abort = () => {
          events.push('request-aborted');
          reject(signal?.reason);
        };
        if (signal?.aborted) abort();
        else signal?.addEventListener('abort', abort, { once: true });
      });
    };
    await runMcp(profilePath, {
      input: Readable.from([
        `${JSON.stringify(mcpInitialize(1))}\n`,
        `${JSON.stringify(mcpInitialized())}\n`,
        `${JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name: 'github-web_search' } })}\n`,
        `${JSON.stringify({ jsonrpc: '2.0', method: 'notifications/cancelled', params: { requestId: 2 } })}\n`,
      ]),
      output: output.stream,
      credentialProvider: async () => ({
        'x-litellm-api-key': 'Bearer synthetic-key', 'x-mcp-github-authorization': 'Bearer synthetic-github',
      }),
      fetcher,
    });
    assert.deepEqual(events, ['cancel-forwarded', 'request-aborted']);
    const messages = output.text().trim().split('\n').map(line => JSON.parse(line));
    assert.equal(messages.some(message => message.id === 2 && message.error?.code === -32800), true);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('MCP validates its initial profile against the configured gateway and employee before any credential or request', async () => {
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-mcp-target-'));
  try {
    const profilePath = join(home, 'profile.json');
    const expected = { expectedGateway: profile.gateway, expectedUserId: profile.liteLLMUserId };
    const run = async (replacement: Partial<CodexProfile>, options: Record<string, string | undefined>) => {
      await writeFile(profilePath, JSON.stringify({ ...profile, ...replacement }), { mode: 0o600 });
      const output = captureMcpOutput();
      let credentialCalls = 0;
      let requests = 0;
      const attempt = runMcp(profilePath, {
        ...options,
        input: Readable.from([`${JSON.stringify(mcpInitialize(1))}\n`]),
        output: output.stream,
        credentialProvider: async () => {
          credentialCalls++;
          return { 'x-litellm-api-key': 'Bearer synthetic-key', 'x-mcp-github-authorization': 'Bearer synthetic-github' };
        },
        fetcher: async (_url, init) => {
          requests++;
          return mcpInitializeResponse(JSON.parse(String(init?.body)).id);
        },
      });
      return { attempt, output, calls: () => ({ credentialCalls, requests }) };
    };

    for (const replacement of [{ gateway: 'https://other.example' }, { liteLLMUserId: '22345678-1234-4234-8234-123456789012' }]) {
      const result = await run(replacement, expected);
      await assert.rejects(result.attempt, /different gateway or employee/);
      assert.deepEqual(result.calls(), { credentialCalls: 0, requests: 0 });
      assert.equal(result.output.text(), '');
    }
    await assert.rejects((await run({}, { expectedGateway: profile.gateway })).attempt, /both the gateway and employee/);
    await assert.rejects((await run({}, { expectedUserId: profile.liteLLMUserId })).attempt, /both the gateway and employee/);

    const matching = await run({}, expected);
    await matching.attempt;
    assert.deepEqual(matching.calls(), { credentialCalls: 1, requests: 1 });
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('mcp-for rejects a profile replaced after the shell check and before the Node runtime reads it', {
  skip: process.platform !== 'darwin',
}, async () => {
  const home = await realpath(await mkdtemp(join(tmpdir(), 'ccgc-codex-mcp-race-')));
  try {
    const directory = join(home, '.local/share/ccgc/codex');
    await mkdir(directory, { recursive: true, mode: 0o700 });
    const output = join(home, 'setup.command');
    await writeInstaller({ gateway: profile.gateway, client: 'codex', output });
    // The configured node runs between the shell's identity check and the runtime's first profile read.
    const swappingNode = join(home, 'swapping-node');
    await writeFile(swappingNode, '#!/bin/bash\n/bin/mv "$REPLACEMENT_PROFILE" "$ACTIVE_PROFILE"\nexec "$REAL_NODE" "$@"\n', { mode: 0o700 });
    const profilePath = join(directory, 'profile.json');
    const replacementPath = join(home, 'replacement.json');
    const direct = { authMethod: 'litellmKey', inferenceAuthentication: 'directKey' };
    await writeFile(join(directory, 'codex-client.mjs'), await readFile(new URL('../scripts/codex-client.mjs', import.meta.url)), { mode: 0o600 });
    await writeFile(join(directory, 'ccgc-codex-macos.sh'), await readFile(output), { mode: 0o600 });
    const invoke = () => execFileSync('/bin/bash', [output, 'mcp-for', profile.gateway, profile.liteLLMUserId], {
      encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
      env: { ...process.env, HOME: home, REPLACEMENT_PROFILE: replacementPath, ACTIVE_PROFILE: profilePath, REAL_NODE: process.execPath },
    });
    for (const change of [{ gateway: 'https://other.example' }, { liteLLMUserId: '22345678-1234-4234-8234-123456789012' }]) {
      const replacement = { ...profile, ...direct, nodePath: swappingNode, ...change };
      await writeFile(profilePath, JSON.stringify({ ...profile, ...direct, nodePath: swappingNode }), { mode: 0o600 });
      await writeFile(replacementPath, JSON.stringify(replacement), { mode: 0o600 });
      assert.throws(invoke, /different gateway or employee/);
      assert.deepEqual(JSON.parse(await readFile(profilePath, 'utf8')), replacement);
    }
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('Codex setup bundles dependency-free helpers into one script and retains a distinct profile', async () => {
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-bundle-'));
  try {
    const output = join(home, 'codex.command');
    await writeInstaller({ gateway: profile.gateway, client: 'codex', output });
    const text = await readFile(output, 'utf8');
    assert.equal(text.includes("DEFAULT_GATEWAY='https://litellm.example'"), true);
    assert.equal(text.includes('# BEGIN_CCGC_COMMON'), false);
    assert.equal(text.includes('# BEGIN_CODEX_JAVASCRIPT'), false);
    assert.match(text, /ccgc\/codex\/profile\.json/);
    execFileSync('/bin/bash', ['-n', output]);
    const help = execFileSync('/bin/bash', [output, 'help'], { encoding: 'utf8', env: { ...process.env, HOME: home } });
    assert.match(help, /inference goes\s+directly/);
    assert.match(help, /--chatgpt-sign-in/);
    assert.match(help, /--no-chatgpt-sign-in/);

    const mode = (args: string[]) => execFileSync('/bin/bash', [
      '-c',
      'source "$1"; main() { printf "%s" "$CHATGPT_SIGN_IN"; }; codex_main "${@:2}"',
      'test', output, ...args,
    ], { encoding: 'utf8', env: { ...process.env, HOME: home }, stdio: ['ignore', 'pipe', 'pipe'] });
    assert.equal(mode(['enroll']), 'true');
    assert.equal(mode(['enroll', '--no-chatgpt-sign-in']), 'false');
    assert.equal(mode(['configure', '--chatgpt-sign-in']), 'true');
    assert.throws(() => mode(['enroll', '--chatgpt-sign-in', '--no-chatgpt-sign-in']), /choose only one/);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('Codex setup keeps the saved authentication mode on re-enrollment and rejects ambiguous defaults', {
  skip: process.platform !== 'darwin',
}, async () => {
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-mode-'));
  try {
    const output = join(home, 'codex.command');
    await writeInstaller({ gateway: profile.gateway, client: 'codex', output });
    const directory = join(home, '.local/share/ccgc/codex');
    await mkdir(directory, { recursive: true, mode: 0o700 });
    const save = async (fields: Record<string, unknown>, fileMode = 0o600) => {
      const path = join(directory, 'profile.json');
      await writeFile(path, JSON.stringify({ defaultModel: model, ...fields }));
      await chmod(path, fileMode);
    };
    const mode = (args: string[], script = output) => execFileSync('/bin/bash', [
      '-c',
      'source "$1"; main() { printf "%s" "$CHATGPT_SIGN_IN"; }; codex_main "${@:2}"',
      'test', script, ...args,
    ], { encoding: 'utf8', env: { ...process.env, HOME: home }, stdio: ['ignore', 'pipe', 'pipe'] });

    await save({ chatGptSignIn: false });
    assert.equal(mode(['enroll']), 'false');
    assert.equal(mode(['setup']), 'false');
    assert.equal(mode(['configure']), 'false');
    assert.equal(mode(['enroll', '--chatgpt-sign-in']), 'true');
    await save({});
    assert.equal(mode(['configure']), 'true');
    await save({ chatGptSignIn: 'yes' });
    assert.equal(mode(['enroll']), 'true');
    assert.throws(() => mode(['configure']), /invalid authentication mode in the Codex profile/);
    await save({ chatGptSignIn: false }, 0o644);
    assert.equal(mode(['enroll']), 'true');

    const text = await readFile(output, 'utf8');
    assert.equal(text.includes('DEFAULT_CHATGPT_SIGN_IN=true\n'), true);
    const variant = async (value: string) => {
      const path = join(home, `default-${value}.command`);
      await writeFile(path, text.replace('DEFAULT_CHATGPT_SIGN_IN=true\n', `DEFAULT_CHATGPT_SIGN_IN=${value}\n`));
      return path;
    };
    await save({});
    assert.equal(mode(['configure'], await variant('false')), 'false');
    const numericDefault = await variant('1');
    assert.throws(() => mode(['enroll'], numericDefault), /invalid built-in Codex authentication mode/);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('bound credential helpers reject stale gateway configuration before accessing Keychain', {
  skip: process.platform !== 'darwin',
}, async () => {
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-binding-'));
  try {
    const directory = join(home, '.local/share/ccgc/codex');
    await mkdir(directory, { recursive: true, mode: 0o700 });
    await writeFile(join(directory, 'profile.json'), JSON.stringify(profile), { mode: 0o600 });
    const output = join(home, 'setup.command');
    await writeInstaller({ gateway: profile.gateway, client: 'codex', output });
    assert.throws(() => execFileSync('/bin/bash', [
      output, 'token-for', 'https://previous.example', profile.liteLLMUserId,
    ], { env: { ...process.env, HOME: home }, stdio: ['ignore', 'pipe', 'pipe'] }), /different gateway or employee/);
    assert.throws(() => execFileSync('/bin/bash', [
      output, 'mcp-headers', 'https://previous.example', profile.liteLLMUserId, profile.githubLogin,
    ], { env: { ...process.env, HOME: home }, stdio: ['ignore', 'pipe', 'pipe'] }), /different gateway or employee/);
    assert.throws(() => execFileSync('/bin/bash', [
      output, 'mcp-headers', profile.gateway, '22345678-1234-4234-8234-123456789012', profile.githubLogin,
    ], { env: { ...process.env, HOME: home }, stdio: ['ignore', 'pipe', 'pipe'] }), /different gateway or employee/);
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('token-for keeps one validated profile when reenrollment swaps gateway, employee, or key', {
  skip: process.platform !== 'darwin',
}, async () => {
  const home = await mkdtemp(join(tmpdir(), 'ccgc-codex-token-snapshot-'));
  try {
    const directory = join(home, '.local/share/ccgc/codex');
    const temporary = join(home, 'temporary');
    await mkdir(directory, { recursive: true, mode: 0o700 });
    await mkdir(temporary, { mode: 0o700 });
    const profilePath = join(directory, 'profile.json');
    const replacementPath = join(home, 'replacement.json');
    const output = join(home, 'setup.command');
    await writeInstaller({ gateway: profile.gateway, client: 'codex', output });
    const originalKey = 'sk-synthetic-original-codex-key';
    const replacementKey = 'sk-synthetic-replacement-codex-key';
    const keyId = (gateway: string, user: string, key: string) =>
      createHash('sha256').update(`enterprise-verified-key\n${gateway}\n${user}\n${key}`).digest('hex');
    const original = {
      ...profile, authMethod: 'litellmKey', inferenceAuthentication: 'directKey',
      keychainId: keyId(profile.gateway, profile.liteLLMUserId, originalKey),
    };
    const shell = `
      source "$1"
      json_value() {
        local value
        value="$(/usr/bin/plutil -extract "$2" raw -o - "$1")" || fail 'synthetic JSON read failed'
        if [ "$2" = liteLLMUserId ] && [ ! -f "$HOME/swapped" ]; then
          /bin/mv "$HOME/replacement.json" "$HOME/.local/share/ccgc/codex/profile.json"
          /usr/bin/touch "$HOME/swapped"
        fi
        printf '%s' "$value"
      }
      keychain_get() {
        case "$1" in
          "ccgc.remote.$ORIGINAL_ID") printf '%s' "$ORIGINAL_KEY" ;;
          "ccgc.remote.$REPLACEMENT_ID") printf '%s' "$REPLACEMENT_KEY" ;;
          *) fail 'unexpected synthetic Keychain lookup' ;;
        esac
      }
      codex_main token-for "$2" "$3"
    `;
    for (const change of [
      { gateway: 'https://other.example' },
      { liteLLMUserId: '22345678-1234-4234-8234-123456789012' },
      {},
    ]) {
      const replacement = { ...original, ...change };
      replacement.keychainId = keyId(replacement.gateway, replacement.liteLLMUserId, replacementKey);
      await writeFile(profilePath, JSON.stringify(original), { mode: 0o600 });
      await writeFile(replacementPath, JSON.stringify(replacement), { mode: 0o600 });
      await rm(join(home, 'swapped'), { force: true });
      const invoke = (gateway: string, user: string) => execFileSync('/bin/bash', ['-c', shell, 'test', output, gateway, user], {
        encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
        env: {
          ...process.env, HOME: home, TMPDIR: temporary,
          ORIGINAL_ID: original.keychainId, REPLACEMENT_ID: replacement.keychainId,
          ORIGINAL_KEY: originalKey, REPLACEMENT_KEY: replacementKey,
        },
      });
      assert.equal(invoke(profile.gateway, profile.liteLLMUserId).trim(), originalKey);
      assert.deepEqual(JSON.parse(await readFile(profilePath, 'utf8')), replacement);
      if (Object.keys(change).length) {
        assert.throws(() => invoke(profile.gateway, profile.liteLLMUserId), /different gateway or employee/);
      }
      assert.equal(invoke(replacement.gateway, replacement.liteLLMUserId).trim(), replacementKey);
      assert.deepEqual(await readdir(temporary), []);
    }
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});

test('real Codex atomically merges TOML, preserves unrelated settings, and leaves Claude untouched', {
  skip: !process.env.CCGC_TEST_CODEX,
}, async () => {
  const home = await realpath(await mkdtemp(join(tmpdir(), 'ccgc-codex-config-')));
  const selected = { ...profile, codexPath: process.env.CCGC_TEST_CODEX! };
  const destination = join(home, '.local/share/ccgc/codex/profile.json');
  try {
    await mkdir(join(home, '.codex'), { mode: 0o700 });
    await mkdir(join(home, '.claude'), { mode: 0o700 });
    const previous = 'personality = "pragmatic"\nmodel_context_window = 900000\n[mcp_servers.other]\ncommand = "/bin/echo"\nargs = ["unrelated"]\n';
    await writeFile(join(home, '.codex/config.toml'), previous, { mode: 0o600 });
    await writeFile(join(home, '.claude/settings.json'), '{"sentinel":"unchanged"}', { mode: 0o600 });
    const installed = await installCodex(selected, routes, destination, home);
    assert.equal(await readFile(installed.backup!, 'utf8'), previous);
    assert.equal(await readFile(join(home, '.claude/settings.json'), 'utf8'), '{"sentinel":"unchanged"}');
    const config = await withCodexConfig(selected.codexPath, home, async call => (await call('config/read', { includeLayers: true })).config);
    assert.equal(config.personality, 'pragmatic');
    assert.equal(config.mcp_servers.other.command, '/bin/echo');
    assert.equal(config.model, model);
    assert.equal(config.model_provider, 'ccgc');
    assert.equal(config.model_providers.ccgc.base_url, `${profile.gateway}/v1`);
    assert.equal(dirname(config.model_catalog_json), dirname(destination));
    assert.equal(JSON.parse(await readFile(config.model_catalog_json, 'utf8')).models[0].context_window, 200_000);

    await installCodex({ ...selected, chatGptSignIn: true }, routes, destination, home);
    const chatGptConfig = await withCodexConfig(selected.codexPath, home, async call => (await call('config/read', { includeLayers: true })).config);
    assert.equal(chatGptConfig.model_providers.ccgc.requires_openai_auth, true);
    assert.equal(chatGptConfig.model_providers.ccgc.auth ?? null, null);
    assert.deepEqual(chatGptConfig.model_providers.ccgc.gateway_oauth.delivery, {
      kind: 'header', name: 'x-litellm-api-key', scheme: 'Bearer',
    });

    await installCodex(selected, routes, destination, home);
    const gatewayOnlyConfig = await withCodexConfig(selected.codexPath, home, async call => (await call('config/read', { includeLayers: true })).config);
    assert.equal(gatewayOnlyConfig.model_providers.ccgc.requires_openai_auth, false);
    assert.equal(gatewayOnlyConfig.model_providers.ccgc.gateway_oauth ?? null, null);
    assert.equal(gatewayOnlyConfig.model_providers.ccgc.auth.command, '/bin/bash');
  } finally {
    await rm(home, { recursive: true, force: true });
  }
});
