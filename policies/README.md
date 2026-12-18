# Gateway policy sources

Maintain one canonical source for each surface:

| Source | Surface |
|---|---|
| [byok-foundry-policy.xml](byok-foundry-policy.xml) | Foundry inference |
| [byok-aoai-policy.xml](byok-aoai-policy.xml) | Legacy AOAI inference |
| [byok-anthropic-policy.xml](byok-anthropic-policy.xml) | Native Anthropic Messages |
| [byok-foundry-models-policy.xml](byok-foundry-models-policy.xml) | Foundry model discovery |
| [byok-foundry-responses-item-policy.xml](byok-foundry-responses-item-policy.xml) | Legacy Foundry Responses follow-ups |

## Authentication rendering

These XML sources retain the legacy JWT policy, with explicit `__BYOK_AUTH_START__`
and `__BYOK_AUTH_END__` comment boundaries. The
[Bicep renderer](../infra/modules/apim-policy-rendering.bicep) derives native-key policies
from the same source, replacing that section with subscription identity for inference,
or removing it for bodyless discovery/Responses operations.

Foundry and AOAI also mark their legacy JWT-only `LIMITS` and `THROTTLE` sections.
Native-key rendering removes both: API admission still validates the subscription key,
product policies still apply its tier limits, and the existing native admission guard is
retained. Anthropic keeps its existing authentication and metering behavior; this
consolidation does not enable its deferred shared authentication.

The Foundry/AOAI API modules build shared/coexistence policies from the rendered native-key
source and the existing [authentication and ownership fragments](fragments/). Shared
Responses follow-ups retain their separate ownership-aware template. No authentication
defaults, product links, credentials, endpoints or rollout settings change.

Do not paste a canonical JWT source into a native-key API. Use the API modules' rendered
policy for the selected authentication mode. Section markers must remain unique, paired
and ordered. Keep routing, backend credentials, request transformations and common metrics
outside authentication-specific sections.

## Shared automatic model routing

[byok-auto-route.xml](fragments/byok-auto-route.xml) is the native APIM fragment for
Foundry and AOAI sentinel routing. Each canonical inference policy includes it once at
the former inline routing position; native-key, legacy JWT and shared/coexistence
renders retain that inclusion. The generic BYOK proxy's dedicated compatibility API has
independently owned routing configuration; it is not specific to any IDE.

The calling policy supplies four string context variables:

| Variable | Contract |
|---|---|
| `byokAutoRouteBackend` | Classifier metric backend label: `aoai` or `foundry` |
| `byokAutoRouteClassifierAudience` | The caller's existing backend MI audience named value |
| `byokAutoRouteClassifierBaseUrl` | The caller's existing private backend base URL named value |
| `byokAutoRouteClassifierParameters` | JSON generation options: AOAI uses `{"max_tokens":1,"temperature":0}`; Foundry uses `{"max_completion_tokens":8,"reasoning_effort":"none"}` |

The fragment reads the existing `deploymentName`, `developerOid` and `developerUpn`
context, plus the common `auto-route-*` and `aoai-default-api-version` named values.
It retains the existing `deploymentName`, `isAutoRoute` and `auto*` result/diagnostic
variables for later backend selection, body rewriting and telemetry. Explicit models,
last-user-turn analysis, threshold boundaries, coding detection and full-model fallback
are unchanged. Only ambiguous prompts can trigger the optional classifier.

Classifier-token telemetry lives with the classifier in the fragment. Request and
auto-route metrics remain in their calling policies at their original positions, as do
authentication and limits.

Managed Foundry routing is separate from this fragment. When
`foundry-model-router-enabled=true`, the exact configured
`foundry-model-router-deployment` value bypasses the APIM selector and uses the primary Foundry
account's versionless `/openai/v1` Chat Completions or Responses surface. The `comm-dev` profile
opts in; Government and production profiles leave the named value disabled.

[apim-auto-routing.bicep](../infra/modules/apim-auto-routing.bicep) creates one fragment
per gateway whenever either inference backend is enabled, independently of caller-auth
preparation. Main deploys it after named values; both API modules require its resource
ID to enforce dependency ordering. The focused caller rollout also creates the fragment
before its consumer and includes it in preview coverage. It is not a caller-auth
preparation marker. Isolated probes publish an owner-prefixed copy and retain their
first-statement denial or existing bounded explicit-model gate.

## Validation

[caller-policy-render.bicepparam](../scripts/tests/caller-policy-render.bicepparam) renders
all ten key/JWT policies, guarded native policies and shared consumers without Azure access.
[caller-auth.Tests.ps1](../scripts/tests/caller-auth.Tests.ps1) checks those renders against
the canonical sources, validates section boundaries, preserves authentication/accounting
contracts and checks metric parity. Both run in the static validation workflow.
The canonical Foundry policy must retain its always-on `copilot_byok_request` metric;
the tests reject its removal even if both rendered authentication modes lose it together.
The same suite compiles and executes the actual routing expressions and branches with
synthetic classifier responses in both cloud/backend configurations, including exact
thresholds, malformed responses, payload options, body preservation and metrics. It
also checks the compiled fragment, deployment dependencies and all inference renders.
These offline checks do not establish live APIM acceptance or replace later deployment
smoke/probe validation.

## Retired sources

The five former `*-subkey.xml` copies, all four `wizard-*.xml` policies and the wizard
OpenAPI companion have been removed after validation in both clouds' dev and pilot
environments. Their wizard-only BASIC deployment and caller-upgrade helpers, example
parameters and dedicated upgrade template have also been removed. None was an active
deployment input or test fixture.

The last retained archive snapshot is Git commit
`c3963d1ad3efa893dfc451e24195a24651bb2a7a`, under the former `policies/old`,
`scripts/old` and `infra/old` paths. Inspect historical content without restoring or
running retired tooling:

```text
git show c3963d1ad3efa893dfc451e24195a24651bb2a7a:policies/old/wizard-foundry-policy-fixed.xml
```

Active Bicep modules must use the canonical sources, not historical duplicate or wizard
policies. Restoring an old deployment path requires separate migration review and
validation; Git history is not a supported installer.

Wizard-only parity, upgrade and probe cases remain retired. The active compatibility
inventory remains the four main and three standalone shared policy consumers. Removing
the archives does not change deployed policies or remove subscription-key authentication.
