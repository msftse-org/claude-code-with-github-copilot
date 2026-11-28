# Run the gateway locally (evaluation)

This kit runs the enterprise gateway on one Mac with Docker. It uses the same
signed LiteLLM image, environment, config file and
[Anthropic routing hook](../../infra/litellm) as
[`infra/terraform/container_apps.tf`](../../infra/terraform/container_apps.tf).
Employees reach it at `https://localhost:4443` with the normal setup file. It
holds no secrets: you generate them into a private directory outside the
repository.

Use it to try the solution or test a LiteLLM upgrade. It is not a production
deployment.

| | Azure | This kit |
|---|---|---|
| TLS | Container Apps ingress | LiteLLM itself, using a CA that is valid only for `localhost` and trusted in your login keychain |
| Scale and probes | 2–10 replicas, health probes | One container |
| PostgreSQL | Zone-redundant Flexible Server, backups | `postgres:16` in Docker, a named volume |
| Secrets | Key Vault | `secrets.json` and two env files, readable only by you |
| Network | VNet, NAT gateway, private endpoints | `127.0.0.1` only |

## Prerequisites

- Docker Desktop
- Node.js 24 and `npm ci` in this repository
- OpenSSL 3 or later (`brew install openssl`); the TLS steps use `-addext`
- A GitHub account with a Copilot seat, for each employee you enroll

Run every command from the repository root.

## 1. Create the private directory

The LiteLLM image runs as uid 65532. The mounted folders must therefore be
world-readable, so the parent directory is what keeps them private.

```bash
export G=~/.config/ccgc/local-gateway
install -d -m 700 "$G"
install -d -m 755 "$G/litellm" "$G/github-copilot" "$G/tls"
install -m 644 deploy/local/compose.yaml "$G/"
install -m 644 infra/litellm/config.yaml infra/litellm/ccgc_anthropic_routing.py "$G/litellm/"
```

## 2. Generate secrets and the Copilot placeholder

This uses the same generator as `deploy.mjs` and the public placeholder token
from [`infra/solution.json`](../../infra/solution.json). It refuses to
overwrite an existing `secrets.json`.

```bash
node --input-type=module -e '
import { writeFileSync } from "node:fs";
import { generateSecrets } from "./scripts/deploy.mjs";
import settings from "./infra/solution.json" with { type: "json" };
const dir = process.env.G;
const secrets = generateSecrets();
const password = encodeURIComponent(secrets.postgresAdminPassword);
const write = (name, text, mode) => writeFileSync(`${dir}/${name}`, text, { mode, flag: "wx" });
write("secrets.json", `${JSON.stringify(secrets, null, 2)}\n`, 0o600);
write("postgres.env", `POSTGRES_USER=litellm\nPOSTGRES_DB=litellm\nPOSTGRES_PASSWORD=${secrets.postgresAdminPassword}\n`, 0o600);
write("litellm.env", `DATABASE_URL=postgresql://litellm:${password}@postgres:5432/litellm\nLITELLM_MASTER_KEY=${secrets.litellmMasterKey}\nLITELLM_SALT_KEY=${secrets.litellmSaltKey}\n`, 0o600);
write("github-copilot/api-key.json", settings.litellm.copilotPlaceholderToken, 0o644);
'
```

Keep `secrets.json`: the salt key encrypts the employees' Copilot connections
in PostgreSQL.

## 3. Create a localhost-only certificate

Claude Code trusts only *CA* certificates from the macOS keychain, not a
trusted server certificate. So create a CA that name constraints limit to
`localhost`, sign the server certificate with it, trust the CA, and delete
the CA key. Do not add an IP address to the server certificate: Claude Code
rejects it.

```bash
cd "$G/tls"
openssl ecparam -name prime256v1 -genkey -noout -out ca-key.pem
openssl req -x509 -new -key ca-key.pem -sha256 -days 397 \
  -subj "/O=CCGC local gateway/CN=CCGC local gateway CA (localhost only)" \
  -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -addext "nameConstraints=critical,permitted;DNS:localhost,permitted;IP:127.0.0.1/255.255.255.255" \
  -out ca.pem
openssl ecparam -name prime256v1 -genkey -noout -out key.pem
openssl req -new -key key.pem -subj "/O=CCGC local gateway/CN=localhost" -out server.csr
printf '%s\n' 'basicConstraints=critical,CA:FALSE' 'keyUsage=critical,digitalSignature' \
  'extendedKeyUsage=serverAuth' 'subjectAltName=DNS:localhost' > server.ext
openssl x509 -req -in server.csr -CA ca.pem -CAkey ca-key.pem -set_serial "0x$(openssl rand -hex 16)" \
  -days 397 -sha256 -extfile server.ext -out server.pem
cat server.pem ca.pem > cert.pem
rm ca-key.pem server.csr server.ext server.pem
chmod 644 ca.pem cert.pem key.pem
security add-trusted-cert -r trustRoot -p ssl -k ~/Library/Keychains/login.keychain-db ca.pem
cd -
```

macOS asks for your password to trust the CA.

## 4. Start the gateway

```bash
(cd "$G" && docker compose up -d)
until curl -fsS https://localhost:4443/health/readiness >/dev/null; do sleep 5; done
```

The first start applies the database migrations and takes about a minute.

## 5. Register the Copilot models

`bootstrapLiteLLM` is the same step `deploy.mjs` runs after an Azure
deployment. Set `anthropicRoutes` to `true` to create the `ccgc-anthropic/*`
routes for [optional Anthropic routing](../../README.md#optional-anthropic-routing).

```bash
node --use-system-ca --input-type=module -e '
import { readFileSync } from "node:fs";
import { bootstrapLiteLLM } from "./scripts/litellm-bootstrap.mjs";
const { litellmMasterKey } = JSON.parse(readFileSync(`${process.env.G}/secrets.json`, "utf8"));
console.log(await bootstrapLiteLLM({
  litellmUrl: "https://localhost:4443",
  masterKey: litellmMasterKey,
  storePromptsInSpendLogs: false,
  anthropicRoutes: false,
}));
'
```

## 6. Enroll an employee

```bash
node --use-system-ca scripts/employee-access.mjs enroll <github-login> \
  --secrets-file "$G/secrets.json" --gateway https://localhost:4443 \
  --installer "$G/ccgc-enterprise-setup.command"
```

Add `--anthropic-routing` when the routes exist. Enroll prints the employee's
key once; the employee runs the setup file and pastes it, as in the
[Mac guide](../../docs/mac/README.md).

## Stop or remove

```bash
(cd "$G" && docker compose down)      # stop; keeps the database
(cd "$G" && docker compose down -v)   # stop and delete the database
security delete-certificate -c "CCGC local gateway CA (localhost only)" ~/Library/Keychains/login.keychain-db
```

To roll back the employee's Mac, use the backups that setup made of
`~/.claude/settings.json` and Claude Desktop's configuration.
