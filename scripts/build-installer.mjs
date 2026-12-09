import { execFile } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { chmod, mkdir, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseArgs, promisify } from 'node:util';
import { DEFAULT_CODEX_MODEL, isCodexModel, litellmOrigin } from './litellm-bootstrap.mjs';

const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const EMPLOYEE_SCRIPT = join(REPO_ROOT, 'scripts', 'ccgc-enterprise-macos.sh');
const ADMIN_ENVIRONMENT = 'ccgc-admin';
const PLACEHOLDER = /^DEFAULT_GATEWAY=''$/gm;
const execFileAsync = promisify(execFile);

export const DEFAULT_INSTALLER = join(REPO_ROOT, 'dist', 'ccgc-enterprise-setup.command');
export const DEFAULT_CODEX_INSTALLER = join(REPO_ROOT, 'dist', 'ccgc-codex-setup.command');

export const USAGE = `Usage: npm run installer -- [--gateway <https-origin>] [--github-repo <owner/repo>] [--output <path>]

Builds the employee setup file: scripts/ccgc-enterprise-macos.sh with this
deployment's LiteLLM URL built in, so employees run it without arguments.
Without --gateway, reads LITELLM_URL from the ccgc-admin GitHub environment
that deploy.mjs configures. Prints the file's SHA-256 for verification.
Rebuild it after updating the repository so employees get the current script.

Options:
  --client <name>        claude-code (default) or codex; Codex requires Node.js 24
  --model <id>           Codex default model (default: ${DEFAULT_CODEX_MODEL})
  --gateway <url>        LiteLLM HTTPS origin (default: the ccgc-admin LITELLM_URL variable)
  --github-repo <o/r>    Repository with the ccgc-admin environment (default: this checkout's repository)
  --output <path>        File to write (default: dist/ccgc-enterprise-setup.command)
`;

function fail(message) {
  throw new Error(message);
}

async function runCommand(command, args) {
  const { stdout } = await execFileAsync(command, args, { encoding: 'utf8' });
  return stdout.trim();
}

// The URL is written into shell code, so accept only what the employee script's validate_gateway accepts.
export function installerGateway(value) {
  const origin = litellmOrigin(value);
  if (!/^https:\/\/[A-Za-z0-9.-]+(?::[0-9]+)?$/.test(origin)) {
    fail('The LiteLLM URL must be an HTTPS origin with a DNS host name.');
  }
  return origin;
}

export function stampGateway(scriptText, gateway) {
  const origin = installerGateway(gateway);
  const text = scriptText.replace(/\r\n/g, '\n');
  if ((text.match(PLACEHOLDER) ?? []).length !== 1) {
    fail('The employee script must contain exactly one empty DEFAULT_GATEWAY line.');
  }
  return text.replace(PLACEHOLDER, () => `DEFAULT_GATEWAY='${origin}'`);
}

export async function readDeployedGateway(githubRepo, run = runCommand) {
  const repo = githubRepo ?? await run('gh', ['repo', 'view', '--json', 'nameWithOwner', '--jq', '.nameWithOwner']);
  let value;
  try {
    value = await run('gh', ['variable', 'get', 'LITELLM_URL', '--env', ADMIN_ENVIRONMENT, '--repo', repo]);
  } catch (error) {
    fail(`Could not read LITELLM_URL from the ${ADMIN_ENVIRONMENT} environment of ${repo}; pass --gateway. `
      + `${error instanceof Error ? error.message.trim() : String(error)}`);
  }
  return installerGateway(value);
}

export async function writeInstaller({ gateway, output, script = EMPLOYEE_SCRIPT, client = 'claude-code', model = DEFAULT_CODEX_MODEL }) {
  if (client !== 'claude-code' && client !== 'codex') fail('Client must be claude-code or codex.');
  if (!isCodexModel(model)) fail('Codex requires an explicit gpt- model ID.');
  const origin = installerGateway(gateway);
  let source = await readFile(script, 'utf8');
  if (client === 'codex') {
    const [shell, javascript] = await Promise.all([
      readFile(join(REPO_ROOT, 'scripts', 'ccgc-codex-macos.sh'), 'utf8'),
      readFile(join(REPO_ROOT, 'scripts', 'codex-client.mjs'), 'utf8'),
    ]);
    const guard = 'if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi';
    if (!source.includes(guard) || javascript.includes('\nCCGC_CODEX_JAVASCRIPT\n')) {
      fail('Cannot safely bundle the Codex setup helpers.');
    }
    source = shell
      .replace(/# BEGIN_CCGC_COMMON\n[\s\S]*?# END_CCGC_COMMON/, () => source.replace(guard, ''))
      .replace(/# BEGIN_CODEX_JAVASCRIPT\n[\s\S]*?# END_CODEX_JAVASCRIPT/,
        () => `codex_node_source() {\n  cat <<'CCGC_CODEX_JAVASCRIPT'\n${javascript}\nCCGC_CODEX_JAVASCRIPT\n}`)
      .replace("DEFAULT_CODEX_MODEL='gpt-6.1-sol'", () => `DEFAULT_CODEX_MODEL='${model}'`);
  }
  const text = stampGateway(source, origin);
  const path = resolve(output ?? (client === 'codex' ? DEFAULT_CODEX_INSTALLER : DEFAULT_INSTALLER));
  await mkdir(dirname(path), { recursive: true });
  const temporary = `${path}.${randomBytes(6).toString('hex')}.tmp`;
  try {
    await writeFile(temporary, text, { flag: 'wx', mode: 0o700 });
    await chmod(temporary, 0o700);
    await rename(temporary, path);
  } finally {
    await rm(temporary, { force: true });
  }
  return { path, gateway: origin, sha256: createHash('sha256').update(text).digest('hex') };
}

export async function buildInstaller(options, { run = runCommand } = {}) {
  const gateway = options.gateway ?? await readDeployedGateway(options.githubRepo, run);
  return writeInstaller({ gateway, output: options.output, client: options.client, model: options.model });
}

export function describeInstaller(installer) {
  return [
    `Employee setup file for ${installer.gateway}:`,
    `  ${installer.path}`,
    `  SHA-256 ${installer.sha256}`,
    'Send it with the employee\'s personal key. The employee saves it in Downloads and runs:',
    `  bash "$HOME/Downloads/${basename(installer.path)}"`,
  ].join('\n');
}

export function parseOptions(argv) {
  const { values } = parseArgs({
    args: argv,
    strict: true,
    allowPositionals: false,
    options: {
      gateway: { type: 'string' },
      client: { type: 'string', default: 'claude-code' },
      model: { type: 'string' },
      'github-repo': { type: 'string' },
      output: { type: 'string' },
      help: { type: 'boolean', default: false },
    },
  });
  if (values.help) return { help: true };
  if (!['claude-code', 'codex'].includes(values.client)) fail('--client must be claude-code or codex.');
  if (values.model !== undefined && (values.client !== 'codex' || !isCodexModel(values.model))) {
    fail('--model is only supported for Codex and requires a gpt- model ID.');
  }
  const githubRepo = values['github-repo'];
  if (githubRepo !== undefined && !/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(githubRepo)) {
    fail('--github-repo must be owner/repository.');
  }
  return {
    gateway: values.gateway === undefined ? undefined : installerGateway(values.gateway),
    githubRepo,
    client: values.client,
    model: values.model,
    output: resolve(values.output ?? (values.client === 'codex' ? DEFAULT_CODEX_INSTALLER : DEFAULT_INSTALLER)),
  };
}

async function main() {
  const options = parseOptions(process.argv.slice(2));
  if ('help' in options) {
    process.stdout.write(USAGE);
    return;
  }
  process.stdout.write(`${describeInstaller(await buildInstaller(options))}\n`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  main().catch(error => {
    console.error(`ERROR: ${error instanceof Error ? error.message : String(error)}`);
    process.exitCode = 1;
  });
}
