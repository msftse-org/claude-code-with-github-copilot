import assert from 'node:assert/strict';
import { readdir, readFile } from 'node:fs/promises';
import { join } from 'node:path';
import test from 'node:test';
import { parseOptions } from '../scripts/deploy.mjs';

// Bicep and Terraform must deploy the same solution: same Azure resources at the same
// API versions, same defaults, same outputs, and settings only from infra/solution.json.
const infra = join(import.meta.dirname, '..', 'infra');
const terraformDirectory = join(infra, 'terraform');

async function bicepSource() {
  return (await Promise.all(['main.bicep', join('modules', 'litellm.bicep')]
    .map(file => readFile(join(infra, file), 'utf8')))).join('\n');
}

async function terraformSource() {
  const files = (await readdir(terraformDirectory)).filter(file => file.endsWith('.tf')).sort();
  return (await Promise.all(files.map(file => readFile(join(terraformDirectory, file), 'utf8')))).join('\n');
}

function block(source: string, header: string) {
  const start = source.indexOf(`${header} {`);
  assert.notEqual(start, -1, `${header} is missing`);
  return source.slice(start, source.indexOf('\n}\n', start));
}

test('Bicep and Terraform deploy the same Azure resource types at the same API versions', async () => {
  const bicep = [...(await bicepSource()).matchAll(/^resource \w+ '([^']+)' =/gm)].map(match => match[1]).sort();
  const terraform = await terraformSource();
  const resources = [...terraform.matchAll(/^resource "(\w+)" "\w+" \{/gm)];
  assert.ok(resources.every(match => match[1] === 'azapi_resource'), 'Terraform must use only azapi_resource, like Bicep uses ARM');
  const types = resources.map(match => block(terraform, match[0].slice(0, -2)).match(/^\s+type\s+= "([^"]+)"/m)?.[1]).sort();
  assert.ok(bicep.length > 20);
  assert.deepEqual(types, bicep);
});

test('Bicep, Terraform, and deploy.mjs share defaults, outputs, and solution settings', async () => {
  const main = await readFile(join(infra, 'main.bicep'), 'utf8');
  const variables = await readFile(join(terraformDirectory, 'variables.tf'), 'utf8');
  const bicepDefault = (name: string) => main.match(new RegExp(`^param ${name} string = '([^']*)'`, 'm'))?.[1];
  const terraformDefault = (name: string) => block(variables, `variable "${name}"`).match(/^\s+default\s+= "([^"]*)"/m)?.[1];
  const options = parseOptions(['--subscription', '00000000-0000-4000-8000-000000000001']);
  assert.ok(!('help' in options));
  const defaults = { prefix: options.prefix, location: options.location, nameSeed: options.nameSeed };
  assert.deepEqual({ prefix: bicepDefault('prefix'), location: bicepDefault('location'), nameSeed: bicepDefault('nameSeed') }, defaults);
  assert.deepEqual({
    prefix: terraformDefault('prefix'),
    location: terraformDefault('location'),
    nameSeed: terraformDefault('name_seed'),
  }, defaults);

  const bicepOutputs = [...main.matchAll(/^output (\w+) /gm)]
    .map(match => match[1]!.replace(/[A-Z]/g, letter => `_${letter.toLowerCase()}`)).sort();
  const terraformOutputs = [...(await readFile(join(terraformDirectory, 'outputs.tf'), 'utf8')).matchAll(/^output "(\w+)"/gm)]
    .map(match => match[1]).sort();
  assert.deepEqual(terraformOutputs, bicepOutputs);

  const settings = JSON.parse(await readFile(join(infra, 'solution.json'), 'utf8'));
  assert.match(settings.litellm.image, /^ghcr\.io\/berriai\/litellm:v[\d.]+@sha256:[0-9a-f]{64}$/);
  for (const source of [await bicepSource(), await terraformSource()]) assert.equal(source.includes('ghcr.io/'), false);
});

test('Bicep and Terraform mount every LiteLLM config file at the same path', async () => {
  const files = (await readdir(join(infra, 'litellm'))).sort();
  assert.deepEqual(files, ['ccgc_anthropic_routing.py', 'config.yaml']);
  const bicep = await bicepSource();
  const terraform = await terraformSource();
  for (const file of files) {
    assert.ok(bicep.includes(`loadTextContent('../litellm/${file}')`), `Bicep does not load ${file}`);
    assert.ok(terraform.includes(`file("\${path.module}/../litellm/${file}")`), `Terraform does not load ${file}`);
    assert.ok(bicep.includes(`path: '${file}'`), `Bicep does not mount ${file}`);
    assert.ok(terraform.includes(`path      = "${file}"`), `Terraform does not mount ${file}`);
  }
  assert.match(bicep, /^var litellmConfigDir = '\/var\/run\/ccgc\/litellm'$/m);
  assert.match(terraform, /^\s+litellm_config_dir\s+= "\/var\/run\/ccgc\/litellm"$/m);
});

test('The local Docker kit runs the solution image with the same LiteLLM environment and mounts', async () => {
  const settings = JSON.parse(await readFile(join(infra, 'solution.json'), 'utf8'));
  const compose = await readFile(join(infra, '..', 'deploy', 'local', 'compose.yaml'), 'utf8');
  assert.ok(compose.includes(`    image: ${settings.litellm.image}\n`), 'deploy/local/compose.yaml must pin infra/solution.json litellm.image');
  for (const line of [
    'STORE_MODEL_IN_DB: "True"',
    'GITHUB_COPILOT_TOKEN_DIR: /var/run/ccgc/github-copilot',
    'CONFIG_FILE_PATH: /var/run/ccgc/litellm/config.yaml',
    '- ./litellm:/var/run/ccgc/litellm:ro',
    '- ./github-copilot:/var/run/ccgc/github-copilot:ro',
    '- "127.0.0.1:4443:4000"',
  ]) assert.ok(compose.includes(line), `deploy/local/compose.yaml is missing ${line}`);
});
