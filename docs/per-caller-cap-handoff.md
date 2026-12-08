# Per-caller cap handoff

This document summarizes the maintained source position for the default-off per-caller
allocated-actual cutoff. It describes implemented capability, synthetic validation, approval
boundaries, and failure behavior. It does not authorize RBAC, deployment, live traffic, named-value
writes, mail, reporting distribution, or caller-blocking activation.

## Status

The per-caller capability is implemented in reviewed source and remains **default-off**. Reporting,
warning generation, simulation, and synthetic tests do not establish production acceptance or
make enforcement active.

Implemented concepts include:

- stable JWT and native credential identities treated as separate accounting surfaces;
- UTC-month prompt, cached-input, completion, and diagnostic token aggregation;
- reviewed model rates and allocation factors used to derive reference-equivalent and
  proportional allocated-actual values;
- complete and fresh evidence requirements before a caller can become a cutoff candidate;
- bounded runtime state carrying only the current candidate key list;
- fail-open handling for stale, malformed, duplicate, oversized, or incomplete state;
- separate group and per-caller controls with independent approval and activation gates.

A visible caller row, report entry, warning candidate, or simulated blocked key does not mean
the caller is blocked.

## Control surfaces

| Surface | Maintained source state | Safety boundary |
|---|---|---|
| Per-request caller cutoff fragment | Implemented and synthetic-tested | A current bounded state can produce a generic 429; the fragment alone is not an activation switch |
| JWT/native state projections | Implemented; production projection remains disabled and empty | Simulation must never authorize an APIM write |
| Reconciler/workflow | Implemented with independent deploy, activation, RBAC, state-write, and cutoff gates | Accounting collection and eviction require separate approval |
| Protected accounting infrastructure | Source is implemented | Ledger/host/workflow deployment, access, readback, and promotion remain separate controls |
| Workbook preview | Implemented | Shows usage, diagnostic reference cost, allocated actual, coverage, and a cutoff preview; it is not invoice-exact billing |
| Executive HTML/PDF report | Maintained with deterministic verification | Produces controlled snapshots; it is a reporting surface, not an enforcement controller |
| Allocated-actual warnings | Source exists for reviewed thresholds | Audience, deduplication, receiver, and activation remain separately approved |
| Group cutoff | Separate control | A caller decision must not implicitly enable, suspend, or replace a group control |

## Accounting sequence

The maintained evaluation follows this sequence:

1. resolve the stable caller identity from the reviewed authentication surface;
2. aggregate current UTC-month prompt, cached-input, completion, and diagnostic token fields
   by caller and model;
3. treat cached input as a subset of prompt rather than adding it twice;
4. join only reviewed rates and allocation factors;
5. calculate reference-equivalent value from uncached input, cached input, and output;
6. apply the reviewed allocation factor to derive proportional allocated actual;
7. require complete token/rate coverage and fresh allocation evidence;
8. compare allocated actual with the approved caller target or an exact approved override;
9. project candidates into separate JWT and native bounded lists without authorizing APIM state.

### Interpretation limits

- Cost Management actual is authoritative at its approved resource scope; it is not
  invoice-exact caller billing.
- Allocated actual is proportional model reconciliation, not a financial ledger or settled
  closed-month charge.
- Reference-equivalent cost is diagnostic and must not be substituted for actual spend.
- A stable caller key does not necessarily identify one person.
- Telemetry delay, missing cached metrics, stale rates, model gaps, and correction windows can
  make a row partial.
- Reporting success does not prove an APIM state write or enforcement activation.

## Source map

The following maintained source areas support this capability:

| Area | Source |
|---|---|
| Per-request cutoff fragment | [byok-enforce-caller-monthly-cutoff.xml](../policies/fragments/byok-enforce-caller-monthly-cutoff.xml) |
| Reconciliation workflow | [group-monthly-cutoff-reconciler.bicep](../infra/group-monthly-cutoff-reconciler.bicep) |
| Private accounting infrastructure | [caller-accounting-infrastructure.bicep](../infra/caller-accounting-infrastructure.bicep) |
| Workflow packaging | [deploy-caller-accounting-workflow.ps1](../scripts/deploy-caller-accounting-workflow.ps1) |
| Disabled-state projection | [prepare-caller-state-projection.ps1](../scripts/prepare-caller-state-projection.ps1) |
| Rate promotion preparation | [prepare-caller-rate-promotion.ps1](../scripts/prepare-caller-rate-promotion.ps1) |
| Workbook refresh | [refresh-caller-accounting-workbook.ps1](../scripts/refresh-caller-accounting-workbook.ps1) |
| Workbook | [group-usage-workbook.bicep](../infra/group-usage-workbook.bicep) |
| Allocated-actual alerts | [apim-caller-allocated-actual-alerts.bicep](../infra/modules/apim-caller-allocated-actual-alerts.bicep) |
| Executive report | [executive-usage-report.md](executive-usage-report.md) |
| Cutoff tests | [caller-monthly-cutoff.Tests.ps1](../scripts/tests/caller-monthly-cutoff.Tests.ps1) |
| Reconciliation tests | [caller-accounting-reconciler.Tests.ps1](../scripts/tests/caller-accounting-reconciler.Tests.ps1) |
| Infrastructure tests | [caller-accounting-infrastructure.Tests.ps1](../scripts/tests/caller-accounting-infrastructure.Tests.ps1) |
| Alert tests | [caller-allocated-actual-alerts.Tests.ps1](../scripts/tests/caller-allocated-actual-alerts.Tests.ps1) |

Production parameter files, controlled rate snapshots, controlled evidence, principal inventories,
and live state remain outside the repository workflow.

## Source validation

Focused source checks cover:

- JWT/native state separation and stable-key validation;
- stale, malformed, duplicate, oversized, and disabled-state behavior;
- complete rate/token/allocation evaluation and override bounds;
- simulation without an authorized APIM write;
- infrastructure defaults, network boundaries, and protected-resource contracts;
- warning thresholds and default-disabled state;
- cached-token arithmetic, target utilization, and allocated-actual preview;
- deterministic controlled report generation and verification.

Typical focused validation:

```pwsh
& .\scripts\Use-LocalTools.ps1
.\scripts\tests\caller-monthly-cutoff.Tests.ps1
.\scripts\tests\caller-accounting-reconciler.Tests.ps1
.\scripts\tests\caller-accounting-infrastructure.Tests.ps1
.\scripts\tests\caller-allocated-actual-alerts.Tests.ps1
.\scripts\tests\executive-report.Tests.ps1
```

Synthetic/source validation is not evidence of deployment, live access, rate promotion,
named-value refresh, recipient acceptance, or enforcement.

## Approval boundaries

Before any live observation or activation, designated roles must separately approve:

- information protection, classification, handling, retention, and correction disposition;
- exact operator/service identity and least-privilege data-plane scopes;
- exact source rate snapshot, allocation model, freshness policy, and owner;
- JWT/native identity semantics and any approved cross-surface mapping;
- protected accounting/evidence location, readers, network path, audit, and retention;
- alert audience, deduplication, receiver, and manual-mitigation behavior;
- a distinct enforcement package identifying exact policy/state bindings, bounded key count,
  effective period, rollback source, and revocation owner.

No one approval should imply another.

## Safe preparation sequence

### 1. Observation prerequisites

- verify exact read access without broader management-plane permissions;
- perform one bounded read/list check for approved candidate, usage, and receipt locations;
- retain evidence only in the approved controlled location.

### 2. Candidate validation and dry run

Validate:

- candidate age and source hash;
- model coverage and factor bounds;
- caller usage completeness;
- no approved-state blob change;
- no workbook deployment;
- no APIM named-value or cutoff-state change.

### 3. Rate promotion

Treat approved-rate promotion as a separate owner decision. Require readback hash equality,
successful workbook readback, and explicit rollback readiness. Promotion does not enable caller
enforcement.

### 4. Recurring collection without eviction

Validate a bounded run with:

- cutoff disabled;
- separate JWT/native projections;
- production blocked lists empty and effective periods disabled;
- observed candidate counts and receipts available;
- no caller-state write outside the separately approved path.

### 5. Warning path

Review alert audience, action destination, pseudonymous dimensions, deduplication, and failure
behavior. Enabling a warning must not enable cutoff enforcement.

### 6. Enforcement package

A future package must identify exact policy/state bindings, approved identity and role scopes,
rate/override snapshot, bounded state size, 429 response behavior, fail-open cases, effective
period, rollback source, incident owner, and explicit activation authority.

## Failure and rollback rules

- Missing or stale rate data keeps cutoff evaluation fail-open.
- Missing, malformed, duplicate, oversized, or mismatched state is not safe for enforcement.
- Failed promotion restores the previous approved snapshot.
- A report failure must never become an enforcement signal.
- Rolling back enforcement must not delete approved history, receipts, protected evidence, or
  unrelated group/platform protections.
- Stop on validation failure; do not reset, amend, force retry, broaden scope, or infer approval.

## Handoff completion

A safe handoff lets a reviewer answer, without opening controlled production evidence:

- what the maintained source can do;
- which surfaces are implemented and tested but default-off;
- which prerequisites and approvals remain unresolved;
- which values are actual, allocated, reference-equivalent, or diagnostic;
- how JWT and native caller identities are handled;
- how stale, missing, duplicate, malformed, or partial input behaves;
- what is required before a caller can be blocked;
- which separate approval controls operations, reporting, warning, deployment, and enforcement.

Until a separate enforcement package is accepted and activated, the correct status remains:

> **Accounting, preview, warning, and default-off enforcement source are prepared. Live
> evidence refresh/readback and production caller cutoff activation remain gated.**
