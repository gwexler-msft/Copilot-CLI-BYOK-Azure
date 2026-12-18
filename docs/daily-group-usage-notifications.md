# Daily group-usage notifications

**This is tested default-off source, not a deployed or activated service.**
No Linux image was built, published or run. Native government job/secret,
identity/network/query, scoped sender, mailbox receipt and health-route acceptance
remain open. Local source completion does not authorize source publication,
deployment, role grants, live mail or activation.

## Operating stack

| Part | Implemented source responsibility |
|---|---|
| One Linux Container Apps Job | Computes the canonical daily slot, runs full-month reporting, validates pinned inputs and builds/submits the approved inline email. Consumption, 0.5 CPU / 1 GiB, one replica and no automatic retry. |
| Three controlled job input secrets | Base64-encoded configuration, catalog and pricing bytes; SHA-256 pinning preserves the exact approved inputs. These are configuration, not report artifacts or a send ledger. |
| Direct Graph HTTP | Reviewed sender-only submission using the workload managed identity and explicit tenant/cloud/audience approvals; no Outlook connector, SMTP password or user-token fallback. |
| Existing workspace diagnostics | Sanitized version-2 outcome envelopes correlated with authoritative job/execution metadata. Logs are not an atomic claim or delivery record. |
| Independent native health rule | Its separate managed identity reads only the reviewed console/system tables and routes through the approved existing action group independently of the reporting mailbox. |

```text
UTC candidate cron + Eastern due-window guard
    -> one reporting/mail job
       -> existing telemetry query API (full UTC month)
       -> approved inline month-to-date email

Trusted job diagnostics -> native health rule -> existing approved action group
```

There is no separate controller/reporter start/LRO polling, notification
Blob/Table account, reporting private endpoint, manifest/revision publisher,
lease, durable daily claim or durable send record. Existing on-demand reporting,
telemetry retention/archive, auth/quotas and unrelated warning rules are unchanged.
There is no AI watcher, Logic Apps host, Automation account or financial cutoff.

## Configuration and authority

The strict [configuration contract](../monitoring/schemas/group-notification-config.schema.json)
is **version 2**. The [synthetic configuration](../scripts/tests/fixtures/group-notification-config.synthetic.json)
is a test fixture, not approved customer configuration. Sending, inline-content
and audience approvals are false. Old version-1 report-access/blob/lease fields
are rejected, not silently migrated.

The job receives `REPORT_CONFIGURATION_BASE64`, `REPORT_CATALOG_BASE64` and
`REPORT_PRICING_BASE64` through exact secret references. The configuration hash
is a separate reviewed runtime binding; its catalog/pricing hashes are verified
before querying. Base64 is encoding, **not encryption**. Job secrets and the
generated parameter file contain controlled configuration/data and require the
approved handling location and least-privilege access. Software JSON/input
validation is capped at 8 MiB; this is not a promise that platform secret or
environment limits accept inputs of that size. Prove actual input transport,
size, readability and pinning during controlled integration.

Only temporary input files in an owned private runtime directory are used.
They are cleaned in `finally`; month reports and mail payloads stay in memory.
Do not bake catalog/configuration into an unreviewed image or upload a dirty
checkout, staging index, history, local tools, credentials, reports or review bundles.

One workload now combines query/report and mail responsibilities that the old
model separated. Review AppMetrics query scope, pinned configuration and exact
sender/cloud authority; attaching identities to one job does not restore the
old two-job trust boundary. Scoped mailbox authorization is a separately
accepted mail/identity task, not an ARM role or approval inferred from the
requester reporting decision. The hosting cloud alone does not determine the
mailbox tenant or whether the approved Graph origin is commercial, government
or DoD.

Treat job write/start rights as privileged configuration/identity access.
Microsoft's [secret-management guidance](https://learn.microsoft.com/en-us/azure/container-apps/manage-secrets)
notes that job-start overrides can reference job secrets and available managed
identities. Runtime query roles do not grant job start, `listSecrets`, storage,
delete or wildcard authority. Actual government permission and policy acceptance
still require the platform owner.

Keep actual resource/principal bindings, group names, recipients, inputs and
controlled evidence outside GitHub issues and documentation. Inline data,
audience, mailbox/forwarding and records handling need information-protection
approval; a private repository is not assumed CUI-approved.

## Reporting, scheduling and best-effort delivery

- Query the UTC calendar month with an end-exclusive cutoff and reviewed
  ingestion lag. Every catalog pool, current allowance per pool, partial data
  and null versus observed zero remain explicit.
- Native/JWT observations can be combined while their counters remain
  independent. The email is token-only and does not prove remaining quota,
  historical allowance, billed spend, complete retention or a per-person balance.
- Retain 08:00 Eastern every day, including weekends/DST. One UTC cron
  (`0 12,13 * * *`) supplies candidates; the local slot, first date and half-open
  `[slot, deadline)` guard decide whether work is due. Default lag is 30 minutes
  and default completion deadline is slot plus 60 minutes.
- Disabled, early, pre-first-date and at/after-deadline candidates do not query
  or send. Deadline checks after query/token work prevent late mail starts.
  A time guard and per-execution parallelism are not cross-execution ownership.
- During the default first seven UTC days after month end, re-query the adjacent
  previous month and show its actual absolute summary inline. Never sum MTD
  snapshots or invent stored revision history.
- Query/access/schema failure is explicit failure, not an empty successful
  report. Partial/no-data observations remain labeled; no rows are truncated to
  fit the reviewed UTF-8 body-size limit.
- Sending requires both runtime mail enablement and the pinned configuration's
  mail/content/audience approvals. The payload is rebuilt from verified in-memory
  results and pinned bytes; recipients/URLs cannot come from telemetry or JWTs.
- Graph `202` means accepted, **not delivered**. Known 4xx rejection is Failed;
  unexpected status, 5xx, transport loss or timeout is Unknown. There is one
  submission attempt, no mail-status polling/Location following or blind retry.
- Without a durable record, restart/manual overlap can send duplicates and an
  acknowledgement can be lost. No atomic per-day claim, exactly-once promise
  or guaranteed receipt exists. Reconcile uncertain outcomes explicitly before
  any approved resend. Existing diagnostics do not substitute for a conditional
  ledger.

| `jobMode` | Actual trigger | Runtime guard |
|---|---|---|
| `Disabled` (default) | Manual; no cron | Job and mail flags false. |
| `Manual` | Manual | Explicit validation run; still first-date/due-window guarded. |
| `Scheduled` | Schedule | Candidate UTC cron; the same canonical guards apply. |

Mail and independent health are separately default false. Disabling the job
also gates its mail and health source flags off. Do not simulate pause with an
impossible date.

## Why native alerts alone cannot report month-to-date

Microsoft's [log-alert configuration guidance](https://learn.microsoft.com/en-us/azure/azure-monitor/alerts/alerts-create-log-alert-rule)
limits the query lookback to two days, even if the query requests a longer
interval. A 24-hour evaluation frequency is not a selected local daily time.
The current report sums raw month-wide observations and separately reads
catalog allowances, so it cannot be pasted into that alert unchanged.

The past-day/native-email plus on-demand-monthly profile was declined. An
accepted precomputed monthly source could support a native notification, but no
such producer/source is inferred here. The job retains full-month execution and
inline Graph email; native alerts monitor recent job outcomes.

## Build and prepare a disabled review

Current managed-pool state: the reviewed S1 and separate S2 resources exist on
the reviewed private subnet and are confirmed `Succeeded` at zero agents.
Initial count-zero creation was
rejected by the actual service; the separately approved one-agent initialization
then hit regional managed-Compute quota. Authorized idle recovery succeeded, but
no actual worker/private build was proven. A later explicitly approved
readiness-only retry also reached failed pool provisioning; cleanup again
confirmed idle zero. Its readback did not expose the inner failure, so the new
failure is not independently classified as quota exhaustion.
A separately approved S2 creation trial did expose a detailed
`standardDDSv5Family` quota failure requiring four additional vCPUs, rather than
Dds_v7 placement. Its initial cleanup encountered provider-managed deletion in
progress; approved zero-only recovery then confirmed idle zero. S1 remained idle.
No ready worker/private build was established by either tier.
Earlier zero-create preflights and the
sealed zero-create review are historical evidence, not a deployable initial
creation plan. The failed managed-worker quota link names a different subscription
from the reviewed customer registry. Current customer family/regional quota
reads have S1 headroom, but do not resolve that other allocation scope. ACR
service/support must confirm the actual worker-side capacity before further
allocation; do not increase the customer quota as an assumed fix.

The current Dockerfile still references public base/release/package sources.
It has not been built or pulled in this work and must not be built unchanged
under this policy. An approved private Azure base/dependency mirror or an
accepted prebuilt private runtime, plus a customer-approved Azure Government
build execution/private-network path, is required. Source/supply-chain
conversion is a separately scoped follow-up, not proof from the completed
local runtime tests. Bringing up the existing Container Apps GitHub runner
alone provides neither a local first-party Docker builder nor private ACR
Tasks agent connectivity. Do not relax public access or security policy as a
build shortcut.

An explicitly approved synthetic ACR Tasks probe against the existing
government registry was dispatched without a public base, package feed,
customer source or image push. Terminal readback and service logs confirmed
failure during the build agent's registry login: network access was denied
before Dockerfile execution. The initial local response parsing did not retain
the run identity; it was reconciled using the original CLI invocation interval,
the unique same-caller scheduling action and corresponding run creation, not a
blind retry or "latest run" selection.

This proves scheduling worked, not that private image building works. No image
was built/published and no VM/pool, network, firewall or role was changed.
Microsoft's [private-registry build guidance](https://learn.microsoft.com/en-us/azure/container-registry/container-registry-private-link)
documents the need for an appropriate dedicated agent path or public-network
firewall access for standard ACR builds. Neither is authorized as a workaround
under the current no-VM/private-only policy. A customer-approved private
build-service route remains blocked; deploying the existing GitHub runner
alone does not supply that route.

Subsequent government metadata and non-provisioning ARM `Provider` validation
accepted a Linux S1 pool resource in the existing registry's region. That
preflight intentionally bound no subnet and allocated no compute: it establishes
resource-level eligibility only, not private-subnet validation, actual capacity,
registry connectivity or a customer no-VM/preview/cost exception. A reviewed
private subnet, DNS/routes/egress, owner approval and actual permitted runtime
proof remain required. Do not equate an accepted ARM template with customer
policy authorization.

A later non-provisioning `Provider` preflight bound the exact reviewed
nondelegated general-workload subnet candidate and also passed. Existing
approved/provisioned registry-private-endpoint metadata matched that VNet,
queries to its configured DNS servers returned private registry addresses, and
the service returned available-address metadata. Candidate selection used
authoritative service bindings/delegations rather than a shared naming prefix;
existing allocations alone did not disqualify the candidate.

Those checks created no pool and did not approve deployment. Available
addresses are not reserved capacity, DNS queries from the
workstation are not worker connectivity, and ARM validation does not test the
network appliance's required Azure-service egress. Actual provisioning,
worker/platform diagnostics and private pull/push still need accepted runtime
proof after explicit managed-pool, subnet, preview/cost and provisioning approval.
No NSG, route, DNS, firewall, role or public-access change was made.

A review-only deployment/cost bundle has since been prepared in the
requester-approved, Git-ignored local operational area. It includes readable
Bicep, compiled template, exact private parameters, unquoted Government rate
inputs, raw what-if, a human review and a hash-pinned manifest. The historical proposed resource defaulted to zero agents and limited scale-up
to one Linux S1 agent; actual initial creation later rejected zero. Use the
supported create-one/idle-zero distinction in the optional pool guide. Provider validation passed; incremental what-if proposes only that pool
creation, with existing `Ignore`/`NoChange` records treated as non-mutations.

All creation/scale/runtime/source-publication and customer/network/preview/cost
approval flags remain false. Synthetic allocation scenarios are quantities,
not customer usage forecasts; monetary estimates remain null until an approved
Government/contract rate and meter unit are supplied. No automatic idle
scale-to-zero mechanism is provided. Review preparation did not create the
pool or authorize allocation. Keep populated bundles private and uncommitted;
changed bindings or prices require a newly validated review revision.

A separate numeric budget supplement now uses Microsoft's published
Government-region dedicated-pool rate, with the CPU-allocation billing unit
verified rather than substituting a commercial/shared-task meter. It shows
synthetic allocated-time and idle scenarios, not actual customer usage or an
approved agreement quote. The exact source snapshot, rate and calculations stay
in the approved ignored operational area. The sealed baseline is unchanged;
budget estimates do not approve pricing, pool creation, scale-up or image work.
Existing registry/storage/network/monitoring charges remain outside that
incremental allocated-agent compute estimate.

### Local Windows VDI prerequisites

Docker Desktop now supports a
[per-user Windows installation](https://docs.docker.com/desktop/setup/install/windows-install/)
without administrator rights for that application installation, but this does
not make the Linux backend checkout-local or enable missing Windows features.
Docker's [permission requirements](https://docs.docker.com/desktop/setup/install/windows-permission-requirements/)
explicitly distinguish standard-user installation/use from first-time WSL 2
enablement, which requires administrator privileges once per machine.
Microsoft's [WSL installation procedure](https://learn.microsoft.com/en-us/windows/wsl/install)
also requires elevation and may require a restart. Required host preparation
belongs to authorized IT; do not attempt an elevation or feature-policy bypass.
The [WSL 2 backend uses a Microsoft-managed utility VM](https://learn.microsoft.com/en-us/windows/wsl/compare-versions).
Required host/virtualization configuration, supported OS and software approval
must be established separately. Docker is not automatically an approved Azure
tool, and [government entities require a paid Docker Desktop subscription](https://docs.docker.com/subscription/desktop-license/).
Docker's [VDI support guidance](https://docs.docker.com/desktop/setup/vm-vdi/)
requires a supported persistent virtual desktop with nested virtualization;
vendor support for this usage is available to Docker Business customers.
Guest hypervisor/processor metadata does not independently prove host-level
nested virtualization, supported infrastructure or persistence.

Current Docker documentation also lists a per-user
[Docker VMM beta](https://docs.docker.com/desktop/features/vmm/) alternative.
Its presence in the product documentation does not establish compatibility,
host prerequisites or customer approval on a particular VDI. No such alternative
backend was installed or validated by this assessment. Docker Offload is a
vendor-cloud execution path, not an accepted substitute for the approved
Government/private-source boundary; do not enable it or upload build inputs.

Workstation policy, licensing and private input/registry handling remain open;
no client, Desktop, WSL distribution or engine was installed or started.

Workstation Docker is optional. Use an approved remote Linux/amd64
Dockerfile-compatible builder for the existing
[image](../containers/group-usage/Dockerfile). PowerShell 7.6.8, Azure CLI 2.91.0
and nonroot UID 10001 remain pinned; actual Linux assembly/execution is unproved.

The [Docker-specific context allowlist](../containers/group-usage/Dockerfile.dockerignore)
starts deny-all and admits the exact Dockerfile `COPY` inputs, including the
single-job runtime and mail/job schemas. Infrastructure regressions check that
every input exists and is admitted, with no obsolete or unrelated file rules.
These packaging checks do not approve public dependency sources or prove a Linux build.

The [deployment inputs](../monitoring/schemas/group-notification-deployment.schema.json)
are **version 3**, with `jobImage` and existing environment/registry/workspace/log
bindings. Old `workerImage`, controller/storage/DNS/retention/hosting inputs and
older versions are rejected. The
[preparer](../scripts/prepare-apim-group-notification-deployment.ps1)
requires the reviewed configuration, catalog and pricing files; it verifies raw
hashes, input content and a future first Eastern slot before creating a bundle.

```powershell
& '<approved-tools-checkout>\scripts\Use-LocalTools.ps1'
& .\scripts\prepare-apim-group-notification-deployment.ps1 `
    -DeploymentFile '<controlled-deployment-v3.json>' `
    -ConfigurationFile '<controlled-configuration-v2.json>' `
    -CatalogFile '<controlled-catalog.json>' `
    -PricingFile '<controlled-pricing.json>' `
    -OutputRoot '<approved-controlled-review-root>' `
    -BicepExecutable (Get-Command bicep).Source
```

For an image published by the guarded managed-pool build, set `jobImage` to its
immutable `publishedImage` result and additionally pass
`-BuildResultFile '<approved controlled published-build result>'` to this
preparer. It requires the exact acknowledged successful publication, registry,
cloud/subscription, pinned image and confirmed idle cleanup, then records the
build-result byte hash and run ID in the disabled review. Plan/readiness/no-push,
failed/unknown and wrong-image/target results are rejected before creating a
bundle. Independently accepted prebuilt images remain supported without this
optional file; that path does not invent managed-pool build provenance.
Image publication/handoff is not Linux/runtime, sender/audience or mail
acceptance; all existing live-proof flags and activation remain false.

Exactly `template.json`, `parameters.json` and `review.json` are produced, no
workflow ZIP or report artifacts. The review pins all original input hashes,
generated hashes, immutable image, one entry point, first date and log adapter;
it identifies base64 job secrets, best-effort delivery and no durable send record.
Every image/secret/platform/trigger/sender/inline-audience/route proof flag stays
false. These files are controlled data, not GitHub attachments or authorization
to upload, apply or send.

The [focused Bicep](../infra/group-usage-notifications.bicep) creates one
Consumption job plus separately scoped workload/health identities and query
access, and reuses the existing action group/logging foundations. It creates no
notification storage or private endpoints. Incremental removal of declarations
does **not** delete old live resources; separately approved inventory/cleanup is
required. Do not use complete mode or revive an old review bundle as a shortcut.

## Health, pause and acceptance

The [health query](../monitoring/kql/group-notification-health.kql) binds the
native job/execution through system logs, then verifies stdout container/image,
version-2 `jobExecutionName`, scope/run/slot/deadline and recorded time. Missing
events remain observable, including midnight/DST carryover. Skip/old-schema/
unrelated events are not success; a later manual success does not erase an
earlier unknown/failure/late outcome. This monitors job/submission health, not
inbox delivery.

The [pause/readback helpers](../scripts/apim-group-notification-deployment.ps1)
require exact reviewed job, identity, image and configuration hash. They verify
one container, 15 reviewed environment bindings, the three input references,
Consumption resources and no retry, then generate a real Manual/no-cron,
job/mail-off PATCH. GET can redact secrets: the patch deliberately omits the
secret collection and registry credentials, rather than replaying null values.
Actual government omission/PATCH and secret-preservation behavior is a controlled
acceptance gate; metadata readback alone does not prove input contents.

After separate pause authorization, use reviewed bindings and an operator with
approved job-write rights:

```powershell
& '<approved-tools-checkout>\scripts\Use-LocalTools.ps1'
. .\scripts\apim-group-notification-deployment.ps1
$bindings = @{
    ExpectedJobResourceId = $jobId
    ExpectedIdentityId = $workloadIdentityId
    ExpectedImage = $reviewedImage
    ExpectedConfigurationSha256 = $reviewedConfigurationHash
}
$uri = 'https://management.usgovcloudapi.net' + $jobId + '?api-version=2025-01-01'
$raw = az rest --method get --url $uri --output json --only-show-errors 2>&1
if ($LASTEXITCODE -ne 0) { throw 'Job pause read failed; output suppressed.' }
$job = ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes(($raw -join "`n")))
$patch = New-ApimNotificationJobPausePatch -Job $job @bindings
Save-ManualPolicyJson $pauseFile $patch
$raw = az rest --method patch --url $uri --body ('@' + $pauseFile) --output none --only-show-errors 2>&1
if ($LASTEXITCODE -ne 0) { throw 'Pause outcome requires readback/reconciliation.' }
$raw = az rest --method get --url $uri --output json --only-show-errors 2>&1
if ($LASTEXITCODE -ne 0) { throw 'Pause readback failed; do not assume cron is off.' }
$job = ConvertFrom-ApimNotificationJson ([Text.Encoding]::UTF8.GetBytes(($raw -join "`n")))
Assert-ApimNotificationJobReadback -Job $job -Mode Disabled -MailEnabled:$false @bindings
$raw = $null
```

Definition changes do not stop active executions or recall mail. Preserve first
date, approved inputs/image and independent health during reconciliation.
Uncertain submission needs explicit review, not a claim reset or automatic retry.

## Validation and remaining gates

Local focused checks passed: **50 contracts**, **108 synthetic runtime** and
**150 infrastructure/preparer/pause/packaging** checks. **40 health cases** validate
generation, metadata and result shape, not KQL-engine execution. The existing
monthly-report regression passed unchanged. Code uses the repository's native
executable PowerShell tests, not Pester.
