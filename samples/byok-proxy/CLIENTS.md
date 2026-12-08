# IDE client configuration

The [generic BYOK proxy](README.md) runs in **Azure Container Apps (ACA)** and forwards
OpenAI-compatible requests to a dedicated private APIM API. It is one client-neutral solution:
Visual Studio, IntelliJ and other compatible tools use the same endpoint and authentication
mechanics, not separate apps, API identities or IDE-specific runtime modes.

The generic ACA app and dedicated APIM API are deployed in both Commercial and Government test
pilots. The operator confirms native Visual Studio and IntelliJ basic chat on the new URLs in
both pilots; the recorded Government model profile is below. The remaining per-developer and
advanced workflow gates
are recorded in the [runtime acceptance checklist](CONTAINER-APPS.md#runtime-acceptance).
Basic-chat success is not acceptance of every model, Agent feature or new revision.

## Shared connection profile

| Provider setting | Value |
| --- | --- |
| Provider | OpenAI-compatible, or OpenAI with custom URL support |
| Base URL | The deployment's HTTPS `clientBaseUrl`, normally `https://<PROXY_HOST>/openai/v1` |
| API key | The developer's own APIM subscription key |
| Model | An approved deployment returned by `GET <clientBaseUrl>/models` |

Use the **proxy URL**, not APIM's `/byok-openai/v1` upstream URL or a Foundry account URL.
The provider must support a custom endpoint and the OpenAI operations used by its workflow.
Provider labels vary by IDE/version; there need not be a provider literally named
"OpenAI-compatible."

```text
IDE OpenAI-compatible provider: custom URL + developer APIM key
  -> private ACA HTTPS /openai/v1
  -> nginx/njs: select one credential, translate header to api-key, remove Authorization
  -> private APIM /byok-openai/v1
  -> existing approved model backend
```

An opaque API key sent as `Authorization: Bearer` is valid header presentation; it does not mean
the key is a JWT. APIM's native subscription validation expects `api-key`, which is why this
adapter exists. APIM, not the proxy, validates the key, attributes requests, enforces limits,
admits operations and authenticates to the backend.

Send **one credential source**. Do not add an `api-key` custom header alongside a provider's
default Authorization header. Never put a backend Foundry key in the IDE, share one developer
key across the fleet, or commit a real key in configuration examples.

Before setup, confirm private DNS, HTTPS certificate trust and reachability from the actual
developer network. A successful local `/healthz` probe does not prove APIM/backend connectivity.

## Visual Studio IDE 2026

The operator confirmed native OpenAI BYOM works on **18.10.3** using the test ACA proxy and
subsequently confirmed basic chat on the new generic URLs in both test pilots.
The successful Government GPT-5.6 native tool test used **18.10.3, build `10b2d303`**.
Its actual wire API still needs recording; a working model/provider does not establish the path.
Microsoft documents
[OpenAI custom URL support](https://devblogs.microsoft.com/visualstudio/unlocking-the-power-of-ai-for-every-developer-in-visual-studio-with-bring-your-own-model/).

1. In Chat's model picker, choose **Add a model** / **Manage models**, then
   **Add model provider**. Use the supported Agent experience for the installed build;
   preview labels can differ.
2. Select **OpenAI**, enable its custom URL, and enter the approved HTTPS `clientBaseUrl`.
3. Enter the developer's **APIM subscription key** in the API-key field.
4. Select an approved model from discovery and verify a new chat.
5. Test the actual Agent/tool workflow separately. Record IDE version, provider, model and
   protocol without keys, prompts or identifiable environment values.

Do not select Foundry or Azure OpenAI merely because the backend runs in Azure: that provider's
endpoint/authentication contract must match. The confirmed connection mechanism here is the
OpenAI provider's custom URL and API-key configuration.

The observed settings expose URL, API key and model, not an established custom-gateway
token-command or OAuth renewal hook. `Azure.Identity.VisualStudioCredential` obtaining tokens
for applications is a different capability, not evidence that native OpenAI BYOM invokes the
CLI credential helper.

## IntelliJ / JetBrains AI Assistant

1. Open **Settings > Tools > AI Assistant > Providers & API keys**.
2. Select **OpenAI-compatible**.
3. Enter the same HTTPS `clientBaseUrl` and the developer's **APIM subscription key**.
4. Choose **Test Connection**; the provider probes `GET <base>/models`.
5. Assign supported models, start a new chat and verify the intended tool/Agent workflow.

AI Assistant's native provider has URL/API-key fields and sends the key as Authorization Bearer.
No custom APIM header or client-specific APIM API is required when using the generic proxy.

### Model assignments and traffic

| Setting | Initial value |
| --- | --- |
| Core features | An explicit accepted chat deployment for the baseline; `OpenAIAPI/auto` requires enabled mini/full routing and client/protocol acceptance; validate the full deployment separately |
| Instant helpers | `OpenAIAPI/<MINI_DEPLOYMENT>` |
| Completion model | Unassigned/disabled unless an actual FIM-capable deployment is available |
| Tool calling | Off for the first single-turn baseline; enable only for accepted tool workflows |
| Context window | `64000` initially; increase only within accepted backend/context limits |

Under **Settings > Editor > General > Code Completion > Inline**, disable cloud language-model
inline completion or select a local-only option if no compatible FIM deployment exists.
Apply settings and start a new AI Chat; existing chats can retain model state.

Discovery during connection/settings/startup is normal. Core/helper/completion/tool loops can
produce several requests for one visible action; APIM does not duplicate them. Request metrics
include all inference calls, while auto-route metrics include only requests using model `auto`.
Use [byok-proxy-auto-route-decisions.kql](../../monitoring/kql/byok-proxy-auto-route-decisions.kql)
after ingestion and inspect metric sample totals (`ItemCount`), not row count.

### Responses stream compatibility

**Known blocker: JetBrains AI Assistant Responses stream completion for the observed GPT-5.6
workflow.** The matching upstream issue,
[LLM-30768](https://youtrack.jetbrains.com/issue/LLM-30768), was **Open** with no fixed version
listed when checked on 2026-10-12. This is a client/workflow limitation, not a verified blanket
statement that the model family is unsupported.

An HTTP 200 response that displays text and then fails on `[DONE]` is not completed client
acceptance. In IntelliJ IDEA 2026.2.3 / AI Assistant 262.10968.85, the operator observed
`OpenAILLMClient.executeResponsesStreaming` trying to decode `[DONE]` as a JSON
`OpenAIStreamEvent`. The same full-model test failed on both the former and replacement URLs;
this was not isolated to the proxy rename.

| Native client/model workflow | Evidence and status |
| --- | --- |
| Visual Studio 2026 OpenAI custom URL, new Government proxy | Operator-confirmed basic chat and successful GPT-5.6 native tool request on 18.10.3, build `10b2d303`; wire API not recorded |
| IntelliJ GPT-4.1-mini, new Government proxy | Operator-confirmed fresh basic chat with Core features and Instant helpers also on mini |
| IntelliJ GPT-5.1, new Government proxy | Operator-confirmed basic chat and successful native tool request on IDEA 2026.2.3 / AI Assistant 262.10968.223; wire API not recorded |
| IntelliJ observed GPT-5.6 Responses workflow | Blocked by terminal-marker decoding; compatible AI Assistant update did not resolve the retest |

The operator also confirmed IntelliJ basic chat on the new Commercial URL using a working model.
The exact Commercial client builds/model selections/wire APIs have not yet been recorded.
The successful native tool tests were Government-only. Commercial native tool testing is
not part of the owner-accepted implementation closure; further Commercial acceptance is skipped.
The earlier bounded Commercial runner evidence is retained, not expanded into native acceptance.
A checked Tool calling setting is not an executed tool round trip.
The recorded AI Assistant 262.10968.223 build supports the successful GPT-5.1 tool profile
but did not resolve the observed GPT-5.6 Responses retest. Do not conflate those model workflows
or infer an unrecorded working wire API from the failed workflow's exception.

In the tested Visual Studio experience, the picker lists only GPT-5.6 models while IntelliJ lists
older models too. This is an observed client discovery/picker difference, not proof of its filtering
mechanism or permission to change the gateway's shared model catalog.

For the working IntelliJ baseline, keep Core features and Instant helpers on the accepted mini
deployment and select an accepted foreground chat model. Do not use `auto` if it can route this
client to the blocked full-model workflow. Working older models suggest model-dependent client
protocol/decoder handling, but the successful native chats' wire APIs have not been established.

The operator confirmed basic chat on the new Government URL with `OpenAIAPI/gpt-4.1-mini`
assigned to both **Core features** and **Instant helpers**, and `gpt-4.1-mini` selected in a fresh
chat. HTTP/2 remained selected and Tool calling remained checked. This is a working client-profile
baseline, not proof of tool/Agent execution, the full model, or which wire API the successful chat
used.

Keeping Core features and Instant helpers on mini and changing only the selected model in a fresh
chat to the full deployment reproduced `[DONE]`. The operator also reports the same failure after
updating AI Assistant to compatible build `262.10968.223` and repeating that full-model test.
That compatible-plugin retest did not resolve this workflow.

A read-only capture explicitly calling Responses for both the full and mini deployments returned
HTTP 200 SSE over HTTP/2. Both streams contained typed JSON-object events ending with
`response.completed` / status `completed`, followed by a standalone non-JSON `[DONE]` data frame.
The marker is therefore not confined to the full model. The working native mini chat does not
establish which API or decoder path that IDE workflow used. This capture also does not isolate
whether the backend or native gateway processing produced the marker.

When isolating this error, keep the URL/key and working background assignments unchanged,
start a fresh chat, and change only its selected model. Record the actual request path if available.
Do not rotate keys, disable TLS verification, or remove `[DONE]` globally: Chat Completions relies
on that terminator. A newer plugin is not a verified fix until the failing workflow is retested.
Any protocol-scoped proxy normalization is a separate behavior change, not part of the naming refactor.

Bounded Government controls also observed `response.completed` followed by one `[DONE]` at
native APIM and ACA for both model roles. The marker is already present before the ACA proxy;
this is not a proxy-only terminal-marker change. Direct-backend controls were rejected with
HTTP 401, so they do not identify whether APIM or the backend produces the marker. Do not
change roles, use backend keys, or infer complete six-boundary capture/client acceptance from
the four successful observations.

Keep the GPT-5.6 IntelliJ workflow **blocked** in the client matrix. On 2026-10-13, the owner
accepted the generic implementation on the recorded Government functional evidence and skipped
further Commercial acceptance. Unmeasured native wire, per-developer and stream/context/
cancellation/revision checks moved to
deferred hardening #177;
they are not passed checks or customer-production certification. The upstream issue did not
cause that scope decision. Track the client defect separately in
known blocker #176.
Recovery requires
a fresh-chat retest on a recorded client/plugin build with unchanged URL/key and working background
assignments; record the selected model and actual request path without credentials or conversation
content. A release announcement alone is not a verified fix.

### Government legacy endpoint retirement

The old test app/API and ten individually approved APIM metadata artifacts were deleted with
absence receipts; clients must use the generic URL. There is no immediate old-URL rollback.
Final verification for #169 passed on 2026-10-14 with the owner's explicit test-only exception
for one additional missing generated secret named-value record. Its historical ownership remains
unproven; the original baseline and discrepancy are preserved, not rewritten as complete preservation.
The other 119 named-value metadata records, three shared logger metadata records, 32 protected
configurations, products/subscription metadata and existing APIM identity/backend grant match.
All 172 active configuration references resolve. Private local health returned HTTP 200 with exact
body `ok`; no secret value, new inference or restoration was used. These checks are not a new
native-client, telemetry, key-isolation or two-user acceptance test; unmeasured work stays in #177.

### Commercial gateway TLS blocker

The approved Commercial four-request gateway smoke
returned HTTP 502 at ACA for both model roles, while native APIM completed both with HTTP 200.
This is separate from the JetBrains Responses decoder issue and supersedes any assumption that
earlier operator-confirmed basic chat proves current Commercial runtime readiness.

Approved read-only diagnostics from the existing proxy verified the installed configuration
against source and reproduced `certificate chain too long` at nginx's default verification
depth of 1. Depth 2 verified the same gateway with the unchanged CA bundle and hostname/SNI
checks, without any model requests or live changes. The source now explicitly sets
`proxy_ssl_verify_depth 2`. The separately approved Commercial-only configuration revision
was deployed from `c5a564d` on 2026-10-13. Its active revision is Healthy/Running and receives
all traffic; mounted configuration and credential guard match source, local `/healthz`
returns 200, and upstream TLS verifies normally with the unchanged CA bundle and hostname/SNI.
Only the existing proxy and deployment records were updated; shared APIM, networking, image
and backend identity/RBAC were preserved. Government remains on `0c05d07`.
The fresh, separately approved gateway retest
passed all four controls on 2026-10-13: full/mini returned HTTP 200 at ACA over HTTP/2
and native APIM over HTTP/1.1, each with one completed frame followed by one `[DONE]`.
It used the existing CI `dev1` key, `store:false` and 128 output tokens per call; no backend
token or direct-backend inference was requested. The Commercial 502 is resolved for these
bounded controls. This is not native IDE decoder, two-user quota/attribution, timing/context/
cancellation or revision-draining acceptance. Further Commercial acceptance is skipped for
implementation closure; unmeasured checks remain in #177. Both four-request approvals are
consumed; additional model calls require a new bounded approval.
Track those gates in release acceptance #173.
Do not disable TLS verification or change keys to work around a certificate-chain depth limit.

### Read-only producer controls

Use the opt-in `diagnostic_mode: capture` mode of
[runner-ping.yml](../../.github/workflows/runner-ping.yml) on an existing, approved VNet-injected
ACA runner. It accepts runtime resource bindings and full/mini deployment names; none are committed.
The default runner-ping mode is unchanged. Explicit approval is required to run capture mode
and read the existing CI `dev1` subscription key.
For setup failures, separately approve `diagnostic_mode: management-only`. This records only
allowlisted read stages, exit codes and JSON kinds, and stops before CI-key retrieval,
backend-token acquisition or inference.
Its sanitized report also records private-endpoint configuration/address counts and
exact/wildcard hostname-match counts, never the names or addresses themselves. These observations
do not change address selection or bypass a failed private-address guard.

For a separately approved gateway-connectivity check, select `diagnostic_mode: gateway-smoke`.
It makes at most **four** `store:false` Responses requests, capped at 128 output tokens each:
full/mini at ACA and native APIM using the existing CI `dev1` key. The helper's `-GatewayOnly`
switch explicitly selects this scope and records `gatewayOnly: true`; it never acquires a
backend token or sends direct-backend inference. Default `capture` remains the six-boundary
producer control. A successful gateway smoke is not producer isolation, native IDE acceptance,
two-developer quota/attribution proof or measured streaming/context/cancellation/revision acceptance.
Read-only metadata setup, private ownership/TLS validation, lifecycle guards and sanitized
log retention are unchanged.

The [PowerShell helper](../../scripts/capture-byok-proxy-streams.ps1) and
[Bash wrapper](../../scripts/capture-byok-proxy-streams.sh) make at most six logical Responses
requests: full/mini at ACA, native APIM, and the existing backend. All use the same harmless prompt,
`store:false` and 128 output tokens. ACA/APIM use the same test key with their respective header
placement; the backend uses only the runner's existing Entra permissions, never that key.
Owned private addresses are verified from ARM, retaining the original TLS hostname and normal
certificate verification. Private endpoint addresses come from their attached network interface,
with endpoint/interface ownership and one private IPv4 address verified; optional DNS metadata
is not an address source. When an interface serves multiple hostnames, select only the one
assigned address matching the verified destination hostname; ambiguous matches still fail.
An interface with no hostname match must have one unambiguous private IPv4 address.
Native APIM uses the proxy's HTTP/1.1 upstream contract; the direct
backend uses the live forwarding policy's HTTP version, not a client-compatibility downgrade.

Only allowlisted HTTP/SSE metadata is emitted between `BYOK_STREAM_CONTROL_REPORT_BEGIN` and
`BYOK_STREAM_CONTROL_REPORT_END` in the job log, including event order and terminal markers.
The same JSON is saved at the helper's output path. No Actions artifact upload is required:
an exhausted shared artifact quota must not discard failed-control evidence.
Denied authentication, incomplete streams, invalid bindings or connectivity failures make the
capture fail while preserving available sanitized evidence. The helper never grants roles,
relaxes isolation, disables token governance or provisions resources. The report is not a latency
measurement, exact IDE request reproduction or native-client acceptance.

## Other OpenAI-compatible clients

Compatible plugins and tools, including Continue and ProxyAI, use the same connection profile.
Select their custom OpenAI-compatible endpoint configuration, enter the proxy HTTPS URL and
the developer's APIM key, and choose a supported model. UI labels and configuration formats
vary by version; verify the actual request protocol and credential placement.

For Continue versions using a `config.json` models array, an entry has this shape:

```json
{
  "title": "Private BYOK",
  "provider": "openai",
  "model": "<MODEL_DEPLOYMENT>",
  "apiBase": "https://<PROXY_HOST>/openai/v1",
  "apiKey": "<APIM_SUBSCRIPTION_KEY>"
}
```

This uses the provider's normal Authorization header. Do **not** copy an old direct-APIM
`requestOptions.headers.api-key` override into this profile. Use IDE secret storage or a
supported local credential mechanism, not a real key in checked-in JSON.

If a plugin asks for an origin plus an operation path rather than a base URL, use
`https://<PROXY_HOST>` and `/openai/v1/chat/completions` for Chat Completions under the default
contract. Do not duplicate `/v1` or use the upstream `/byok-openai` prefix.
Discovery, Responses, streaming and tools must each be supported by the selected client/model;
successful model discovery alone is not compatibility proof.

## Connection smoke test

Run from the same private network as the IDE with certificate verification enabled.
Supply `BYOK_PROXY_API_KEY` securely in the local process environment before running;
do not paste a real key into the script, shell history, chat or logs.

```powershell
$base = 'https://<PROXY_HOST>/openai/v1'
if (-not $env:BYOK_PROXY_API_KEY) {
    throw 'Set BYOK_PROXY_API_KEY securely in the process environment first.'
}
$headers = @{ Authorization = 'Bearer ' + $env:BYOK_PROXY_API_KEY }
Invoke-RestMethod -Uri "$base/models" -Headers $headers
$body = @{
    model = '<MODEL_DEPLOYMENT>'
    messages = @(@{ role = 'user'; content = 'Say hello in five words.' })
} | ConvertTo-Json -Depth 4
Invoke-RestMethod -Uri "$base/chat/completions" -Method Post `
    -Headers $headers -ContentType 'application/json' -Body $body
```

This checks discovery and a basic request, not IDE Agent/tools, incremental SSE, cancellation,
long reasoning gaps, maximum context or revision draining. Complete those checks with the
actual clients in the [ACA runbook](CONTAINER-APPS.md#runtime-acceptance).

## Credential refresh and separate CLI/ACP integrations

Native OpenAI-compatible IDE profiles remain **per-developer subscription-key** clients.
A token pasted into a static API-key field expires; the proxy neither mints, validates nor
renews JWTs. Shared APIM JWT admission requires its own approved rollout and does not make a
native provider renewable. See the [authentication experience matrix](../../docs/authentication-experience.md).

Copilot CLI and VS Code Custom Endpoint retain their existing direct APIM paths. The
configured CLI credential command is a separate renewable-JWT mechanism, not another hosting
option for this proxy.

For an explicit CLI process in an IDE terminal, or JetBrains' custom ACP agent:

1. Install the native Copilot CLI and PowerShell 7.4+.
2. Copy [cli-agent.example.json](cli-agent.example.json) to the ignored `cli-agent.local.json`.
   Configure the absolute native executable, direct gateway base ending in `/openai`, model,
   workspace and existing cloud-pinned Azure CLI cache. The profile contains no key or token.
3. Complete delegated sign-in in that cache outside the IDE. Pin cloud, tenant and signed-in
   account; the launcher never signs in or silently changes users.
4. Validate from the repository root without launching the CLI or making an Azure request:

   ```powershell
   .\scripts\start-copilot-agent.ps1 -ConfigFile .\samples\byok-proxy\cli-agent.local.json -ValidateOnly
   ```

   Use `-Mode terminal` for the integrated terminal. The paired
   [Bash launcher](../../scripts/start-copilot-agent.sh) accepts the same profile.

For JetBrains ACP, use **AI Chat > ... > Add Custom Agent** and register the pinned
[PowerShell launcher](../../scripts/start-copilot-agent.ps1), not the built-in
language-server-backed Copilot entry:

```json
{
  "default_mcp_settings": {},
  "agent_servers": {
    "BYOK Copilot (gateway)": {
      "command": "C:\\Program Files\\PowerShell\\7\\pwsh.exe",
      "args": [
        "-NoLogo", "-NoProfile", "-NonInteractive", "-File",
        "C:\\<REPOSITORY>\\scripts\\start-copilot-agent.ps1",
        "-ConfigFile", "C:\\<LOCAL_CONFIG>\\cli-agent.local.json", "-Mode", "acp"
      ],
      "env": {}
    }
  }
}
```

The launcher uses Responses, one credential command and protocol-only ACP stdout. Use equivalent
absolute paths on Linux/macOS. Native CLI 1.0.85 passed independent ACP/real-expiry and pinned
launcher HTTPS tests. Validate editor launch, same-session renewal and failure/recovery in the
target client environment; see the [authentication experience matrix](../../docs/authentication-experience.md)
and [ACP reproducer](../../scripts/acp-byok-repro.mjs).
JetBrains' [custom ACP documentation](https://www.jetbrains.com/help/ai-assistant/acp.html#add-custom-agent)
describes agent registration. Selecting an agent named Copilot does not prove this CLI/helper
is in use, and this separate path does not change native provider key settings.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Missing subscription key / `401` | Use the proxy URL and one credential source; verify the developer subscription, scope and key rotation. Do not substitute a backend key. |
| `404` | Confirm the configured client prefix and `/v1`; do not use APIM's upstream prefix or assume unsupported operations exist. |
| `502` | Inspect private APIM reachability, current private gateway IP, Host/SNI, CA trust and certificate-chain depth. Confirm the explicit depth-2 source setting is deployed; never disable TLS verification. |
| DNS or HTTPS timeout | Check private DNS, approved network/VPN path and ACA environment ingress. Do not configure a replica IP directly. |
| Discovery works but tools fail | Verify client/model protocol and tool support separately. A models list is not Agent acceptance. |
| Stream stalls or ends early | Measure delayed first token, idle gaps and ingress/APIM limits using the runtime checklist; nginx timeout is not a platform override. |
