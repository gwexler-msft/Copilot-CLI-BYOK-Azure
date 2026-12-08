# Optional private ACR pool and guarded build lifecycle

## Optional registry creation

The existing ACR creation flow is
[register-acr.bicep](../infra/modules/register-acr.bicep), called by
[main.bicep](../infra/main.bicep) and
[production-register.bicep](../infra/production-register.bicep).
Both expose the typed [pool configuration](../infra/modules/acr-agent-pool-types.bicep).
The default is `mode: 'Disabled'`, preserving prior registry/network/RBAC defaults
and declaring no pool.

| Mode | Reviewed meaning |
|---|---|
| `Disabled` | No pool declaration. Existing incremental resources are not deleted. |
| `CreatePrivateS1` | Explicit PrivatePremium registry/pool setup, one initial Linux S1 agent. Initial allocation is billable and needs approval. |
| `IdlePrivateS1` | For an already-existing pool: request count zero on redeployment. It is not a valid initial create. |
| `CreatePrivateStandard` | Require an explicit `tier: 'S1'`, `'S2'` or `'S3'`; create one initial Linux agent in the reviewed tier. |
| `IdlePrivateStandard` | Require the same explicit reviewed tier and request count zero for an existing pool. |

The legacy S1 modes remain unchanged. Standard modes require a tier rather than
silently choosing a larger worker. S1 provides 2 vCPUs / 3 GiB, S2 4 vCPUs /
8 GiB, and S3 8 vCPUs / 16 GiB per agent. Each remains limited to one agent in
this guarded lifecycle; larger tiers need their own capacity and cost approval.
I6 and arbitrary VM-SKU/tier strings are not supported by these scripts.

Actual Government creation rejected initial count zero (`AgentPoolInvalidCount`)
even though ARM preflight accepted it. Creation needs at least one initial agent;
zero is an existing-pool idle update. Do not leave either Create mode in a normal
redeployment after initialization, or it will request allocation again. Confirm
idle zero and select the corresponding Idle mode with the same tier for
subsequent deployments.

For a new DEV/TEST/UAT private setup, explicitly supply:

```bicepparam
// main.bicep uses sharedAcrAgentPool; production-register uses agentPoolConfig.
param sharedAcrAgentPool = {
  mode: 'CreatePrivateStandard'
  tier: 'S2'
  registryMode: 'PrivatePremium'
  name: 'examplebuildpool'
  agentSubnetResourceId: '<approved nondelegated build subnet ID>'
  registryPrivateEndpointSubnetResourceId: '<approved registry PE subnet ID>'
}
```

This is an illustrative configuration, not populated deployment input or an
approval. Selected private modes explicitly include the Premium/private-registry
requirement and exact PE/agent subnet inputs; they do not silently apply a SKU or
network change when disabled. For an existing private registry, retain its exact
PE binding. Do not redeploy the full application stack just to add a pool:
the focused [existing-registry pool module](../infra/modules/acr-agent-pool.bicep)
can be reviewed separately with phase `Create` or `Idle`.
Its optional `tier` parameter defaults to S1 for existing callers and accepts
S1/S2/S3 explicitly. A count update does not switch tier, and selecting a larger
tier does not guarantee a backing VM family or successful allocation.

No standalone customer VM, role assignment, DNS/NSG/route change or GitHub runner
registration is added by the pool module. Private registry DNS, required Azure
platform egress, preview/support, capacity/quota, cost and owner approvals remain
prerequisites. Do not substitute public registry access or a different tier as
a workaround.

## Actual capacity limitation

A separately approved readiness-only retry was accepted but reached `Failed`
before a ready worker was confirmed. Approved cleanup again confirmed
`Succeeded` at count zero. That retry's readback did not expose an inner failure,
and the observed activity events contained only request start/acceptance, so it
does not independently establish another `QuotaExceeded` diagnosis.

A separately approved S2 creation trial reached a detailed
`standardDDSv5Family` `QuotaExceeded` failure requiring four additional vCPUs.
For that actual attempt, choosing S2 did not change the backing family to
Dds_v7. Initial idle cleanup encountered an internal managed resource group
still being deleted; classified zero-only recovery subsequently confirmed
`Succeeded` at zero agents. The original S1 pool remained idle. Neither trial
established a ready worker or private-build acceptance.

The original detailed failure asks for two additional `standardDDSv5Family`
vCPUs for one S1 worker. Regional total and the applicable ACR pool limits must
also permit the allocation. However, the failure's decoded quota link names a subscription
different from the reviewed registry/customer subscription. Fresh customer-scope
family and regional-total quota reads have sufficient S1 headroom; increasing
that customer quota is therefore not the indicated fix for this failure.
The other scope's ownership/current usage has not been queried or independently
verified. ACR service/support must confirm and clear the actual managed-worker
allocation scope before further allocation.

The tested S2 route did not escape the backing-family quota failure. S3 remains
untried and requests more cores; it is not a verified workaround. The pool
resource/CLI exposes tiers, not a user-selected VM size/family.
I6 is much larger and has a separate isolated-pool quota. Another approved build
service/region may be an alternative only after private access, capacity, policy
and cost review. These scripts do not request quota increases, query another
subscription, delete other workloads or automatically select another tier.
Actual quota limits/usage/minimum request, scope IDs and evidence stay controlled,
not in GitHub.

### VM-family selection evidence

The supported public interface is not a VM-SKU selector:

- Microsoft's [pool-tier documentation](https://learn.microsoft.com/en-us/azure/container-registry/tasks-agent-pools#pool-tiers)
  documents S1/S2/S3/I6 resource budgets, not a backing VM-family mapping.
- Both Government-advertised API versions,
  [2025-03-01-preview](https://github.com/Azure/azure-rest-api-specs/blob/759a12cf1df0cefd32ecc0968a3f201b905c02e2/specification/containerregistry/resource-manager/Microsoft.ContainerRegistry/RegistryTasks/preview/2025-03-01-preview/containerregistry_build.json)
  and [2019-06-01-preview](https://github.com/Azure/azure-rest-api-specs/blob/759a12cf1df0cefd32ecc0968a3f201b905c02e2/specification/containerregistry/resource-manager/Microsoft.ContainerRegistry/RegistryTasks/preview/2019-06-01-preview/containerregistry_build.json),
  define create properties for count, tier, OS and subnet, plus read-only
  provisioning state. Neither defines a `vmSize` or VM-family property.
  Their PATCH properties expose count, not a tier/SKU change.
- The [current CLI implementation](https://github.com/Azure/azure-cli/blob/793f574fc3eea96467a242dd20a73db05ffab394/src/azure-cli/azure/cli/command_modules/acr/agentpool.py)
  constructs the same create fields and updates count. This is not merely a
  restriction in this repository's S1 wrapper.

The schema declares `tier` as a string, not an exhaustive enum of server-accepted
values. Only S1/S2/S3/I6 are documented; no documented Dds_v7 tier or direct
selection method was found. This does **not** prove all pools are Ddsv5-only,
or rule out a service-controlled/private-preview tier or placement option.
Do not invent a tier name or treat a VM SKU string as a supported tier.

A Compute-family quota limit is not reserved physical capacity or proof of SKU
eligibility in a particular cloud/region/subscription. A VM SKU catalog entry is
also not proof that ACR offers that SKU as pool backing. ACR pool-core quota,
Compute-family quota, SKU eligibility and physical allocation are separate gates.
Current customer-scope catalog/quota details remain in controlled local evidence,
not in this guide.

## Reviewed private build context

For each DEV/TEST/UAT target, prepare a fresh controlled settings file.
Version 1 retains exactly `schemaVersion: 1`, `cloudName: AzureUSGovernment`,
`subscriptionId`, `resourceGroup`, `registryName`, `poolName` and
`subnetResourceId` and remains S1-only. Version 2 requires those same fields
with `schemaVersion: 2` and an explicit `tier` of S1/S2/S3:

```json
{
  "schemaVersion": 2,
  "cloudName": "AzureUSGovernment",
  "subscriptionId": "11111111-1111-1111-1111-111111111111",
  "resourceGroup": "rg-fixture",
  "registryName": "fixtureacr",
  "poolName": "fixturepool",
  "subnetResourceId": "/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-fixture/providers/Microsoft.Network/virtualNetworks/fixture/subnets/build",
  "tier": "S2"
}
```

These are synthetic values, not deployment inputs. The
[target-review preparer](../scripts/prepare-acr-agent-pool-target.ps1) writes a new
review directory containing the original settings bytes and their hash:

```powershell
.\scripts\prepare-acr-agent-pool-target.ps1 `
    -SettingsFile '<approved controlled environment settings>' `
    -OutputDirectory '<new approved private review directory>'
```

This is local metadata preparation, not an Azure lookup, allocation, approval
or price/runtime proof. Inspect and externally approve the exact target before
using the new review with either lifecycle entry point. Do not overwrite or
commit populated target reviews.
Version 2 binds the target, tier and resource budget back to the hash-pinned
settings. Do not relabel an old S1 review as S2/S3 or hand-edit a proposed tier;
prepare and approve a new version-2 review instead.

The [lifecycle module](../scripts/acr-agent-pool.ps1) reads the pinned review and
copies only a reviewed hash manifest into an owned temporary directory. It does
not upload the dirty checkout, Git/staging index, local tools, credentials or
reports. It rejects path traversal/reparse inputs and changed files.

The [context preparer](../scripts/prepare-acr-agent-pool-build-context.ps1)
creates a local, review-required manifest for an explicit file allowlist:

```powershell
.\scripts\prepare-acr-agent-pool-build-context.ps1 `
    -SourceRoot '<approved source root>' `
    -DockerfileRelativePath '<reviewed relative Dockerfile path>' `
    -Files @('<reviewed Dockerfile>', '<reviewed source file>') `
    -OutputFile '<new controlled manifest path>'
```

Information-protection/code/network owners must accept the exact hashes and
private base/dependency configuration before producing a new reviewed manifest
with `-InputPolicy ApprovedPrivateAzure -ApprovePrivateInputs` and the explicit
`-PrivateBaseImages` / `-PrivateFeedOrigins` lists. Approved-private preparation
validates a local snapshot using the same build safeguards before writing the
output; a rejected public input does not leave an approved-looking manifest.
The label and flag are attestations, not independent authorization. Execution
and publication still require their separate approvals. The underlying
`New-AcrBuildContextManifest` helper remains available to existing callers.

Known public/dynamic base/release/feed references and unreviewed Dockerfile
frontend downloads are rejected before allocation. Private bases must be pinned
Government-registry images; explicit URLs must match exact approved feed origins.
These static checks are not a complete shell/egress audit: an implicit package
manager configuration still needs external review and enforced network controls.
The current notification Dockerfile's public inputs must not be built unchanged.

## Capacity-pending preparation and manual run order

1. Prepare/recheck the exact target review and file manifest locally. Existing
   pools use Idle on ordinary IaC redeployment; do not rerun Create just because
   capacity later becomes available.
2. Obtain the actual allocation owner's capacity disposition and explicit
   allocation/exclusive-use/cleanup approval for this target and tier.
3. Perform one readiness-only test, which returns the pool to confirmed idle.
   This does not upload source, build an image or prove private-registry egress.
4. After private-input approval, perform the guarded build. Publication is
   separately approved. Its result records an immutable image reference from the
   acknowledged run rather than looking up a mutable tag.
5. Bind that exact image into fresh notification deployment inputs and prepare
   a new disabled review. The first business date must still be in the future;
   regenerate stale date-bound inputs rather than applying an old bundle.
6. Platform provisioning, private-input transport, Linux/runtime, identity,
   sender/audience, health and manual receipt acceptance remain separate gates.
   Neither build success nor the prepared review enables mail or scheduling.

All readiness/build/idle entry points plan locally by default. Allocation
execution additionally requires `-ConfirmCapacityAvailable`; it records
`capacityClearanceAttested`, not a claim that the script queried or reserved
capacity. A pending review must not be represented by that switch.

The [readiness entry point](../scripts/invoke-acr-agent-pool-readiness.ps1)
first plans with no Azure calls:

```powershell
.\scripts\invoke-acr-agent-pool-readiness.ps1 `
    -ReviewFile '<sealed controlled target review>'
```

Only after all approvals, use a fresh result path:

```powershell
.\scripts\invoke-acr-agent-pool-readiness.ps1 `
    -ReviewFile '<sealed controlled target review>' `
    -Execute -ConfirmCapacityAvailable -ApproveAgentAllocation `
    -ApproveScaleToZero -ExclusiveUse `
    -ResultFile '<new approved controlled readiness result>' `
    -LocalToolsScript '<approved solution-local Use-LocalTools.ps1 path>'
```

It starts only from the exact `Succeeded`/zero-agent target with no active work,
submits one scale-up, verifies actual readiness and safely returns to idle.
Wrong/failed/allocated targets, unknown acknowledgements or unresolved
provisioning do not become success or automatic retry.

The existing pilot
[runner-image workflow](../.github/workflows/build-runner-image.yml) is a legacy
shared-agent/public-input path, not this customer private notification flow.
Do not invoke it as a substitute for these reviews or assume bringing up a
runner fixes agent allocation. Runner registration/workflow activation and
private runner-image provenance retain their separate approval boundaries.

## Build lifecycle

The [build entry point](../scripts/invoke-acr-agent-pool-build.ps1) plans by default:

```powershell
.\scripts\invoke-acr-agent-pool-build.ps1 `
    -ReviewFile '<sealed controlled target review>' `
    -ContextManifestFile '<approved private-context manifest>' `
    -SourceRoot '<approved source root>' `
    -ImageTag '<reviewed repository:tag>'
```

It reads local review/context files but performs no Azure allocation or upload
without `-Execute`. Execution requires all of
`-ConfirmCapacityAvailable`, `-ApproveAgentAllocation`, `-ApproveBuild`, `-ApprovePrivateInputs`,
`-ApproveScaleToZero` and `-ExclusiveUse`. Image push is separately opt-in through
both `-PublishImage` and `-ApproveImagePublication`; otherwise the build uses
`--no-push`.
The platform is explicitly `linux/amd64`. After approved publication, the
result's `publishedImage` is the exact `registry/repository@sha256:digest` from
the acknowledged successful run. Missing/ambiguous/wrong-registry output fails
the handoff even if the build ran; cleanup is still attempted for terminal work.
With no push, no published-image handoff is claimed.

For a future, separately approved published build, the complete invocation is:

```powershell
.\scripts\invoke-acr-agent-pool-build.ps1 `
    -ReviewFile '<sealed controlled target review>' `
    -ContextManifestFile '<approved private-context manifest>' `
    -SourceRoot '<approved source root>' `
    -ImageTag '<reviewed repository:tag>' `
    -Execute -ConfirmCapacityAvailable -ApproveAgentAllocation -ApproveBuild `
    -ApprovePrivateInputs -ApproveScaleToZero -ExclusiveUse `
    -PublishImage -ApproveImagePublication `
    -ResultFile '<new approved controlled published-build result>' `
    -LocalToolsScript '<approved solution-local Use-LocalTools.ps1 path>'
```

These switches attest approvals that must already exist; the example does not
grant them. Omit both publication switches for an approved no-push validation,
which cannot supply the downstream published-image handoff.

The pool must begin as the exact private Linux resource in its reviewed
S1/S2/S3 tier, `Succeeded` and zero
agents, with no active work. The wrapper acknowledges scale-up, waits for ready,
dispatches once on the named pool, checkpoints the exact acknowledged run ID
before polling, then confirms safe scale-to-zero in `finally`.

Real execution requires a fresh `-ResultFile` in an existing approved controlled
folder. Immutable scale-up intent, owned-scale-up, ready-confirmed,
acknowledged-run, scale-down intent and idle-confirmed checkpoint files are
written beside it. Raw CLI replies, including allocation/cleanup failures,
are retained in its controlled `.cli` sibling directory, not console logs.
Readiness and idle/recovery execution require fresh results too. Actual targets/run IDs stay controlled; console
output does not dump raw CLI responses. The entry point loads solution-local
tools in that same process. If installed tools are in a different approved
checkout, pass its `-LocalToolsScript`; there is no global CLI fallback.

`MaxAllocationSeconds` bounds normal readiness/run polling; underlying native
CLI/ARM requests and emergency cleanup can take additional time. Cooperative
termination and `finally` are not guaranteed after process kill, host shutdown
or a lost control-plane response. Operations must monitor/reconcile billed state.

## Ownership, concurrency and failure safety

- Reserve the pool for this approved workflow or enforce equivalent external
  exclusive control. These scripts do **not** implement an atomic cross-repo lease.
- Future customer GitHub workflows should use one concurrency group for the exact
  pool and `cancel-in-progress: false`. That serializes only cooperating jobs in
  that repository, not manual operators or other repositories. Registration,
  workflow activation and untrusted PR access remain separate approvals.
- An already allocated, failed, mismatched or active pool is not taken over.
  Truncated/failed active-run inventory is not treated as quiescence.
- Known terminal build failure/timeout remains a failed lifecycle even when idle
  cleanup succeeds. Cancellation uses only the acknowledged run ID.
- Lost/malformed submission or unresolved run/cancellation refuses automatic
  shutdown and replay. Other active pool work also blocks shutdown. The persisted
  result explicitly retains unconfirmed/billed state for owner reconciliation.
- Scale-down success requires count zero **and** terminal `Succeeded` readback;
  an update acknowledgement alone is not proof. Initial failed/zero pool state is
  not successful idle state.

After separately authorized initialization, the
[idle entry point](../scripts/set-acr-agent-pool-idle.ps1) can confirm a ready pool
at zero using `-Execute -ApproveScaleToZero -ExclusiveUse -ResultFile` with a
fresh approved controlled path. Cleanup does not require capacity clearance,
so an owner can stop allocation while the service remains blocked.

Failed initialization is refused by default. After classifying the terminal
failure and explicitly approving zero-only recovery, add
`-RecoverFailedInitialization -ApproveFailedInitializationRecovery` with a new
result path. Only an exact, quiescent terminal failed/ready target is eligible;
Updating/unknown state and active work remain blocked. An internal managed
resource group still deleting can fail recovery; retain that diagnostic and
reconcile before a separately approved attempt, never blindly replay an unknown
request. `Failed` at count zero is not confirmed idle success.

Allocated idle/startup/scale time is billable. Use the controlled cost estimate,
not an assumption that tasks are charged only while Dockerfile commands run.
No automatic background scale-down, quota/RBAC/network repair or production
image publication is installed.
