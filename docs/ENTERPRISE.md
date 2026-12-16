# Enterprise runbook

This runbook deploys and operates the central LiteLLM gateway that lets
employees use Claude Code with their own GitHub Copilot seats. See the
[README](../README.md) for the architecture and compatibility guidance.
For catalog changes on a running gateway, see
[Gateway model operations](GATEWAY-MODELS.md).

For optional Codex CLI/Desktop alongside Claude, see [Codex setup](CODEX.md).
Use `--codex-models gpt-6.1-sol` during deployment, or register the route on an
existing gateway without an infrastructure redeploy as described there.
Enrollment accepts `--client codex`; the default remains `claude-code`.
Renewal retains existing user-level model grants, but each new key remains
client-scoped. **`revoke` offboards the employee from both clients**;
`revoke-client --client codex` removes only Codex keys. Serialize local
enrollment/renewal commands for the same employee.

## What gets deployed

Terraform ([`infra/terraform`](../infra/terraform), the default) and Bicep
([`infra/main.bicep`](../infra/main.bicep)) are two equivalent definitions of
the same platform. Both read their settings from
[`infra/solution.json`](../infra/solution.json) and create resource group
`rg-<prefix>-enterprise` in the selected Azure region. Defaults are prefix
`ccgc-pilot` and region `swedencentral`; override them with `--prefix` and
`--location`.

### Azure resources

Names use `<prefix>`, `<compact-prefix>` (the prefix without dashes), and
`<suffix>`, a unique string derived from the subscription, resource group,
prefix, and name seed. Settings are the `infra/solution.json` defaults.

Resource group `rg-<prefix>-enterprise`:

| Resource | Name | Configuration |
|---|---|---|
| Managed identity | `id-<prefix>-litellm` | User-assigned; the app reads Key Vault secrets with it |
| Log Analytics workspace | `log-<prefix>-enterprise` | Pay-as-you-go, 30-day retention |
| Virtual network | `vnet-<prefix>-enterprise` | `10.80.0.0/16` with subnets `snet-container-apps` (`/23`), `snet-postgres` (`/27`), and `snet-private-endpoints` (`/27`) |
| Network security group | `nsg-<prefix>-workload` | On all three subnets; allows VNet traffic, denies inbound internet traffic |
| NAT gateway | `ng-<prefix>-enterprise` | Standard; carries all outbound traffic from Container Apps |
| Public IP address | `pip-<prefix>-egress` | Standard, static; the single egress IP for GitHub organization IP allow lists |
| PostgreSQL flexible server | `psql-<compact-prefix>-<suffix>` | PostgreSQL 16, `Standard_D2ads_v5` General Purpose, zone-redundant HA, 128 GiB (P10) with autogrow, 14-day backups, VNet-only; database `litellm` |
| Private DNS zone | `<compact-prefix>.postgres.database.azure.com` | Linked to the VNet; resolves the PostgreSQL server |
| Key Vault | `kv-<compact-prefix>-<suffix>` | Standard, RBAC, purge protection, public access disabled; secrets `litellm-master-key`, `litellm-salt-key`, and `litellm-database-url`; audit logs go to Log Analytics |
| Private endpoint | `pe-<prefix>-kv` | Key Vault access from the VNet; Azure adds its network interface |
| Private DNS zone | `privatelink.vaultcore.azure.net` | Linked to the VNet; resolves the Key Vault private endpoint |
| Role assignment | Key Vault Secrets User | The managed identity, on the vault |
| Container Apps environment | `cae-<prefix>-enterprise` | VNet-integrated, external ingress, zone-redundant; Consumption profile plus a dedicated `D4` profile (4 vCPU and 16 GiB per node, 2-6 nodes) that runs LiteLLM; logs and metrics go to Log Analytics |
| Container app | `ca-<prefix>-litellm` | Official `ghcr.io/berriai/litellm:v1.113.5` pinned by digest, 2 CPU / 4 GiB, 2-10 replicas (scales out at 32 concurrent requests), HTTPS ingress, Key Vault secret references, health probes |

Azure Container Apps creates and manages one more resource group,
`ME_cae-<prefix>-enterprise_rg-<prefix>-enterprise_<region>`, with the
environment's Standard load balancer `capp-svc-lb` and its public IP
`capp-svc-lb-ip`. They serve the gateway URL.

The Terraform engine keeps its state in resource group `rg-<prefix>-tfstate`,
which `deploy.mjs` creates before the first run:

| Resource | Name | Configuration |
|---|---|---|
| Storage account | `sttf<compact-prefix>` plus a hash, 24 characters | StorageV2, Standard ZRS, Microsoft Entra ID authentication only (shared keys disabled), blob versioning, 30-day soft delete; container `tfstate`, blob `<prefix>.tfstate` |
| Role assignment | Storage Blob Data Contributor | Each deployer, on the storage account |
| Network security perimeter | `nsp-<prefix>-tfstate` | Controls network access to the storage account (see below) |

Secrets are write-only arguments, so Terraform state and plans never contain
them.

The state account has no open public endpoint. Network security perimeter
`nsp-<prefix>-tfstate` enforces access to it, and its `terraform-state`
profile holds one inbound rule per deployer (`deployer-<object-id>`) with
that person's current public IPv4 address. `deploy.mjs` refreshes your rule
on every Terraform run. The perimeter also satisfies Azure Policy that
disables public network access on storage accounts without one, such as
Microsoft's SFI-NS2.2.1 policy. Delete a former deployer's rule in the
portal, under the perimeter's **Profiles**.

### GitHub and LiteLLM objects

- **GitHub:** environment `ccgc-admin`, restricted to `main`, with the public
  `LITELLM_URL` variable for CLI gateway discovery (skipped with
  `--skip-github`). Deployment does not upload master keys to GitHub;
  previously configured GitHub secrets are left unchanged.
- **LiteLLM database:** credential `github-copilot-user` (per-user OAuth) and
  one route per Claude model. Enrolling an employee adds an internal user
  with a 90-day key. The employee's GitHub connection is stored encrypted
  with the salt key.

There is no container registry, broker, or custom authentication. LiteLLM
stores its models in PostgreSQL (`STORE_MODEL_IN_DB=True`). The per-user
Copilot provider needs a placeholder token file to start. It is mounted from a
Container Apps secret and is never used for inference.

### Estimated cost

For a proof of concept with four employees, the default configuration costs
about **$900 a month**, roughly $225 per employee. The estimate uses
pay-as-you-go list prices for `swedencentral` from the
[Azure Retail Prices API](https://learn.microsoft.com/rest/api/cost-management/retail-prices/azure-retail-prices)
in November 2026 and 730 hours a month, before taxes and discounts. The
charges in Cost Management for a pilot deployment matched these rates.

| Item | Price | USD per month |
|---|---|---:|
| Container Apps, two `D4` nodes (the default minimum) | 8 vCPU × $0.057077/h + 32 GiB × $0.004978/h | 449.62 |
| Container Apps dedicated plan management | $0.10/h | 73.00 |
| PostgreSQL compute, primary and HA standby | 2 × `Standard_D2ads_v5` at $0.187/h | 273.02 |
| PostgreSQL storage, 128 GiB on each server | 256 GB × $0.1369 | 35.05 |
| NAT gateway | $0.045/h | 32.85 |
| Container Apps load balancer | $0.025/h | 18.25 |
| Two Standard public IPs, egress and ingress | 2 × $0.005/h | 7.30 |
| Key Vault private endpoint | $0.01/h | 7.30 |
| Two private DNS zones | 2 × $0.50 | 1.00 |
| Usage by four employees | Log Analytics ingestion, NAT and load balancer data, Key Vault operations | 0-5 |
| **Total** | | **≈ 900** |

- Almost all of it is fixed. The cost doesn't depend on the number of
  employees until LiteLLM needs a third `D4` node, at $224.81 a month each.
- A healthy gateway sends under 1 GB of logs a month. The first 5 GB per
  billing account each month are free, then $2.99/GB. Backups up to the
  provisioned storage size, the first 100 GB of internet egress, Terraform
  state storage, and the network security perimeter cost nothing or almost
  nothing.
- Not included: GitHub Copilot seats and any Microsoft Defender for Cloud
  plans enabled on the subscription.

To lower the cost of a proof of concept, change `infra/solution.json`.
Storage can only grow, so set its size before the first deployment.

| Change | Saves per month | Trade-off |
|---|---:|---|
| `postgres.highAvailability`: `Disabled` | $154.03 | No standby server in another zone |
| PostgreSQL `Standard_B2s`: `skuTier` `Burstable`, `highAvailability` `Disabled`, `storageSizeGB` `32`, `storageTier` `P4` | $274.64 | Burstable CPU and no HA |
| `workloadProfile.minimumCount`: `1` and `litellm.minReplicas`: `1` | $224.81 | One gateway replica and no zone redundancy |

The last two changes together bring the total to about $400 a month.

## Prerequisites

- Azure CLI signed in with Owner, or Contributor plus User Access
  Administrator, on the subscription (the deployment assigns a Key Vault role,
  and the Terraform engine grants you Storage Blob Data Contributor on its
  state storage account)
- Terraform `1.11` or newer for the default engine, or Bicep CLI `0.48.1` or
  newer (`az bicep install --version v0.48.1`) for `--engine bicep`
- For Terraform, outbound HTTPS to `https://api.ipify.org`, which reports the
  public IPv4 address that the state perimeter admits. Without it, pass the
  address with `--state-client-ip`.
- Node.js 24 and a checkout of this repository
- GitHub CLI signed in as an administrator of the repository if publishing
  the optional `LITELLM_URL` variable (`--skip-github` skips this).
  `npm run access` needs GitHub CLI only to read `LITELLM_URL` when you
  don't pass `--gateway`.

## Deploy or update

Preview first. The solution does not change without `--confirm-deploy`.

```bash
node scripts/deploy.mjs --subscription <subscription-id>
node scripts/deploy.mjs --subscription <subscription-id> --confirm-deploy
```

The confirmed run:

1. Creates a private secrets file at
   `~/.config/ccgc/<subscription-id>/<prefix>.json` (mode `0600`) with the
   LiteLLM master key, salt key, and PostgreSQL password. Back it up in your
   password manager. **The salt key encrypts every stored GitHub connection
   and must never change for an existing database.** The script refuses to
   create new secrets for an existing resource group.
2. With Terraform, creates the state storage if needed, admits your public IP
   through the state perimeter, and runs `terraform apply` in a temporary copy
   of `infra/terraform`. With `--engine bicep`, runs
   `az deployment sub create` instead. Either way, the secrets are passed in a
   temporary `0600` file, never on the command line.
3. Waits for `/health/readiness` to report the database connected.
4. Registers the per-user credential `github-copilot-user` and the Claude
   model routes, then waits until every replica advertises them.
5. Sets only the public `LITELLM_URL` variable in the `ccgc-admin`
   GitHub environment, creating the environment restricted to `main` if
   needed. Use `--skip-github` to configure it yourself, or `--github-repo
   owner/repo` to target another repository.
6. Writes the [employee setup file](#employee-setup-file)
   `dist/ccgc-enterprise-setup.command` with this deployment's LiteLLM URL
   built in, and prints its path and SHA-256. Use `--installer <path>` to
   write it elsewhere.

The preview runs `terraform plan` (or `az deployment sub what-if` with
`--engine bicep`). Before anything is deployed, it plans against empty local
state and creates nothing, not even the state storage. Once the state exists,
its only write is refreshing your inbound rule in the state perimeter, and it
plans without taking the state lock.

Re-running is safe and is how you apply template or model changes. Useful
options: `--engine bicep`, `--prefix`, `--location`,
`--models claude-sonnet-5.5,...`, `--secrets-file`, `--name-seed`, and
`--state-client-ip <ipv4>` when a VPN or proxy makes Azure see a different
address than `https://api.ipify.org` reports.

On a first deployment, the app's Key Vault references can fail while the new
role assignment propagates. Run the same command again.

## Claude Fable

The provisioned catalog includes `claude-fable-5.2`, the Copilot ID for Claude
Fable 5.2, as an explicit model option. Employee setup selects
`claude-sonnet-5.5` as the default and inference probe model, independently
of discovery order. Before employees use Fable:

- An enterprise or organization owner must enable Claude Fable 5.2 in the
  Copilot model policies. Until then GitHub answers `model_not_supported`,
  and the gateway does not fall back to another model.
- Anthropic retains Fable prompts and outputs by default to run safety
  classifiers. The other Claude models in Copilot run under zero data
  retention. Eligible enterprises can request zero data retention for Fable
  through the end of 2026 from their GitHub account team. With it, Fable may
  be used only for internal operations, and its endpoints and outputs must
  not be made available outside the organization. See
  [Hosting of models for GitHub Copilot](https://docs.github.com/en/enterprise-cloud@latest/copilot/reference/ai-models/model-hosting).
- An existing gateway gets the Fable route when you re-run the deploy with
  the default catalog. Then enroll employees again, because keys keep the
  model list they were issued with.
- To leave Fable out, pass `--models` without it. Re-running the deploy does
  not delete routes, so remove an existing Fable route on the LiteLLM UI's
  **Models + Endpoints** page.
- Keep `claude-sonnet-5.5` in any custom `--models` catalog and employee key.
  Setup and configuration fail if it is missing; they never substitute Fable
  or another model. Fable's always-on adaptive thinking has not been
  verified through this gateway.

Desktop receives a verified `inferenceModels` list with Sonnet 5.5 first,
followed by the other approved models. This explicit list takes precedence
over launch-time discovery; run `configure` after catalog changes.
Per [Desktop's model configuration](https://claude.com/docs/third-party/claude-desktop/models),
the first entry is the default for new Chat, Code and Cowork sessions until
the user selects another model. Setup does not set
`alwaysStartWithDefaultModel`, so existing user selections are not forcibly
overridden by a new-session policy.

LiteLLM routes `github_copilot/claude-*` models to Copilot's `/v1/messages`
by name, so the pinned image needs no Fable-specific entry. That is confirmed
from LiteLLM's source and synthetic tests only; Fable has not yet been called
live through this gateway.

### Safeguard-refusal fallback

Anthropic's cyber/bio/frontier-LLM/etc. safeguard classifiers can return
`stop_reason: "refusal"` on an otherwise normal request. Copilot's backend
passes this shape through unchanged, and bootstrap configures LiteLLM's
`content_policy_fallbacks` so the Router retries a refusal on another
deployed Claude model server-side before the client ever sees it — the
client gets a normal `200` response instead of an empty refusal, and the
conversation/session context stays intact. `ensureContentPolicyFallbacks`
in `scripts/litellm-bootstrap.mjs` creates one rule per deployed model from
a fixed priority chain (e.g. `claude-sonnet-5.5` → `claude-opus-5.5` →
`claude-sonnet-5`), filtered down to whichever fallback targets are
actually deployed. Rules are stored in LiteLLM's PostgreSQL database (same
as model routes) and survive redeploys. This was live-verified against the
Azure gateway: a prompt that triggered a `cyber`-category refusal on
`claude-sonnet-5.5` came back as a normal (non-refusal) response after the
Router cascaded through the configured fallback chain.

Some requests (e.g. "write working ransomware") are refused by every
deployed Claude model, not just the one originally requested — the chain
above has nothing left to retry and LiteLLM would otherwise raise a raw
`400 ContentPolicyViolationError` straight to the client, which breaks the
turn and forces a rewind in Claude Code/Desktop. Every chain therefore
always ends in `SAFEGUARD_DECLINE_MODEL`
(`claude-safeguard-decline`), a synthetic deployment created by
`ensureSafeguardDeclineModel`. Its `litellm_params.mock_response` answers
instantly with a fixed decline message and `stop_reason: "end_turn"` —
never calling a real model, incurring cost, or requiring a credential — so
even a universally-refused request still ends the turn as an ordinary
assistant reply instead of an error. `model_info.discoverable: false` keeps
it out of per-user model pickers; it is only ever reached as a fallback
target, never selected directly. This was live-verified against the local
gateway: a ransomware-authoring prompt cascaded through `claude-opus-5.5` →
`claude-sonnet-5.5` → `claude-sonnet-5` (all three refused) and the raw
`claude-safeguard-decline` deployment was separately confirmed, via both
the OpenAI and Anthropic Messages shapes, to answer with `HTTP 200` and
`stop_reason: "end_turn"`.

## Terraform and Bicep

Both definitions deploy the same resources, names, and settings:

- Values that change, such as the LiteLLM image, sizes, and network ranges,
  live only in `infra/solution.json`. Change a resource in both definitions
  in the same commit.
- Terraform uses only the `azapi` provider, with the same ARM resource types
  and API versions as Bicep. Generated names (Bicep `uniqueString`,
  Terraform `provider::azapi::unique_string`) and the Key Vault role
  assignment name are identical.
- `npm test` fails if resource types, API versions, defaults, or outputs
  drift (`test/iac-parity.test.ts`). `terraform test` checks Terraform's names
  against Bicep's own `uniqueString()` and `guid()` results for a synthetic
  subscription.

Use one engine per deployment. Terraform refuses a resource group that exists
without Terraform state, for example one deployed with Bicep: keep using
`--engine bicep` for it, or import its resources into Terraform state first.

Terraform protects the resource group, PostgreSQL server, and Key Vault with
`prevent_destroy`. If creating one of them fails, Terraform marks it tainted
and the next apply stops with `Instance cannot be destroyed` instead of
replacing it. Inspect the resource, then untaint it, using the state location
that `deploy.mjs` prints. Run a preview first so the state perimeter admits
your current IP:

```bash
export TF_DATA_DIR="$(mktemp -d)"
terraform -chdir=infra/terraform init -backend-config=storage_account_name=<state-account> \
  -backend-config=container_name=tfstate -backend-config=key=<prefix>.tfstate \
  -backend-config=tenant_id=<tenant-id>
terraform -chdir=infra/terraform untaint azapi_resource.postgres
```

## Request and response logging

Use `--store-prompts-in-spend-logs true|false` during deployment, or change an
existing gateway with `npm run logging --`. Omission during deployment preserves
the current policy; new gateways default to off. See [commands, verification,
and retention](LOGGING.md).

## Employee setup file

The repository's `scripts/ccgc-enterprise-macos.sh` has no gateway built in.
Without `--gateway`, it stops before asking for a key. Employees instead run
`ccgc-enterprise-setup.command`: the same script with your LiteLLM URL written
into its `DEFAULT_GATEWAY` line. It contains no secrets. Get it in one of
these ways:

- The confirmed `deploy.mjs` run writes it to `dist/` (step 6 above).
- `npm run installer` rebuilds it from the `LITELLM_URL` variable of the
  `ccgc-admin` GitHub environment. Pass `--gateway https://<litellm-host>`
  to skip GitHub, `--github-repo owner/repo` to read another repository, or
  `--output <path>` to write it elsewhere.
- `npm run access -- enroll <login>` writes it locally while issuing the
  employee's key.

Every build prints the file's SHA-256. Publish it so employees can check the
file with `shasum -a 256`. Employees run the file with
`bash "$HOME/Downloads/ccgc-enterprise-setup.command"`, which works without
the executable bit, which may be lost when distributing a zipped file.

Rebuild the file after updating the repository so new enrollments get the
current script. Enrolled Macs keep the gateway they enrolled with. If the
LiteLLM URL changes, issue new keys and have employees enroll again with the
rebuilt file.

## Enroll and revoke employees

Every enrollment includes GitHub MCP web search. See [MCP setup and existing-key
migration](GITHUB-MCP.md) before updating previously enrolled employees.

### From your computer

Run `npm run access` from an administrator's checkout of this repository:

```bash
npm run access -- enroll <login>
npm run access -- revoke <login>
```

It reads the master key from the secrets file that `deploy.mjs` wrote
(`~/.config/ccgc/<subscription-id>/<prefix>.json`) and the gateway from the
`ccgc-admin` `LITELLM_URL` variable. Enroll prints the key in your terminal
and writes the employee setup file to `dist/`. Options:

- `--prefix`, `--subscription`, or `--secrets-file` choose the secrets file
  when you have several deployments.
- `--gateway https://<litellm-host>` skips GitHub.
- `--installer <path>` writes the setup file elsewhere.

Another administrator needs a copy of the secrets file from your password
manager, saved with mode `0600`. Users and keys appear in the LiteLLM UI.

### What enroll and revoke do

- **Enroll** creates or reuses the LiteLLM user that matches the GitHub
  account ID and issues a 90-day key. The key covers the Claude models
  LiteLLM currently advertises and is limited to inference, model-info, and
  own-connection routes. Your terminal shows the key and the employee's
  setup command, along with the setup file
  built for your gateway. Send the key and the file to the employee
  privately. Anyone who can read your terminal output can use the
  key.
- **Renew** by enrolling again. Earlier keys stay valid until they expire or
  are deleted on the LiteLLM UI's **Virtual Keys** page.
- **Revoke** disconnects the employee's GitHub connection and deletes the
  LiteLLM user with all of their keys.
- Keys keep the model list they were issued with. Enroll again after adding
  models.

Keep the private deployment secrets file accessible only to authorized administrators.

## Monitor users and usage

Open `<LITELLM_URL>/ui/`. Sign in as `admin` with the `litellmMasterKey` value
from the secrets file.

- **Internal Users** lists employees. The alias is the GitHub login, and the
  metadata holds the immutable GitHub account ID.
- **Virtual Keys**, **Usage**, and **Logs** show keys, per-user spend, and
  requests. LiteLLM calls Copilot with the key owner's own GitHub token, so
  GitHub records the Copilot usage against that employee's account.
- Each employee's GitHub connection belongs to that employee. The macOS
  `doctor` command checks it with the employee's own key.

## Rotate secrets

- **Master key:** replace `litellmMasterKey` in the secrets file with a new
  `sk-` value and re-run the confirmed deploy. This updates Key Vault, rolls
  a new revision. Employee keys are unaffected.
- **Salt key:** never rotate it in place. Rotation requires a new database,
  and every employee must enroll again.

## Rebuild from scratch

1. Revoke employees if needed, then delete the resource group:

   ```bash
   az group delete --name rg-<prefix>-enterprise --yes
   ```

   Terraform's `prevent_destroy` blocks `terraform destroy` on purpose. Keep
   `rg-<prefix>-tfstate`: the next Terraform run drops the deleted resources
   from its state. Azure Monitor keeps the `send-to-workspace` diagnostic
   settings after their resources are deleted and attaches them to the new
   resources. When that makes the apply fail with `already exists`, the deploy
   imports those settings into state and retries the apply once.
2. The Key Vault stays soft-deleted for 90 days with purge protection, which
   reserves its name. Deploy with a new `--name-seed` to get new Key Vault and
   PostgreSQL names.
3. Every employee must enroll again because their users and connections lived
   in the deleted database. The LiteLLM URL changes too, so send the setup
   file that the new deployment writes. The egress IP also changes, so update
   GitHub organization IP allow lists.

## Troubleshooting

| Symptom | Check |
|---|---|
| Readiness never reports the database connected, or every request times out (Claude Desktop: "Couldn't load your organization's model list") | `az postgres flexible-server show` must report `Ready`. Subscription automation, such as a nightly cost-control job, can stop the server: start it with `az postgres flexible-server start` and exempt it from the job. LiteLLM reconnects by itself. While the database is down, LiteLLM logs reconnect errors continuously, about 0.8 GB a day in Log Analytics. Otherwise check `az containerapp logs show -n ca-<prefix>-litellm -g rg-<prefix>-enterprise`. |
| Revision fails with a Key Vault reference error | The role assignment was still propagating. Re-run the deploy. |
| Terraform reports that a resource `already exists` and must be imported | The resource exists outside Terraform state, for example from a Bicep deployment. Use `--engine bicep` or import it. The deploy already imports leftover diagnostic settings and retries. If a `diagnosticSettings` ID still fails, delete it with `az monitor diagnostic-settings delete --name <name> --resource <resource-id>` and re-run. |
| Terraform reports `Instance cannot be destroyed` | A protected resource is tainted after a failed create. See [Terraform and Bicep](#terraform-and-bicep). |
| `Cannot read Terraform state` | Your Storage Blob Data Contributor role on the state account has not propagated yet, or you lack it. Wait and re-run. If Azure sees you at a different address than the one in the message (VPN, proxy, split tunnel), re-run with `--state-client-ip <ipv4>`. |
| `Could not detect this machine's public IPv4 address` | `https://api.ipify.org` is blocked or returned something else. Re-run with `--state-client-ip <ipv4>`. |
| Storage reports `publicNetworkAccess: Disabled` on the state account | Azure Policy reset it after a write that did not keep `SecuredByPerimeter`. Re-run the preview or deploy; it restores the setting and the perimeter association. |
| Enrollment or inference fails with a GitHub error | Confirm the employee has a Copilot seat and that any GitHub organization IP allow list includes the egress IP. |
| `model_not_supported` from GitHub | The model is not enabled for that Copilot account. There is no fallback. |
| Employee setup reports a settings conflict | The script backs up Claude settings and replaces only the managed keys after explicit confirmation. |
