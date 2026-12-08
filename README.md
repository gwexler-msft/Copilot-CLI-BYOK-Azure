# GitHub Copilot CLI BYOK → Private Azure OpenAI (Commercial + Government)

Routes the developer's Copilot dev surfaces — **GitHub Copilot CLI** and **VS Code 1.122+
Copilot Chat** (Custom Endpoint provider) — to a **customer-owned, private Azure OpenAI /
Microsoft Foundry** account through an internal-VNet APIM gateway. Native IDE providers,
including **Visual Studio IDE 2026** and **IntelliJ**, can use the client-neutral
[ACA-hosted BYOK proxy](samples/byok-proxy/README.md) with an OpenAI-compatible custom URL and
per-developer APIM API key. Inference traffic never leaves your tenant.

Based on the customer architecture whitepaper *"Architecture Reference - GitHub Copilot
BYOK with Azure"* (Parsons), reality-checked against shipping `gh copilot-cli` v1.0.x
and the VS Code 1.122 Custom Endpoint provider.

## What you get

| Layer | Component |
|---|---|
| Identity | Entra app registration `copilot-byok-gateway` exposing scope `cli.invoke`; Azure CLI is pre-authorized so devs get a silent token. |
| Network | VNet `10.0.0.0/16` with subnets for APIM, Private Endpoints, the VPN gateway, and a reserved DNS-inbound subnet. |
| Gateway | APIM Developer SKU in **internal VNet** mode, running as an **Azure API Management AI gateway** (GenAI policies) with a **system-assigned managed identity**. Policy validates the dev's credential, applies **token-rate limiting** + emits **per-developer token metrics**, strips inbound creds, **load-balances/routes** to the model backend, and reauthenticates to AOAI/Foundry with MI. |
| Inference | Microsoft Foundry account, `publicNetworkAccess=Disabled`, `disableLocalAuth=true`, **Private Endpoint only**, with GPT-5.6 Sol (primary), Luna (auto cheap tier), and Terra (explicit) deployments on DataZoneStandard. |
| Access | Point-to-Site VPN gateway (OpenVPN protocol) so pilot devs can hit the private APIM from their laptops. |
| Observability | Log Analytics workspace, Application Insights, ready-made KQL queries for tokens-per-dev, tokens-per-model, and throttle-hits-per-dev (all fed by the AI gateway's `emit-metric` token telemetry). |

> **This gateway _is_ an Azure API Management AI gateway.** Azure API Management's *AI gateway*
> is **not a separate product or a v2-tier feature** — Microsoft documents it as applying to
> **all API Management tiers** ([genai-gateway-capabilities](https://learn.microsoft.com/en-us/azure/api-management/genai-gateway-capabilities)).
> It's the set of GenAI policies (token limits, token-metric emission, content safety,
> backend load balancing, semantic caching) layered on the normal API gateway, and this project
> is **built around them**: the policy applies the official `azure-openai-token-limit` AI-cost
> guard, emits per-developer token metrics, and load-balances/routes across model backends. The
> **classic Developer SKU** is deliberate — the APIM **v2 tiers (Basic/Standard/Premium v2) are
> not available in Azure Government** today
> ([v2 region availability](https://learn.microsoft.com/en-us/azure/api-management/api-management-region-availability)),
> so Gov uses the classic tiers, which support the same AI-gateway policies. The only v2-only
> AI extras (the Anthropic Messages schema, some portal import wizards, the Foundry-embedded
> gateway preview) aren't needed for an OpenAI-schema Copilot-CLI BYOK gateway. See
> [architecture.md → APIM as the AI gateway](docs/architecture.md#apim-as-the-ai-gateway-and-why-the-classic-developer-sku).

## Two clouds, one template

Cloud-specific values are parameterized:

| Param | Commercial default | Government default |
|---|---|---|
| `cloudEnv` | `AzureCloud` | `AzureUSGovernment` |
| `aoaiDnsZone` | `privatelink.openai.azure.com` | `privatelink.openai.azure.us` |
| `entraOpenIdConfig` | `https://login.microsoftonline.com/{tid}/v2.0/.well-known/openid-configuration` | `https://login.microsoftonline.us/{tid}/v2.0/.well-known/openid-configuration` |
| `aoaiAudience` | `https://cognitiveservices.azure.com` | `https://cognitiveservices.azure.us` |

First pilot targets **`usgovvirginia`** in your Azure Government tenant.

To deploy, copy the parameters profile that matches your cloud and fill in the
`<PLACEHOLDER>` values: `infra/main.parameters.gov.example.json` (Government, the default) or
`infra/main.parameters.commercial.example.json` (Commercial). See
[docs/architecture.md](docs/architecture.md#cloud-parameterization) for the full endpoint
matrix and the Commercial-only `services.ai` private-DNS-zone caveat.

> **Reusing this for another account / Gov BYOK engagement?** Read
> [docs/lessons-learned.md](docs/lessons-learned.md) first — a delivery playbook of the
> non-obvious gaps (wizard APIM policy fixes, managed-identity backend auth, the Gov
> `api-version`/Responses interplay, per-subscription-key telemetry KQL) so you can
> configure-and-deploy instead of rebuilding.

> **Running a deployed gateway?** [docs/operations-runbook.md](docs/operations-runbook.md) is
> the Day-2 ops guide — symptom-indexed incident playbook, onboarding/key rotation, limit
> tuning, and telemetry health checks for the infra/on-call team.

> **Uniform authentication target?** [docs/authentication-experience.md](docs/authentication-experience.md)
> documents one managed Okta sign-in with renewable JWTs, the client/OS scenario matrix and a
> realistic proposed Authentication Phase 1. No developer-facing key workflow is part of that target.
>
> **Existing key-based self-service?** [docs/register-app-runbook.md](docs/register-app-runbook.md)
> covers the opt-in compatibility portal (`deployRegisterApp=true`) — existing key users provision
> their per-developer APIM key/config. It is not the new cohort's Okta/JWT onboarding path.

## Repo layout

```
docs/                             Architecture, deployment guide, operations, GitHub egress allowlist
infra/main.bicep                  Subscription-scope entry point
infra/modules/*.bicep             Network / APIM / AOAI / observability / RBAC / API+policy
policies/byok-*.xml               Canonical APIM sources (key/JWT/shared modes rendered by Bicep)
samples/vscode/                   VS Code 1.122 Custom Endpoint registration JSON
samples/byok-proxy/               Generic private ACA-hosted OpenAI-compatible proxy forwarding to APIM
samples/byok-proxy/CLIENTS.md     IDE connection profiles (Visual Studio, IntelliJ and compatible tools)
scripts/                          One-time setup-entra + per-developer wrapper
monitoring/kql/*.kql              Workbook queries
```

See [policy authoring and authentication rendering](policies/README.md) before changing policies.

## Status

The repository includes static validation, deployment guidance, and an optional
ACA-hosted proxy. See the [ACA runbook](samples/byok-proxy/CONTAINER-APPS.md) and
[deployment guide](docs/deployment-guide.md) for the recommended run order.

**`azd` is the primary deploy path** — `azure.yaml` wires `azd` to the
subscription-scope `infra/main` template (`azd provision`; no `services:` block, so
`azd up` == `azd provision`). Requires `azd` >= 1.25.4, Azure CLI >= 2.60, Bicep >= 0.30,
PowerShell 7+ (see *Required tools* in the deployment guide). **Commercial** is `azd`'s
default cloud; **Gov** tenants must first run `azd config set cloud.name AzureUSGovernment`
(global — it selects the AAD login authority) **then** `azd auth login`, otherwise
provisioning fails with `AADSTS90051: Invalid national Cloud ID (2)`. Raw
`az deployment sub create` against the same template remains available as an alternative.

## Client surfaces

Clients must support the endpoint's wire format and credential header. CLI and VS Code remain
first-class direct clients; static-key OpenAI-compatible providers can use the optional generic proxy:

> **Authentication:** fresh-deployment profiles select subscription keys by default. The
> same endpoint also supports an explicitly enabled Entra JWT route, while direct Okta is an
> opt-in integration. See [the authentication experience matrix](docs/authentication-experience.md)
> for supported compatibility and rollout considerations.

| Client | Path it hits | Credential it sends | Notes |
|---|---|---|---|
| **GitHub Copilot CLI** (BYOK `azure` provider) | `/openai/v1/responses` or `/openai/v1/chat/completions` | `api-key`: key by default, or gateway access JWT on an explicitly enabled route | Renewable mode uses a pinned credential command. See [the authentication experience matrix](docs/authentication-experience.md). |
| **VS Code 1.122+** "Custom Endpoint" provider | `POST /openai/v1/chat/completions` and/or `POST /openai/v1/responses` on either API | APIM subscription key via the provider `apiKey` + a `?_vscodeauth=openai.azure` url param (makes VS Code send it as `api-key`; see issue #96); BYOK doesn't require GitHub sign-in | Set `apiType: chat-completions` or `apiType: responses` per model; `reasoningEffortFormat` follows the apiType. Ready-made model registration JSON in [`samples/vscode/`](samples/vscode/). See [docs/deployment-guide.md → Option C: VS Code Custom Endpoint](docs/deployment-guide.md#option-c--vs-code-via-custom-endpoint-byok-provider). |
| **VS Code native Chat through the interactive CLI** (proposed ACP extension) | The existing CLI provider route; VS Code reaches the CLI through authenticated localhost ACP | No model credential in VS Code; the CLI uses its existing renewable Entra/Okta credential command | One shared interactive CLI conversation, history, tool loop, and permission model. Design approved; implementation and live Government qualification are not yet shipped. See [the architecture and phased plan](docs/vscode-acp-extension.md). |
| **Visual Studio IDE 2026 OpenAI / IntelliJ AI Assistant / compatible tools** | Private ACA HTTPS `/openai/v1`, mapped to APIM `/byok-openai/v1` | Per-developer APIM subscription key presented as Authorization Bearer; proxy translates to `api-key` | [Generic BYOK proxy](samples/byok-proxy/README.md) and [IDE connection profiles](samples/byok-proxy/CLIENTS.md). Existing test ACA hosting worked with both IDEs; updated endpoint/configuration acceptance and approved retirement remain separate gates. No native JWT minting/renewal is added. |

Both APIs expose both routes (the policy rewrites `/openai/v1/responses` to the
account-root, versionless `/openai/v1/responses` data-plane path; chat-completions stays
deployment-scoped). Token metrics (`Prompt Tokens` / `Completion Tokens` / `Total Tokens`,
from APIM's built-in `llm-emit-token-metric`) emit for both surfaces, and for streamed as
well as non-streamed responses.

> **Model discovery** (`#61`). `GET /v1/models` is an operation on the foundry inference API
> at `https://<apim>/openai/v1/models`, reachable by any valid inference key (model names
> aren't sensitive, and OpenAI-compatible IDE clients must list models to connect). It returns
> the live Foundry deployments reshaped to the OpenAI shape with the `auto` sentinel first. The
> former dedicated `copilot-byok-discovery` API + `byok-discovery` product were consolidated
> away. See
> [docs/architecture.md → Model discovery](docs/architecture.md#model-discovery--the-v1models-operation-on-the-foundry-api-61).

> **Existing key-based self-service** (`#64`). The opt-in Entra-authenticated portal provisions
> a per-developer APIM subscription and client config. This remains a compatibility path, not
> uniform Okta/JWT onboarding. See [the portal runbook](docs/register-app-runbook.md) for existing
> key users and [the experience matrix](docs/authentication-experience.md) for the new target.

> **Auto model-selection comes in two flavors** (`#73`). Send **`model: auto`** to use the
> **free, in-policy APIM router** (coding-signal + length heuristic, optional classifier — already
> built), or opt in to Microsoft's **managed Foundry Model Router** (`deployModelRouter=true` in
> Commercial, `#76`) and send **`model: model-router`** for a single `model-router` deployment
> that picks the underlying model itself (router fee plus model usage). The Commercial dev
> profile enables this for controlled testing; Commercial pilot and Government remain opt-out by
> default because Model Router is currently unavailable in Government. Both selectors are chosen
> purely by the `model` value the client sends — no client code change. See
> [docs/architecture.md → Foundry Model Router vs the free APIM router](docs/architecture.md#foundry-model-router-vs-the-free-apim-router-opt-in-76).

> **AI tooling (MCP servers) is a separate plane** (`#74`). Model Context Protocol tool traffic
> does **not** flow through the model gateway by default. The repo ships GitHub's remote MCP in
> [`.vscode/mcp.json`](.vscode/mcp.json) (an egress decision); private/Gov deployments can also
> route tools through APIM as an **MCP broker** (same Entra/subkey auth, rate-limit, and App
> Insights telemetry — on the classic Developer SKU) or host MCP servers in-VNet behind a Private
> Endpoint. See [docs/architecture.md → AI tooling (MCP servers)](docs/architecture.md#ai-tooling-mcp-servers-in-the-byok-landscape).

## Known shipping limitations of Copilot CLI BYOK

- `COPILOT_PROVIDER_TYPE=azure` may hardcode an `api-version` ([copilot-cli#3208](https://github.com/github/copilot-cli/issues/3208)). The APIM policy *injects* `api-version` if missing and tolerates whatever the CLI sends.
- CLI now documents `COPILOT_PROVIDER_HEADERS` and, in 1.0.85, `COPILOT_PROVIDER_API_KEY_COMMAND`; open issue states alone do not establish shipping capability.
- The wrappers integrate renewable Entra and opt-in Okta credential commands. Validate the
  client, operating-system and editor combination in the target environment. See
  [the authentication experience matrix](docs/authentication-experience.md).
