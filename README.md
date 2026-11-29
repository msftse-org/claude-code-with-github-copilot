# Claude Code with GitHub Copilot

Run the official, unmodified Claude Code CLI (and Claude Desktop's Gateway
mode) with Claude models supplied by **each employee's own GitHub Copilot
seat**, through one central [LiteLLM](https://github.com/BerriAI/litellm)
gateway on Azure.

- Claude Code talks directly to LiteLLM with a **personal 90-day LiteLLM
  virtual key**. There is no broker, API Management, or custom authentication.
- LiteLLM's native **per-user GitHub Copilot OAuth** credential
  (`github-copilot-user`) resolves every request to the key owner's own GitHub
  connection, so one employee's key can never use another employee's Copilot
  plan.
- Enterprise IT issues and revokes keys from a protected **GitHub Actions**
  workflow. Employees run one macOS script, paste the key, and approve GitHub
  in their browser.

## Architecture

```mermaid
flowchart LR
  subgraph Mac["Employee Mac"]
    CC["Claude Code CLI / Desktop"]
    KC["macOS Keychain<br/>personal LiteLLM key"]
    CC -- apiKeyHelper --> KC
  end
  subgraph GH["GitHub"]
    ACT["Actions: CCGC employee access<br/>environment ccgc-admin"]
    COP["GitHub Copilot API"]
  end
  subgraph AZ["Azure"]
    LL["LiteLLM<br/>Azure Container Apps"]
    PG[("PostgreSQL<br/>private, zone-redundant HA")]
    KV["Key Vault<br/>private endpoint"]
    NAT["NAT gateway<br/>static egress IP"]
  end
  ACT -- "master key: create user + 90-day key" --> LL
  CC -- "HTTPS, Bearer personal key" --> LL
  LL -- "users, keys, encrypted GitHub tokens" --> PG
  LL -. "master key, salt key, DB URL" .-> KV
  LL -- "key owner's own Copilot token" --> NAT --> COP
```

| Step | What happens |
|---|---|
| Enroll | An administrator runs **Actions > CCGC employee access > enroll** with the employee's GitHub username. The workflow resolves the immutable GitHub account ID, creates or reuses a LiteLLM `internal_user`, and issues a 90-day key restricted to the Claude models and inference routes. |
| Set up | The employee runs the setup file from Enterprise IT, which is the macOS script with the deployment's LiteLLM URL built in, pastes the key, and approves GitHub's device flow, which the script starts through LiteLLM. The script checks that the connected GitHub login matches the key owner, verifies the model routes with a small inference request, stores the key in Keychain, and configures Claude Code. |
| Use | Claude Code sends the key to LiteLLM. LiteLLM authenticates it, applies model, budget, and rate policy, records spend under that user, and calls Copilot with that user's own GitHub connection. |
| Revoke | **Actions > CCGC employee access > revoke** disconnects the user's GitHub connection and deletes the LiteLLM user with all its keys. |

### Illustrative SSO flow

The image below depicts an SSO-based variant, not the implemented enrollment
flow. This repository uses GitHub Actions enrollment and personal 90-day
LiteLLM keys; SSO and `lite login --pkce` are not configured. Model names in
the image are illustrative, not the supported catalog.

![Conceptual SSO onboarding and Claude Code requests through LiteLLM using each employee's GitHub Copilot connection](docs/images/sso-onboarding-concept.jpeg)

## Repository layout

| Path | Purpose |
|---|---|
| [`infra/solution.json`](infra/solution.json) | Settings shared by both infrastructure definitions: LiteLLM image, sizes, network ranges, tags |
| [`infra/terraform/`](infra/terraform) | Terraform (`azapi`) definition of the platform; the default deploy engine |
| [`infra/main.bicep`](infra/main.bicep) and [`infra/modules/litellm.bicep`](infra/modules/litellm.bicep) | Equivalent Bicep definition: Container Apps, PostgreSQL, Key Vault, VNet, NAT, private DNS, Log Analytics |
| [`scripts/deploy.mjs`](scripts/deploy.mjs) | Administrator deploy: Terraform state storage behind a network security perimeter, plan or what-if preview, deployment, readiness, bootstrap, GitHub environment |
| [`scripts/litellm-bootstrap.mjs`](scripts/litellm-bootstrap.mjs) | Idempotently registers the per-user Copilot credential and the approved model routes (Claude, plus any approved non-Claude Copilot models) |
| [`.github/workflows/ccgc-employee-access.yml`](.github/workflows/ccgc-employee-access.yml) and [`scripts/enterprise-actions-access.mjs`](scripts/enterprise-actions-access.mjs) | Employee enrollment and revocation |
| [`scripts/employee-access.mjs`](scripts/employee-access.mjs) | `npm run access`: the same enrollment and revocation from an administrator's computer, using the deploy secrets file |
| [`scripts/ccgc-enterprise-macos.sh`](scripts/ccgc-enterprise-macos.sh) | Standalone employee setup for macOS: `enroll`, `doctor`, `models`, `configure`, and `token` (Claude's key helper). It has no gateway built in. |
| [`scripts/build-installer.mjs`](scripts/build-installer.mjs) | `npm run installer`: builds the employee setup file, the macOS script with a deployment's LiteLLM URL built in |
| [`test/`](test) | Synthetic tests for every script |

## Getting started

- [GitHub MCP web search](docs/GITHUB-MCP.md) is included in employee onboarding,
  with automatic GitHub CLI installation and safe reruns.
- [Request/response logging](docs/LOGGING.md) can be enabled through an administrator
  feature flag; content storage is off on new gateways.
- **Administrators:** follow the [enterprise runbook](docs/ENTERPRISE.md) to
  deploy, configure GitHub, and enroll or revoke employees.
- **Employees:** follow the [Mac guide](docs/mac/README.md). You need macOS,
  Claude Code `2.1.296` or newer, a Copilot-entitled GitHub account, and the
  setup file and key from Enterprise IT. No checkout, Node.js, or LiteLLM
  password is needed.

Choose the Azure subscription, region, and resource prefix through the
deployment options. Image and sizing defaults live in
[`infra/solution.json`](infra/solution.json). A confirmed deployment writes
the [employee setup file](docs/ENTERPRISE.md#employee-setup-file) with its
gateway URL built in.

Development checks (Node.js 24, Terraform 1.11 or newer, Azure CLI with Bicep):

```bash
npm ci
npm run check
npm test
terraform fmt -check -recursive infra/terraform
terraform -chdir=infra/terraform init -backend=false
terraform -chdir=infra/terraform validate
terraform -chdir=infra/terraform test
az bicep build --file infra/main.bicep --stdout >/dev/null
az bicep lint --file infra/main.bicep
```

## Compatibility

Model availability depends on each employee's GitHub Copilot entitlement and
organization policy. The default catalog is defined in
[`scripts/litellm-bootstrap.mjs`](scripts/litellm-bootstrap.mjs); administrators
can select models with the deploy script's `--models` option. A model listed by
LiteLLM is not a guarantee of upstream access. Unsupported models fail without
falling back to another provider or account.

Synthetic tests cover deployment, bootstrap, enrollment, and macOS behavior
with fake services. Enrollment and `doctor` check live model discovery and
inference for the selected default model. Other Claude Code features depend
on the client version and model; verify the workflows you need in your
environment.

- Models that require adaptive thinking reject explicit fixed-budget thinking.
- Claude Code omits the Advisor server tool whenever `ANTHROPIC_BASE_URL` points to a custom gateway.
- Auto mode uses Claude Code's local classifier (`CLAUDE_CODE_AUTO_MODE_SERVER=0`) instead of Anthropic-only server verdicts.

### Non-Claude Copilot models

Claude models stay the default, and `--models` must include at least one.
Administrators can also approve non-Claude Copilot models from a short
catalog (`COPILOT_MODELS` in
[`scripts/litellm-bootstrap.mjs`](scripts/litellm-bootstrap.mjs)). Bootstrap
routes each one through the same per-user `github-copilot-user` credential,
with the Copilot API that serves it and its Copilot context and output
limits. IDs outside the catalog are rejected.

| Model | Copilot API | Context / output tokens | Status |
|---|---|---|---|
| `gemini-4-neon` | Chat Completions | 983,040 / 65,536 | Enabled |
| `grok-4.7` | Responses only | 372,000 / 128,000 | Gated |
| `gpt-6.2-astra` | Responses only | 1,050,000 / 128,000 | Gated |

- **Evidence (2026-11-29, local gateway on the pinned LiteLLM `1.111.0`
  image, Claude Code `2.1.332` CLI):** `gemini-4-neon` completed a real Bash
  tool call through the employee key. `grok-4.7` failed with
  `github_copilot_auth_type per_user_oauth requires litellm_credential_name`.
  The Azure pilot and Claude Desktop were not tested with these models.
- **Responses gate:** LiteLLM `1.111.0` cannot send a per-user OAuth
  credential to Copilot's Responses API
  ([BerriAI/litellm#45883](https://github.com/BerriAI/litellm/issues/45883);
  fix in [#54093](https://github.com/BerriAI/litellm/pull/54093)). Bootstrap
  therefore rejects Responses-only models while `COPILOT_RESPONSES_ROUTING` is
  `false`. Turn it on only in the same change that pins an image containing
  the fix, then re-verify with the real client.
- **Limits** come from a live Copilot `/models` snapshot. Re-check them when
  Copilot changes a model.
- **Client setup:** Claude Code's gateway discovery lists only Claude models,
  so setup adds a `/model` picker row for each approved non-Claude model,
  described as "GitHub Copilot model through the enterprise gateway". Claude
  Code does not know these models' context windows, so setup also sets
  `CLAUDE_CODE_MAX_CONTEXT_TOKENS` to the smallest approved non-Claude window.
  Larger-window models therefore compact earlier than they need to. Setup
  owns this variable and removes it when no non-Claude model is approved.
- **Support:** Anthropic does not support Claude Code with non-Claude models
  through a gateway. Claude Code reports them as unrecognized models, and
  tool use, thinking, and caching depend on the model and on LiteLLM's
  translation. Treat them as Claude Code CLI only.

### Deployment verification

On 2026-11-17, a fresh Terraform deployment of LiteLLM `1.109.1` in Sweden
Central passed readiness with PostgreSQL connected, two healthy gateway
replicas, private zone-redundant PostgreSQL, authenticated discovery of all five
default models, and rejection of unauthenticated discovery. Per-user Copilot
credential bootstrap, disabled prompt/response storage, GitHub administration
configuration, and employee setup-file generation completed. No employees were
enrolled and no Copilot inference or Claude Code CLI/Desktop workflow was
tested in this deployment.

## Security properties

- One immutable GitHub account ID maps to one LiteLLM user, one per-user
  Copilot connection, and that user's keys. GitHub tokens are encrypted in
  PostgreSQL with the LiteLLM salt key, and LiteLLM uses them only for the
  key owner.
- Employee keys expire after 90 days and can call only the approved Claude
  models plus the inference, model-info, and own-connection routes. On the Mac
  they are stored only in Keychain, never in the profile or Claude settings.
- The LiteLLM master key is a protected GitHub environment secret limited to
  `main`. The administrator copy lives in a private `0600` file. Azure stores
  it in a Key Vault reachable only through a private endpoint.
- PostgreSQL has no public access. Outbound traffic leaves through one static
  NAT IP that GitHub organization IP allow lists can permit.
- The issued key is visible to readers of the Actions run summary. Restrict
  repository access and deliver keys through a private channel.
