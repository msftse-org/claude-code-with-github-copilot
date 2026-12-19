# Claude Code with GitHub Copilot

[![Deploy to Azure](https://img.shields.io/static/v1?style=for-the-badge&label=Azure&message=Bicep+%2B+Terraform&color=0078D4&logo=microsoftazure)](#quick-start-azure-recommended)
[![Employee setup](https://img.shields.io/static/v1?style=for-the-badge&label=macOS&message=One-file+Setup&color=555555&logo=apple)](docs/mac/README.md)
[![Clients](https://img.shields.io/static/v1?style=for-the-badge&label=Clients&message=Claude+Code+%2B+Codex&color=blue)](#capabilities)

Run the official, unmodified **Claude Code** CLI (and Claude Desktop's Gateway
mode) with Claude models supplied by **each employee's own GitHub Copilot
seat**, through one central [LiteLLM](https://github.com/BerriAI/litellm)
gateway on Azure.

**Optional Codex support:** the same gateway can also serve Copilot GPT models
to the unmodified **Codex** CLI and desktop app over native `/v1/responses`.
Codex has a separate key and configuration, while sharing the employee's own
Copilot connection with Claude. It is opt-in; existing Claude defaults stay
unchanged. See the [Codex guide and verification status](docs/CODEX.md).

- Claude Code and Codex talk directly to LiteLLM with a **personal 90-day
  LiteLLM virtual key**. There is no broker, API Management, or custom
  authentication.
- LiteLLM's native **per-user GitHub Copilot OAuth** credential
  (`github-copilot-user`) resolves every request to the key owner's own GitHub
  connection, so one employee's key can never use another employee's Copilot
  plan.
- Enterprise IT issues and revokes keys from an administrator's computer with
  **`npm run access`**. Employees run one macOS script, paste the key, and
  approve GitHub in their browser.

## Capabilities

| Surface | Tech | Primary Use | Output |
| --- | --- | --- | --- |
| **Claude Code CLI / Desktop** | Anthropic Messages via LiteLLM | Daily coding assistant on the employee's own Copilot entitlement | Claude Opus/Sonnet/Haiku/Fable responses, selectable model catalog |
| **Codex CLI / Desktop (optional)** | Native OpenAI `/v1/responses` via LiteLLM | Same, for employees who prefer Codex | Approved Copilot GPT model responses |
| **Enterprise IT tooling** (`npm run access`) | Node.js CLI over the LiteLLM admin API | Enroll, renew, and revoke employees or a single client | Per-user 90-day keys with model, budget, and rate policy |
| **GitHub MCP web search** (included) | Restricted stdio GitHub MCP transport | Safe web search during a coding session | Read-only search results, no write scopes |
| **Request/response logging** (opt-in, admin flag) | LiteLLM spend-log content storage | Audit or debug a gateway | Stored prompts/responses; off by default on new gateways |

Core properties:

- **Per-employee isolation**: one GitHub account ID maps to one LiteLLM user,
  one Copilot connection, and that user's own keys.
- **Two independent clients, one identity**: Claude and Codex keys share the
  same employee user and Copilot connection but can be issued, renewed, and
  revoked independently.
- **No infrastructure for client traffic**: Claude Code and Codex call
  LiteLLM directly; there is no API Management layer or custom proxy in
  front of it.
- **Repeatable Azure setup** with Bicep or Terraform, both reading the same
  [`infra/solution.json`](infra/solution.json) settings.

---

## Prerequisites

Prepare only the tools and access needed for your role.

### Required Tooling

| Path | Tooling |
| --- | --- |
| Azure deployment (administrator) | Node.js 24, Azure CLI (logged in with `az login`), GitHub CLI (`gh auth login`), and either Terraform 1.11+ or the Azure CLI Bicep extension |
| Employee enrollment/revocation (administrator) | Node.js 24, GitHub CLI, and the deployment's private secrets file |
| Claude Code setup (employee, macOS) | macOS, Claude Code `2.1.296` or newer; no checkout, Node.js, or LiteLLM login needed |
| Codex setup (employee, macOS, optional) | macOS, an official Codex CLI release, and Node.js 24 (the stdio MCP helper runs on it) |
| Development checks (contributor) | Node.js 24, Terraform 1.11+, Azure CLI with Bicep, GitHub CLI |

### Azure and GitHub Access

- An Azure subscription with permission to create resources and role
  assignments in a dedicated resource group.
- A GitHub organization where the employees being enrolled hold a Copilot
  entitlement; Copilot policy and model access are controlled by GitHub, not
  by this gateway.
- Repository access to the `ccgc-admin` GitHub environment, where the deploy
  script stores the gateway's public URL.

Sign in before running deploy or access commands:

```bash
az login
az account set --subscription <subscription-id>
az account show
```

### Configuration

Keep deployment-specific values in the git-ignored private secrets file at
`~/.config/ccgc/<subscription>/<prefix>.json` (default path; override with
`--secrets-file`). Infrastructure defaults — LiteLLM image, sizes, network
ranges, and tags — live in [`infra/solution.json`](infra/solution.json).
A confirmed deployment writes the
[employee setup file](docs/ENTERPRISE.md#employee-setup-file) with its
gateway URL built in; do not commit it or the secrets file.

---

## Quick Start: Azure (recommended)

The baseline is a staged deployment, not a one-command installer. Preview
before you deploy, and choose one IaC engine per environment.

### 1. Deploy the gateway

```bash
# Preview only (default): no deployment changes. With Terraform, this still
# reads remote state, which first allows this machine's public IPv4 address
# through the state storage account's network security perimeter.
node scripts/deploy.mjs --subscription <subscription-id>

# Deploy for real
node scripts/deploy.mjs --subscription <subscription-id> --confirm-deploy
```

Useful options: `--engine terraform|bicep` (default `terraform`), `--prefix`,
`--location` (default `swedencentral`), `--models <list>` for the Claude
catalog, and `--codex-models <list>` to opt in to Codex from the start. Full
option list: `node scripts/deploy.mjs --help`, or see the
[enterprise runbook](docs/ENTERPRISE.md).

Re-running is safe: it reuses the private secrets file and, with Terraform,
the existing state in resource group `rg-<prefix>-tfstate`.

### 2. Enroll an employee

```bash
npm run access -- enroll <github-login>
```

This resolves the employee's immutable GitHub account ID, creates or reuses
their LiteLLM user, and issues a 90-day key restricted to the Claude models
and inference routes. See [Repository layout](#repository-layout) for the
underlying scripts.

### 3. Employee setup

Hand the employee the generated setup file and their key. They run it, paste
the key, and approve GitHub's device flow in the browser the script opens.
Follow the [Mac guide](docs/mac/README.md) for exact steps and what gets
installed.

### 4. Add Codex (optional)

```bash
npm run access -- enroll <github-login> --client codex
```

This reuses the employee's existing LiteLLM user and issues a separate Codex
key. Nothing about their Claude key, profile, or setup changes. See the
[Codex guide](docs/CODEX.md) for the dedicated setup script and architecture.

---

## Architecture

```mermaid
flowchart LR
  subgraph Mac["Employee Mac"]
    CC["Claude Code CLI / Desktop"]
    CX["Codex CLI / Desktop (opt-in)"]
    KC["macOS Keychain<br/>personal LiteLLM key"]
    CC -- apiKeyHelper --> KC
    CX -- "command-backed auth: separate key" --> KC
  end
  IT["Enterprise IT<br/>npm run access"]
  subgraph GH["GitHub"]
    COP["GitHub Copilot API"]
  end
  subgraph AZ["Azure"]
    LL["LiteLLM<br/>Azure Container Apps"]
    PG[("PostgreSQL<br/>private, zone-redundant HA")]
    KV["Key Vault<br/>private endpoint"]
    NAT["NAT gateway<br/>static egress IP"]
  end
  IT -- "master key: create user + 90-day key" --> LL
  CC -- "HTTPS, Bearer personal key" --> LL
  CX -- "HTTPS /v1/responses, Codex key" --> LL
  LL -- "users, keys, encrypted GitHub tokens" --> PG
  LL -. "master key, salt key, DB URL" .-> KV
  LL -- "key owner's own Copilot token" --> NAT --> COP
```

| Step | What happens |
|---|---|
| Enroll | An administrator runs `npm run access -- enroll <login>` with the employee's GitHub username. The command resolves the immutable GitHub account ID, creates or reuses a LiteLLM `internal_user`, and issues a 90-day key restricted to the Claude models and inference routes. |
| Set up | The employee runs the setup file from Enterprise IT, which is the macOS script with the deployment's LiteLLM URL built in, pastes the key, and approves GitHub's device flow, which the script starts through LiteLLM. The script checks that the connected GitHub login matches the key owner, verifies the model routes with a small inference request, stores the key in Keychain, and configures Claude Code. |
| Use | Claude Code sends the key to LiteLLM. LiteLLM authenticates it, applies model, budget, and rate policy, records spend under that user, and calls Copilot with that user's own GitHub connection. |
| Revoke | `npm run access -- revoke <login>` disconnects the user's GitHub connection and deletes the LiteLLM user with all its keys. |
| Revoke one client | `npm run access -- revoke-client <login> --client codex` (or `claude-code`) deletes only that client's keys. The other client and shared Copilot connection remain available. |

### Illustrative SSO flow

The image below depicts an SSO-based variant, not the implemented enrollment
flow. This repository uses administrator CLI enrollment and personal 90-day
LiteLLM keys; SSO and `lite login --pkce` are not configured. Model names in
the image are illustrative, not the supported catalog.

![Conceptual SSO onboarding and Claude Code requests through LiteLLM using each employee's GitHub Copilot connection](docs/images/sso-onboarding-concept.jpeg)

### Codex enrollment flow

Unlike the SSO image above, this illustration reflects the implemented Codex
enrollment and request flow described in the
[Codex guide](docs/CODEX.md#architecture): administrator CLI enrollment with
`--client codex`, a separate Codex key reusing the employee's existing
LiteLLM user, and requests over native `/v1/responses`.

![Illustrative diagram of Codex enrollment: Enterprise IT enrolls with --client codex, LiteLLM issues a separate Codex key reusing the employee's user, the employee runs the Codex setup script and approves GitHub device flow, then Codex CLI/Desktop sends requests through the LiteLLM gateway to GitHub Copilot's GPT models, with PostgreSQL storing users and encrypted GitHub credentials](docs/images/codex-onboarding-concept.png)

### Why this design?

- Keeps **employee identity** (one GitHub account, one LiteLLM user), **Copilot
  credentials**, and **per-client key policy** separate and explicit.
- Reuses **one LiteLLM gateway and employee identity** across Claude Code and
  Codex instead of running separate stacks per client.
- Calls Copilot with the **key owner's own connection**, so spend, budget, and
  rate limits are always attributable to that employee.
- Keeps Codex and request/response logging **opt-in**; GitHub MCP web search
  is included for every enrollment. Existing Claude defaults never change
  underneath an employee.

This is an enterprise pilot gateway, not a general-purpose LLM proxy: it
accepts only the approved Claude and Copilot GPT models, and every request
must resolve to one employee's own Copilot connection.

---

## Repository layout

| Path | Purpose |
|---|---|
| [`infra/solution.json`](infra/solution.json) | Settings shared by both infrastructure definitions: LiteLLM image, sizes, network ranges, tags |
| [`infra/terraform/`](infra/terraform) | Terraform (`azapi`) definition of the platform; the default deploy engine |
| [`infra/main.bicep`](infra/main.bicep) and [`infra/modules/litellm.bicep`](infra/modules/litellm.bicep) | Equivalent Bicep definition: Container Apps, PostgreSQL, Key Vault, VNet, NAT, private DNS, Log Analytics |
| [`scripts/deploy.mjs`](scripts/deploy.mjs) | Administrator deploy: Terraform state storage behind a network security perimeter, plan or what-if preview, deployment, readiness, bootstrap, GitHub environment |
| [`scripts/litellm-bootstrap.mjs`](scripts/litellm-bootstrap.mjs) | Idempotently registers the per-user Copilot credential and Claude model routes |
| [`scripts/enterprise-actions-access.mjs`](scripts/enterprise-actions-access.mjs) | Shared employee enrollment and revocation library |
| [`scripts/employee-access.mjs`](scripts/employee-access.mjs) | `npm run access`: enrollment and revocation from an administrator's computer, using the deploy secrets file |
| [`scripts/ccgc-enterprise-macos.sh`](scripts/ccgc-enterprise-macos.sh) | Claude-only standalone employee setup for macOS: `enroll`, `doctor`, `models`, `configure`, and `token` (Claude's key helper). Builds to `dist/ccgc-enterprise-setup.command`. |
| [`scripts/ccgc-codex-macos.sh`](scripts/ccgc-codex-macos.sh) and [`scripts/codex-client.mjs`](scripts/codex-client.mjs) | Separate Codex onboarding and runtime: native TOML merge, bounded model catalog, Keychain auth, and restricted stdio GitHub MCP transport. Builds to `dist/ccgc-codex-setup.command`; requires Node.js 24. |
| [`scripts/build-installer.mjs`](scripts/build-installer.mjs) | `npm run installer`: builds distinct Claude or Codex employee setup artifacts with the deployment's LiteLLM URL built in; select Codex with `--client codex`. |
| [`test/`](test) | Synthetic tests for every script |

---

## Development Workflow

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

Synthetic tests cover deployment, bootstrap, enrollment, and macOS behavior
with fake services; they do not prove live Azure permissions, Copilot
entitlement, or a real Claude Code/Codex workflow in your tenant.

---

## Compatibility

Model availability depends on each employee's GitHub Copilot entitlement and
organization policy. The default catalog is defined in
[`scripts/litellm-bootstrap.mjs`](scripts/litellm-bootstrap.mjs); administrators
can select models with the deploy script's `--models` option. A model listed by
LiteLLM is not a guarantee of upstream access. Unsupported models fail without
falling back to another provider or account.

Employee setup explicitly defaults to **Claude Sonnet 5.5** (`claude-sonnet-5.5`),
regardless of LiteLLM's model-list order, for Claude Code and the Desktop
model picker. Setup fails if Sonnet 5.5 is unavailable instead of silently
selecting another model.

The catalog also maps Claude Fable 5.2 (`claude-fable-5.2`) as a selectable
option, not the default or enrollment probe model. A Copilot enterprise or
organization owner must enable Fable before employees can use it, and GitHub
documents that Anthropic retains Fable prompts and outputs by default. Read
[Claude Fable](docs/ENTERPRISE.md#claude-fable) before enabling it.

See the standalone [Anthropic model comparison](docs/anthropic-model-comparison.html)
for context windows, effort, fast mode, pricing and availability
(data snapshot: 14 November 2026).

Synthetic tests cover deployment, bootstrap, enrollment, and macOS behavior
with fake services. Enrollment and `doctor` check live model discovery and
inference for the selected default model. Other Claude Code features depend
on the client version and model; verify the workflows you need in your
environment.

- Models that require adaptive thinking reject explicit fixed-budget thinking.
- Claude Code omits the Advisor server tool whenever `ANTHROPIC_BASE_URL` points to a custom gateway.
- Auto mode uses Claude Code's local classifier (`CLAUDE_CODE_AUTO_MODE_SERVER=0`) instead of Anthropic-only server verdicts.

### Deployment verification

On 2026-11-17, a fresh Terraform deployment of LiteLLM `1.109.1` in Sweden
Central passed readiness with PostgreSQL connected, two healthy gateway
replicas, private zone-redundant PostgreSQL, authenticated discovery of all five
default models, and rejection of unauthenticated discovery. Per-user Copilot
credential bootstrap, disabled prompt/response storage, GitHub administration
configuration, and employee setup-file generation completed. No employees were
enrolled and no Copilot inference or Claude Code CLI/Desktop workflow was
tested in this deployment.

That pilot was torn down on 2026-11-26. Terraform destruction completed,
its final state contained no resources, and a final destroy plan reported no
changes before the separately managed state-storage resource group was deleted.
Azure inventory confirmed no active pilot resources or resource groups remained.
The purge-protected vault remains soft-deleted until its scheduled purge on
2027-02-24. No replacement was deployed; existing employee Claude settings,
Keychain entries, and GitHub administration configuration were not reset.
The November verification above is historical, not evidence of a running service.

---

## Troubleshooting

A durable record of failed actions, errors, root causes, and prevention
guidance for operating this repository's deployments is kept in
[`ERRORS.md`](ERRORS.md). Check it first for Terraform/Azure teardown or
deployment failures before retrying.

For Codex- or client-version-specific verification gaps, see the
[Codex verification status](docs/CODEX.md#verification-status) and the
[compatibility notes](#compatibility) above.

---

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

## References

- [LiteLLM](https://github.com/BerriAI/litellm)
- [Enterprise runbook](docs/ENTERPRISE.md)
- [Codex guide and verification status](docs/CODEX.md)
- [Gateway model operations](docs/GATEWAY-MODELS.md)
- [GitHub MCP web search](docs/GITHUB-MCP.md)
- [Request/response logging](docs/LOGGING.md)
- [Mac employee guide](docs/mac/README.md)

## License

This repository is [MIT licensed](LICENSE).
