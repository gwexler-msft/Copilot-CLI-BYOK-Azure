# R0.2: inference submission and file-context telemetry

## Minimal support and deployment boundary

This opt-in feature instruments the existing Foundry inference API, for native keys,
Entra JWTs and Okta JWTs using that API. It does not change authentication, model
routing, individual limits, monthly pools, request contents or streaming responses.
It does not instrument local IDE/CLI activity.

Generic deployments default `promptTelemetryEnabled` to **false**. Source availability
is not proof of production activation or ingested measurements. Prepare the exact
policy review below and obtain approval before any existing-policy update.

| Signal | Supported now | Not established by it |
|---|---|---|
| Dispatch started | One counter when APIM starts the first backend forwarding attempt after inbound gates | Delivery to Foundry, backend acceptance or completion |
| Upstream accepted | One counter for a final upstream HTTP 2xx after forwarding | Successful full generation, completed SSE delivery, a safe/content-filter-free answer or successful background work |
| Gateway attachment | Bounded recognition of structured file/image parts or references in the current serialized request | A new file-picker action, a successful upload/download, decoded file contents or files inherited from server-side history |
| Client file context | Optional, untrusted per-request metadata from a client that knows what it serialized | Server-verified file provenance, authorization, DLP evidence or automatic stock-client instrumentation |

One user prompt can cause several inference requests through tool/agent loops.
Client retries are new requests. Neither metric counts unique user prompts, users,
files or uploads. Repeated history attachments count again when serialized again.

## Counters and dimensions

Namespace: `copilot.byok.prompt`.

- `copilot_byok_inference_dispatched`: dispatch is **marked** immediately before the
  first `forward-request`, inside the existing retry policy. The metric is emitted
  from outbound or on-error, once, only if forwarding started. Separate markers
  prevent retry duplicates and double emission if outbound later enters on-error.
- `copilot_byok_inference_accepted`: emitted at the start of outbound processing
  only when forwarding was started and the final upstream status is 200-299.
  It does not inspect or buffer a response body.

Both counters use only:

| Dimension | Values / source |
|---|---|
| `tier` | Existing trusted native/JWT tier observation, restricted to the reviewed catalog; anything else is `__unattributed__` |
| `gateway_attachment` | `present`, `absent`, `unknown` |
| `client_file_context` | `present`, `absent`, `unknown`; a client claim, not an authenticated entitlement |

The current 41-tier catalog plus the unattributed bucket has a conservative budget
of `42 x 3 x 3 x 2 = 756` series across both metric names. At most 50 configured tiers
are accepted; do not add identity, model, filename, path, request-ID or arbitrary
header dimensions. APIM limits each dimension to 100 values and a namespace to
1,000 active series; other instances in the same regional subscription can contribute.
Review that shared budget before enabling this namespace elsewhere.

The existing inbound request and tier-admission metrics remain unchanged. Neither
proves upstream acceptance, and subtracting unrelated counters is not a reliable
blocked-request count.

## Which requests are covered

Included operations are POST Chat Completions, Completions and Responses, including
the existing deployment-scoped Chat/Completions aliases.

Excluded: embeddings, model listing, stored-response GET/delete/cancel/input-items,
unknown operations and internal classifier `send-request` calls. The counters describe
the selected model backend behind the Foundry API; existing AOAI/commercial routing
overrides are not changed or separately dimensioned. Other APIs are not instrumented.

Expected behavior, subject to metric delivery:

| Outcome | Dispatched | Accepted |
|---|---:|---:|
| Authentication, membership, quota, capability or backend-credential gate rejects before forwarding | 0 | 0 |
| Upstream 400/401/403/429/5xx | 1 | 0 |
| Transport failure after forwarding starts | 1 | 0 |
| Upstream 2xx, including the start of an SSE response | 1 | 1 |
| Internal 429/5xx retries followed by 2xx | 1 | 1 |
| Discovery or stored-response helper returns 200 | 0 | 0 |

Custom metrics are aggregated, delayed, best-effort telemetry, not an exactly-once
audit, accounting ledger or client-visible per-prompt receipt.
This managed gateway rejects metric emission in the backend retry, so dispatch
measurement is deferred to response/error processing. Its metric timestamp is not
the precise dispatch instant; a hung request is not counted until a response/error
path runs, and a request that never reaches either path can be unobserved.
The [policy reference](https://learn.microsoft.com/azure/api-management/emit-metric-policy)
lists backend support generally; that did not establish support inside this
gateway's retry block. The published layout must be verified on the actual service.

## Gateway attachment observation

The observer reads a preserved copy of the request without changing it. It recognizes:

- Chat message `content` parts with `type: "image_url"` and a nonempty URL, or
  `type: "file"` with a nonempty file ID/data/URL in its file object.
- Responses message content with `type: "input_image"` or `type: "input_file"` and
  a nonempty image URL, file ID, file data or file URL as applicable.
- The same supported structured parts in Responses `function_call_output.output`.
- Ordinary text/refusal content, reasoning/function-call items and supported legacy
  completion strings/flat string or token-ID arrays as having no structured attachment.

`present` means a recognized structured part/reference was observed; the gateway
does not fetch URLs, look up file IDs, decode base64 or verify model-specific support.
The upstream endpoint still owns request validation and may reject that request.

`absent` means no structured attachment was observed in a supported inspected shape.
It **does not** mean no file content reached the model: a client can serialize source
files as ordinary text, or Foundry can reuse earlier server-side context.

Unknown JSON shapes, unsupported content such as audio/video parts, malformed JSON,
inspection beyond **1,048,576 UTF-16 code units**, or more than **1,024 combined
message/content-part inspection units** produce `unknown`, not `absent`.
These are telemetry inspection budgets, not new request-size or content gates.
Each unknown observation emits a fixed diagnostic and one bounded reason code;
no payload or exception text is logged. The JSON-parser catch checks its library
source and immediately rethrows unrelated exceptions. It does not use a catch
filter, which this gateway's expression parser rejects.

## Optional client signal: minimal CLI / VS Code support

| Client | Gateway metrics and structured observation | Local/workspace file context |
|---|---|---|
| Stock Copilot CLI with current setup | Available when its inference requests use this API | `unknown`; no client instrumentation is installed |
| Stock VS Code with current custom endpoint setup | Available when its inference requests use this API | `unknown`; no client instrumentation is installed |
| A supported instrumented client/provider | Same gateway support | May report the contract below when it knows what the actual request contains |

The optional request header is `x-byok-client-file-context`, with exactly one,
case-sensitive value: `present`, `absent` or `unknown`.

- Missing header: `unknown`, not an error and never `absent`.
- Duplicate, comma-joined, empty or unrecognized value: `unknown` plus a fixed error
  diagnostic; the supplied value is not logged.
- It is consumed and removed on the instrumented API inference path, including
  excluded embeddings on that path, before forwarding. Do not configure it globally
  on discovery/stored-response helpers that bypass this API policy.
- It changes telemetry only. It cannot select a tier, bypass a gate or change billing.

Do not set a static `present`/`absent` header in a launcher or endpoint configuration:
that cannot accurately describe dynamic file context. A file-reading tool event,
filename in a prompt or attachment button click alone does not prove what a later
request serialized after truncation/compaction.

Accurate reporting for both stock Copilot CLI and VS Code remains a separate
capability/integration gate: first establish a supported per-request hook/provider
that can observe request assembly, then test included versus omitted file context.
This minimal delivery provides the receiving contract, **not that integration**.
It does not add `/v1/files`, uploads, malware scanning or file support to a model.

## Privacy and reporting

No prompt text, file contents/names/paths/URLs/IDs, header values, credentials,
principal IDs or response bodies are added to the new metrics/traces. Existing
zero-byte body logging stays unchanged.

This adds operator queries, not a published Workbook, scheduled report or notification
channel; those remain separate roadmap items.

## Prepare, approve and verify

Use the solution-local tools in the same PowerShell process:

```powershell
& .\scripts\Use-LocalTools.ps1
$package = Join-Path $PWD ('.tools\production\prompt-telemetry-' + [guid]::NewGuid().ToString('N'))
& .\scripts\prepare-apim-prompt-telemetry.ps1 `
  -CloudName AzureUSGovernment `
  -SubscriptionId '<subscription-guid>' `
  -ResourceGroup '<resource-group>' `
  -ApimName '<apim-name>' `
  -CatalogPath .\infra\apim-tier-catalog.example.json `
  -PackageDirectory $package
```

Preparation performs GETs only. It exports the existing Foundry API/policy, renders
the source additions, verifies the tier allowlist and proves that removing only
those additions restores every original policy node/expression/order. It captures
specific ETags, source/request hashes, a hashed baseline containing API properties,
and forward/rollback bodies.
An existing package, prior instrumentation, unrelated policy mutation, oversized
candidate, source race or ETag/API-property race stops preparation explicitly.
Bicep compile-time file references use Bicep's required portable separator; runtime
Windows paths remain native paths.

There is no automatic apply mode. Publication requires explicit approval of the
exact review hash and one existing API-policy update. Immediately before publication,
recheck review/source/request/baseline hashes, baseline ETag and unchanged API properties.
Use the [conditional policy writer](../scripts/manual-policy-rollout-helpers.ps1)
with `-VerifyReadback`; retain its attempt, response, observations and exact successful
GET evidence. Verify unchanged API properties again and preserve the actual new ETag
for separately approved rollback. Never replay a partial attempt or silently adopt drift.
No product, caller-fragment, identity, subscription, key, quota or alert writes belong
to this rollout. No model request or synthetic exhaustion test is implied.

After approved publication, merge the [customer prompt overlay](../infra/apim-prompt-telemetry.example.gov.bicepparam)
alongside the existing group-usage overlay into reviewed main/focused deployment inputs.
Those consumers derive the tier allowlist from `productTiers`; generic defaults stay off.
The standalone rollout module is review/IaC support, not permission for an unconditional
ARM deployment over the captured baseline.

## Offline validation

```powershell
& .\scripts\Use-LocalTools.ps1
& .\scripts\tests\prompt-telemetry.Tests.ps1
```

The self-runner compiles actual policy expressions with C# 7.3, exercises request,
retry, HTTP/SSE and file/metadata cases, proves raw/encoded additions reversible,
checks privacy/inspection/cardinality bounds, compiles main/focused wiring and rejects
unrelated changes. It also executes the real preparation CLI against an isolated HTTP
fixture, verifying GET-only behavior, exact review/rollback hashes, resource/ETag/API
drift rejection and refusal to overwrite existing evidence.
Offline results do not establish actual metric ingestion, complete
runtime coverage or correct per-request file reporting by uninstrumented clients.
ARM deployment validation also accepted a known-invalid policy during verification;
it does not establish gateway policy-language/section compatibility. Only an
approved publication and exact readback can establish accepted configuration.
