# Codex with each employee's GitHub Copilot connection

Codex CLI and the desktop app can run alongside Claude Code through the
existing Azure LiteLLM gateway. This capability is opt-in. It adds no Azure
resources, API Management, custom gateway authentication, or local inference
gateway.

| Client | Protocol | Models | Personal key purpose | Local configuration |
|---|---|---|---|---|
| Claude Code CLI/Desktop | Anthropic Messages | Existing approved Claude catalog | `claude-code` | Existing Claude files, unchanged |
| Codex CLI/Desktop | Native OpenAI Responses | Explicitly provisioned Copilot GPT models | `codex` | `~/.codex/config.toml` |

Both keys belong to the same LiteLLM employee user, which owns its own
`github-copilot-user` connection. Enrolling or renewing either client retains
the employee's previous model grants. Each application key remains limited to
that application's models. A Codex key cannot select the Claude catalog.
Adding a route does not grant a Copilot seat or override GitHub organization
model policy.

Onboarding is intentionally split by client: Claude uses
`scripts/ccgc-enterprise-macos.sh` and
`dist/ccgc-enterprise-setup.command`; Codex uses
`scripts/ccgc-codex-macos.sh` plus `scripts/codex-client.mjs` and
`dist/ccgc-codex-setup.command`. The Codex build embeds the shared enrollment
library into its own standalone artifact; it does not replace or reconfigure the
Claude script, key, profile, or setup file.

## Architecture

This is the same gateway and employee identity shown in the
[README's combined diagram](../README.md#architecture), scoped to the Codex
path only.

```mermaid
flowchart LR
  subgraph Mac["Employee Mac"]
    CX["Codex CLI / Desktop"]
    CFG["~/.codex/config.toml<br/>+ Keychain: codex key"]
    CX -- "command-backed auth" --> CFG
  end
  IT["Enterprise IT<br/>npm run access -- enroll --client codex"]
  subgraph GH["GitHub"]
    COP["GitHub Copilot API"]
  end
  subgraph AZ["Azure"]
    LL["LiteLLM<br/>Azure Container Apps"]
    PG[("PostgreSQL<br/>private, zone-redundant HA")]
    KV["Key Vault<br/>private endpoint"]
    NAT["NAT gateway<br/>static egress IP"]
  end
  IT -- "master key: create/reuse user + codex key" --> LL
  CX -- "HTTPS /v1/responses, Bearer codex key" --> LL
  LL -- "users, keys, encrypted GitHub tokens" --> PG
  LL -. "master key, salt key, DB URL" .-> KV
  LL -- "same employee's own Copilot token" --> NAT --> COP
```

The illustration below depicts the same enroll/setup/use flow described in the
diagram and table on this page.

![Illustrative diagram of Codex enrollment: Enterprise IT enrolls with --client codex, LiteLLM issues a separate Codex key reusing the employee's user, the employee runs the Codex setup script and approves GitHub device flow, then Codex CLI/Desktop sends requests through the LiteLLM gateway to GitHub Copilot's GPT models, with PostgreSQL storing users and encrypted GitHub credentials](images/codex-onboarding-concept.png)

| Step | What happens |
|---|---|
| Enroll | An administrator runs `npm run access -- enroll <login> --client codex`. This reuses the employee's existing LiteLLM user (creating it if Codex is the first client enrolled) and issues a separate 90-day key restricted to the approved GPT models and `/v1/responses`. |
| Set up | The employee runs the Codex setup file, which is `scripts/ccgc-codex-macos.sh` built with the deployment's LiteLLM URL, pastes the Codex key, and approves GitHub's device flow. The script verifies the key's model routes, stores it in Keychain, and merges `~/.codex/config.toml` without disturbing unrelated Codex settings. |
| Use | Codex sends its key to the same LiteLLM gateway over native `/v1/responses`. LiteLLM authenticates it, enforces the Codex key's own model and route restrictions, records spend under the shared employee user, and calls Copilot with that employee's own GitHub connection — the identical per-user credential Claude Code uses. |
| Revoke | `npm run access -- revoke-client <login> --client codex` deletes only the Codex key. The employee's Claude key, LiteLLM user, and Copilot connection are untouched. |

## Verification status

Pilot evidence on **2026-11-29**, using the unmodified official LiteLLM
**1.111.0** image:

The pilot has **nine explicitly approved GPT models**, not every OpenAI model.
Live management reads confirmed their native Copilot Responses routes, all nine
grants on the existing Codex key, and the shared user's preserved Claude-plus-GPT
grant union. The key-visible model list and active local catalog contain the
same nine GPT IDs; `gpt-6.1-sol` remains the default.

| Path | Evidence |
|---|---|
| Codex CLI **0.172.0**, `gpt-6.1-sol` | Live Azure/Copilot Responses, streaming, real shell execution, continuation with the tool result, and `ccgc_github` web search succeeded. |
| Codex CLI **0.172.0**, `gpt-6.2-sol`, `gpt-6.2-astra`, `gpt-6.1-terra`, `gpt-6-sol`, `gpt-6-astra`, `gpt-6-luna`, `gpt-5.6-sol`, `gpt-5.6-luna` | Live Azure/Copilot Responses: each model ran one real shell command (exit 0) and continued with its result. `ccgc_github` web search was not repeated per model. |
| `gpt-5.3-codex` | Copilot lists it as GA, but Codex **0.172.0** has no native metadata for it, so this setup refuses it rather than substituting metadata. |
| `gpt-5.4-nano` | Not a Copilot Business option in GitHub's current model documentation (limited to the VS Code extension on Copilot Pro+); also absent from Codex **0.172.0** native metadata. |
| `gpt-5.6-sol-fast` | Not mapped: Codex **0.172.0** has no native metadata for this ID, and setup refuses metadata substitution. |
| Desktop **26.1120.50957**, embedded CLI **0.171.0-alpha.13.2** | Official signed/notarized app installed. Its embedded engine passed isolated native configuration/catalog checks. **Desktop UI/tool execution remains unverified:** the computer-use service blocked app access, so manual qualification is required. |
| Claude coexistence | Existing Claude settings, installed helper/profile/desktop-gateway file, and both existing pilot Claude key allowlists were unchanged after Codex enrollment. |
| Isolation | Synthetic tests cover client-scoped keys, preservation in both enrollment orders, scoped revocation, route rejection, snapshot-bound model credentials during reenrollment, model metadata, config merge, and restricted MCP forwarding. MCP tests cover both handshake phases, failed/missing initialization, concurrent requests, cancellation, session credential binding, and rejection of a profile replaced between the launcher check and the runtime read. |
| ChatGPT workspace sign-in plus a separate gateway key (default) | Codex CLI **0.172.0**: setup's `configure` persisted `requires_openai_auth = true` with the gateway key in `x-litellm-api-key`, `doctor` passed, and a real `codex exec` shell-tool call with an existing ChatGPT sign-in succeeded. Gateway logs showed the restricted MCP handshake and both `/v1/responses` turns (HTTP 200); LiteLLM console logs for the test contained no bearer tokens. Desktop, mobile remote, Chrome, and Computer Use remain unverified. |

CLI evidence is not Desktop evidence. Native web search, cloud tasks,
WebSockets, remote compaction, and other Codex features are not qualified by
the basic tool workflow. No model/provider fallback is configured by this
integration.

Gateway request records observed on **2026-11-30** identified **10 successful**
Responses calls from **Codex Desktop 0.171.0-alpha.13.2**
(app **26.1120.50957**) through `github_copilot/gpt-6.1-sol`. This confirms
Desktop model traffic, not Desktop tool execution or other app features.
The individual request records contained empty `messages`, `response`, and
`proxy_server_request` objects; prompt storage was disabled. No prompt content
was displayed and no logging policy was changed.

OpenAI's [gateway sign-in guide](https://learn.chatgpt.com/docs/enterprise/connect-to-a-gateway#enable-chatgpt-sign-in-recommended)
documents keeping ChatGPT workspace sign-in while sending the gateway key in a
separate header; the CLI probe confirms that configuration works for this
pilot's Copilot route, and setup uses it by default. In both modes Codex sends
model requests only to the gateway; the mode changes authentication, not
routing. Setup sets `requires_openai_auth = true` and uses Codex's
`gateway_oauth.credential_export` helper to retrieve the employee's key from
Keychain for the separate `x-litellm-api-key` header. The key is not written to
TOML or placed in command arguments. Sign in to the managed ChatGPT workspace
when Codex prompts.

Both authentication modes use `token-for`, which validates the configured
gateway and employee against one private profile snapshot and uses that same
snapshot for Keychain selection. Reenrollment cannot change the identity
mid-read; a later invocation can pick up a renewed key for the same identity.
The MCP bridge (`mcp-for`) is bound the same way: the launcher checks the
configured gateway and employee, and the Node runtime repeats that check against
the profile it actually reads before obtaining any credential or forwarding a
request. A profile replaced by reenrollment in between is rejected; start a new
session after `configure`. The bridge waits for successful `initialize` and
`notifications/initialized` forwarding before dispatching tool requests
concurrently. Failed or missing handshake phases block tool requests.

Developers without a ChatGPT workspace account authenticate with the gateway
key only:

```bash
bash "$HOME/Downloads/ccgc-codex-setup.command" --no-chatgpt-sign-in
```

For an existing enrollment, use
`bash "$HOME/.local/share/ccgc/codex/ccgc-codex-macos.sh" configure --no-chatgpt-sign-in`;
`--chatgpt-sign-in` switches back. Without either flag, rerunning setup
(including key renewal) and `configure` keep the saved choice. A profile with
no saved choice (enrolled before this option) adopts the default at its next
setup or `configure`. Desktop tool and feature qualification remains unverified. Its
[compatibility guide](https://learn.chatgpt.com/docs/enterprise/gateway-compatibility#data-and-tool-boundaries)
also distinguishes model traffic from browser, app, and other feature paths.
The [remote connections guide](https://learn.chatgpt.com/docs/remote-connections)
says mobile remote access uses the signed-in desktop host and can use that
host's Computer Use and browser setup; workspace administrators may need to
enable Remote Control. We have **not** qualified those desktop/mobile features
with this Copilot gateway. Qualify each needed feature on the actual desktop
app and workspace before promising it. When the gateway uses Copilot upstream
credentials, it must authenticate the LiteLLM key and must not forward the
ChatGPT bearer as the Copilot credential.

GitHub lists GPT-6.2 Astra and GPT-6.2 Sol as GA. Access on Copilot Business is
still subject to the organization's model-access policy and user entitlement;
the [supported models page](https://docs.github.com/en/copilot/reference/ai-models/supported-models)
states availability depends on plan and product surface. It also lists
GPT-5.3-Codex as GA, but this Codex version cannot use it without native
metadata. GPT-5.4 nano is limited to VS Code on Copilot Pro+, not Business.
The nine models above are the ones enabled and live-tested for this pilot, not
a guarantee that every Copilot Business seat or organization receives the
same set.

**LiteLLM 1.113.5 re-verification (2026-12-15).** The pilot gateway was
upgraded to the digest-pinned official image **1.113.5**; its `cosign`
signature was verified against the upstream release workflow identity.
Re-established on that version: readiness with the database connected; the
Codex helper's `doctor` (configuration and catalog check, one live Copilot
Responses request on `gpt-6.1-sol`, and the restricted `ccgc_github` web
search); the nine-model Codex key list; one live `claude-haiku-4.5` request
with the Claude key; and HTTP 403 when either client's key requests the other
client's models. **Not repeated:** the per-model shell runs for the other eight
GPT models, the ChatGPT-sign-in `codex exec` run, and every Desktop check.
Those results above remain **1.111.0** evidence.

**LiteLLM 1.113.6 re-verification (2026-12-17).** The pilot gateway was
upgraded to the digest-pinned official image **1.113.6**; its `cosign`
signature was verified against the upstream release workflow identity.
Re-established on that version: readiness with the database connected
(`{"status":"healthy","db":"connected"}`); the Codex helper's `doctor`
(Codex CLI 0.172.0, configuration and catalog check, one live Copilot
Responses request, and the restricted `ccgc_github` web search), reporting
"Codex configuration, Copilot Responses, and restricted GitHub MCP are
healthy"; and the Claude helper's `doctor` (Claude Code 2.1.352, Claude
Desktop 19.28495.1), reporting local settings, Keychain, binding, model
discovery, output limit, and live inference all healthy on the default
`claude-sonnet-5.5` model. **Not repeated:** the nine-model Codex key list,
the per-model shell runs for the other eight GPT models, the ChatGPT-sign-in
`codex exec` run, HTTP 403 cross-client model checks, and every Desktop UI
check (gateway/helper file verification only, not interactive use). Those
results above remain **1.113.5**-or-earlier evidence.

## Administrator: enable Codex

For a new deployment, append `--codex-models gpt-6.1-sol` to the normal
`npm run deploy -- ...` command. Omitting the option provisions only the
existing Claude catalog. Infrastructure deployment still needs the normal
approval and `--confirm-deploy`.

For an existing gateway, register the single native Responses route through
the management API without a Terraform/Bicep redeploy. Run from the trusted
repository with Node.js 24 and an explicit gateway. The environment variables
below contain only an origin and a private filename, never the master key:

```bash
export LITELLM_URL='https://YOUR-GATEWAY'
export CCGC_SECRETS_FILE="$HOME/.config/ccgc/SUBSCRIPTION/ccgc-pilot.json"
node --input-type=module <<'JS'
import { readMasterKey } from './scripts/employee-access.mjs';
import { bootstrapLiteLLM } from './scripts/litellm-bootstrap.mjs';
const result = await bootstrapLiteLLM({
  litellmUrl: process.env.LITELLM_URL,
  masterKey: await readMasterKey(process.env.CCGC_SECRETS_FILE),
  models: ['claude-sonnet-5.5'],
  codexModels: ['gpt-6.1-sol'],
});
console.log(`Created routes: ${result.createdModels.join(', ')}`);
JS
```

The expected mapping is:

```json
{
  "model_name": "gpt-6.1-sol",
  "litellm_params": {
    "model": "github_copilot/gpt-6.1-sol",
    "litellm_credential_name": "github-copilot-user"
  },
  "model_info": { "mode": "responses" }
}
```

The named credential must use `github_copilot_auth_type: per_user_oauth`.
Do not route Codex through a Messages/Chat-to-Responses bridge: native
Responses avoids the credential propagation defect tracked in
[LiteLLM #45883](https://github.com/BerriAI/litellm/issues/45883).
Setup rejects conflicting provider/credential bindings or a non-Responses
route. Discovery can lag across gateway replicas; allow propagation before
enrollment.

Issue a **new, separate Codex key**, not the employee's Claude key:

```bash
npm run access -- enroll EMPLOYEE --client codex --gateway "$LITELLM_URL"
```

The command writes `ccgc-codex-setup.command` locally. Send the key and
installer privately through the normal approved channel; employee enrollment
does not run through GitHub Actions.

To build the installer separately:

```bash
npm run installer -- --client codex --model gpt-6.1-sol --gateway "$LITELLM_URL"
```

Other explicitly provisioned GPT models can be selected with `--model` when
building or issuing access. The chosen default must be in the key's model
allowlist and recognized by the installed Codex catalog. There is no alias or
metadata substitution for an unknown model.

To add models later, pass the full list in `codexModels` (existing routes are
skipped). A new Codex key receives every GPT route then advertised. An
existing Codex key keeps its original allowlist: reenroll with
`--client codex`, or (as done in the pilot) add the models to the user's grant
union with `/user/update` and to that Codex key with `/key/update`. Then the
employee runs `configure`, which rebuilds the local catalog from the key's
allowlist. Claude keys are not changed by either path.

## Employee: set up CLI and desktop

1. Install an official Codex CLI with native metadata for the chosen model
   (**0.172.0** was qualified for GPT 6.1 Sol), Node.js **24**, and optionally
   the official desktop app. Verify corporate software approval requirements.
2. Verify the installer's SHA-256 against the value sent by IT.
3. Run `bash "$HOME/Downloads/ccgc-codex-setup.command"` and paste the dedicated
   Codex key at the hidden prompt. By default Codex keeps ChatGPT workspace
   sign-in, and the gateway key travels in a separate Keychain-backed header;
   model requests still go to the gateway. Without a ChatGPT workspace account,
   add `--no-chatgpt-sign-in`. Setup prints the applied mode and remembers it.

Setup reuses a matching GitHub Copilot connection and GitHub CLI login. If
absent, it requests the employee's own authorization. It verifies the key's
purpose, explicit GPT allowlist, user/connection identity, native route,
bounded inference, and restricted GitHub MCP server before activating local
configuration.

Both Codex surfaces use the same `~/.codex/config.toml`; do not select a custom
`CODEX_HOME`. The desktop release used in the pilot is named **ChatGPT** but
has bundle ID `com.openai.codex`. Start a **new Codex conversation**, not a
ChatGPT cloud chat, and check that `gpt-6.1-sol` is selected.
Reopen the desktop app after configuration changes. Do not restart Claude.

Setup uses Codex's own `config/read` and version-checked `config/batchWrite`
API, not a handwritten TOML parser. It keeps unrelated settings and other
providers/MCP servers, backs up existing TOML privately, selects provider
`ccgc`, and configures:

- An HTTPS `/v1` provider using `wire_api = "responses"` and HTTP/SSE, with
  command-backed Keychain authentication. Helper calls are bound to the
  enrolled gateway and employee ID, so stale configuration cannot obtain a
  credential for a different gateway.
- A local catalog containing only approved, exact native model entries.
  Context limits never exceed either Codex's native metadata or the minimum
  `max_input_tokens` advertised by the corresponding Copilot routes.
  Manual context/compaction-limit overrides are cleared so the catalog governs.
- Required `ccgc_github` MCP with only `github-web_search`; native Codex web
  search is disabled.

The key and GitHub token are not written to TOML, passed as command arguments,
or injected into model tool environments. The private helpers/profile and
catalog live under `~/.local/share/ccgc/codex/`; the key lives in Keychain.
Claude files remain under their existing paths.

### The stdio helper is not a local inference gateway

Codex reads its model credential directly from Keychain and sends inference
directly to Azure. The Node.js stdio helper exists only because Codex's model
auth command does not supply dynamic headers to remote MCP. It forwards the
restricted MCP protocol to the enrolled Azure `/github/mcp` endpoint with the
employee's Keychain key and GitHub CLI token. It opens no local listening port
and cannot forward model requests or arbitrary GitHub tools.

## Operate, renew, and revoke

```bash
bash "$HOME/.local/share/ccgc/codex/ccgc-codex-macos.sh" models
bash "$HOME/.local/share/ccgc/codex/ccgc-codex-macos.sh" configure
bash "$HOME/.local/share/ccgc/codex/ccgc-codex-macos.sh" configure --chatgpt-sign-in
bash "$HOME/.local/share/ccgc/codex/ccgc-codex-macos.sh" configure --no-chatgpt-sign-in
bash "$HOME/.local/share/ccgc/codex/ccgc-codex-macos.sh" doctor
```

`doctor` makes a bounded live request and can consume Copilot allowance.
It does not prove interactive Desktop tool compatibility. `configure`
refreshes model metadata and merges configuration without issuing another key.
LiteLLM refreshes its model cost map from a remote document when it starts
unless `LITELLM_LOCAL_MODEL_COST_MAP=True`, so restarting or upgrading the
gateway can change the context limits it advertises even with a digest-pinned
image. `doctor` then fails closed with
`Codex model metadata changed; run configure.`; run `configure` to rebuild the
catalog.
For credential expiry, IT reenrolls with `--client codex`; rerun the installer
with the new key. Renewal keeps the saved authentication mode unless
`--chatgpt-sign-in` or `--no-chatgpt-sign-in` is passed. To select a non-default
official CLI executable during setup, set `CCGC_CODEX_BIN` to its absolute path.

Automated approved setup can use `enroll --key-stdin --confirm-config`.
Pipe the key through stdin; never put it in an argument or environment
variable. `--confirm-config` explicitly approves the existing-config merge.
The original Claude installer remains standalone without Node.js.

```bash
# Revoke only Codex. Claude and the shared Copilot connection remain.
npm run access -- revoke-client EMPLOYEE --client codex --gateway "$LITELLM_URL"

# Whole-employee offboarding: BOTH clients, all keys, and Copilot connection.
npm run access -- revoke EMPLOYEE --gateway "$LITELLM_URL"
```

For manual desktop qualification, use an empty folder and ask Codex to run
`printf CCGC_CODEX_DESKTOP_OK`, then use `ccgc_github` web search for official
Codex gateway documentation. Confirm actual successful tool results, not
merely a model label or a text response.

## Development checks

`npm test` is synthetic by default. To include native TOML/catalog tests with
an installed official CLI, without network inference:

```bash
CCGC_TEST_CODEX=/absolute/path/to/official/codex node --test test/codex-client.test.ts
npm run check
npm test
```

Live qualification is separate and requires explicit authorization. Official
references: [gateway setup](https://learn.chatgpt.com/docs/enterprise/connect-to-a-gateway),
[gateway compatibility](https://learn.chatgpt.com/docs/enterprise/gateway-compatibility),
and [LiteLLM Copilot](https://docs.litellm.ai/docs/providers/github_copilot).
