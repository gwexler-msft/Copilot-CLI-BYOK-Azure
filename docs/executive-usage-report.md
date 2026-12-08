# Executive caller usage report

This workflow produces a self-contained executive HTML report from separately collected Application Insights and Cost Management evidence. It does not query Azure implicitly, send mail, upload output, or create an enforcement decision.

## Handling boundary

The reusable templates, scripts, synthetic fixtures, and tests are safe source assets. The following generated or environment-specific artifacts must stay outside the repository:

- rendered query bundles and Azure resource identifiers;
- query responses, caller names, caller IDs, usage, and costs;
- prepared report bundles, HTML, PDF, verification audits, and manifests;
- reviewed production rate/allocation snapshots.

The operator must supply the approved marking in `-ClassificationNotice`. Do not infer that a private repository or storage account is approved for CUI. Store generated artifacts only in the customer-approved controlled location with least-privilege data-plane access. A future storage workflow should grant readers explicit blob read access and apply the customer's retention, network, encryption, audit, and information-protection decisions.

Generated files are immutable by default, and every source command rejects output paths inside the source checkout.

## Pre-RBAC readiness decisions

The manual workflow is safe to review and synthetic-test without a production role
grant. It does not confer access to Application Insights, Log Analytics, Cost
Management, ACR, Graph, or a report store. Before a controlled live run, the
operator's approved change record must identify the **exact principal, exact role,
exact resource scope, purpose, start/end, and revocation owner** for each evidence
collection call. The consolidated runtime identity matrix and Bicep-derived role
bindings are maintained in [the group-usage architecture's pre-RBAC section](./daily-group-usage-notifications.md#pre-rbac-readiness-identity-approvals-and-image-contract).
Do not use that matrix as a claim that any role exists; the source intentionally
defines reviewable contracts while access and deployment remain separately gated.

For this manual report, resolve at least these data-plane boundaries:

| Consumer / operation | Minimum expected scope decision | Readiness state |
|---|---|---|
| Explicit Application Insights/Log Analytics evidence collection | Read/query only on the exact approved telemetry resource(s) for the approved period; no workspace write, APIM write, directory read, or adjacent-resource access | **Unresolved.** Select the effective Azure role and tenant-approved operator/service principal through the controlled change process. |
| Explicit Cost Management query | Read/query only at the exact approved cost scope with the API operation the query requires; no budget, export, invoice, or subscription-management changes | **Unresolved.** Cost ownership and the approved scope/role remain outside this helper. |
| Prepared-bundle and rendered-artifact access | Least-privilege access in the approved controlled location; readers cannot write, list unrelated artifacts, or infer access from repository visibility | **Unresolved.** Storage/file path, access model, network path, audit, and retention require approval. |
| W5 report link or mail integration, if selected later | Authenticated private link and mailbox-scoped Graph effective permission, with separate positive and negative recipient tests | **Unresolved.** The manual renderer does not send mail and an RBAC grant does not authorize distribution. |

### CUI-safe information-protection and records checklist

All rows below begin as **unresolved**. Mark one complete only in the approved
controlled decision record, not in source comments, GitHub issues, build logs, or
generated manifests. Synthetic validation can verify behavior but cannot approve
content or handling.

- [ ] Information protection has selected the classification, marking, and allowed
  handling for source evidence, prepared JSON, rendered HTML/PDF, verifier audits,
  inline values, and source revisions.
- [ ] The reporting owner and information-protection role have approved the exact
  fields, dimensions, caller detail, cost model, recipients, and whether a compact
  summary plus link is required instead of inline caller-level content.
- [ ] Mail administration has approved the sender mailbox, mailbox-scoped Graph
  authorization, audience ownership, forwarding/reply/NDR behavior, and Sent Items
  treatment, or confirmed that this manual run remains non-mail.
- [ ] The platform/security roles have approved the exact private evidence and
  artifact locations, identities, resource scopes, private network path,
  encryption/key model, audit fields, reader access, and denial tests.
- [ ] Records has approved the record classes and retention/start events for query
  responses, rate snapshots, prepared bundles, reports, audits, mail records,
  workflow history, operational logs, corrections, supersession, holds, deletion,
  and recovery.
- [ ] Operations and the reporting owner have approved freshness, late-ingestion,
  partial/malformed/stale evidence, correction, and stop/re-run dispositions.
- [ ] The customer change authority has separately authorized live evidence
  collection, any controlled mail/link test, deployment, and activation. Passing
  W7 validation does not authorize W8 activation.
- [ ] Controlled evidence demonstrates effective access and approval; GitHub
  contains only CUI-safe status and source-level test results.

A non-mail synthetic run can proceed without deciding those approvals, but it must
not be represented as accepted live operation. If automated rendering is selected,
its private image must also meet the [supply-chain contract and gaps](./daily-group-usage-notifications.md#private-image-supply-chain-readiness-contract);
this manual workflow does not approve, build, scan, import, or publish an image.

## Accounting definitions

- **Cost Management actual** is the authoritative resource-level `ActualCost` total.
- **Attributed actual** applies the reviewed per-model allocation factor to the telemetry-derived reference equivalent. It is proportional reconciliation, not invoice-exact caller billing.
- **Reference equivalent** applies reviewed model rates to token telemetry. It is diagnostic and is not actual spend.
- The global target counts each stable `CallerId` once. Group target views count memberships and are **non-additive** when one caller appears in multiple groups.
- Heatmap cells are cumulative month-to-date prompt-plus-completion token totals for all matching local weekday/hour blocks. They are not averages, request counts, or costs.
- The monthly insight ribbon uses only supplied evidence: directional attributed month-end landing, attributed actual ÷ Cost Management actual alignment, leading model share of attributed actual, and the weekday 08:00–17:59 local token share. Token share is not cost, request count, concurrency, or a model-rate measure.
- The runway strip keeps the distinct-caller target's current utilization and directional projection separate from source-day peaks and elapsed UTC month. Peak attributed days are UTC telemetry days; peak Cost Management days use the source `UsageDate`; tied peaks use the earliest source day.
- The month-end extension is a straight-line elapsed-month run rate. It is directional, not a forecast.

## Inputs

Create a reviewed rate snapshot outside the repository:

```json
{
  "schemaVersion": 1,
  "currency": "USD",
  "asOfDateUtc": "YYYY-MM-DD",
  "models": [
    {
      "model": "deployment-name",
      "uncachedInputUsdPerMillion": 0,
      "cachedInputUsdPerMillion": 0,
      "outputUsdPerMillion": 0,
      "costManagementAllocationFactor": 1
    }
  ]
}
```

Rates may be zero; each allocation factor must be positive. Model identifiers must be unique lowercase values. The snapshot date is used for freshness qualification.

The report preparation step accepts these six JSON results:

| Result | Source | Required role |
|---|---|---|
| Caller attribution | `callerAttribution` KQL | Hierarchy, distinct callers, targets |
| Group/model attribution | `groupModelAttribution` KQL | Group and model reconciliation |
| Daily/model attribution | `dailyModelAttribution` KQL | Monthly pacing and model portfolio |
| Hourly demand | `hourlyDemand` KQL | Local demand heatmap |
| Detailed actual | Cost Management query | Authoritative MTD actual |
| Daily actual | Cost Management query | Daily cost trajectory |

The preparer supports a direct JSON object array, a Log Analytics `tables[0].columns/rows` response, or a Cost Management `properties.columns/rows` response.

## 1. Prepare reviewed queries

Run tools and Azure CLI in the same fresh PowerShell process:

```powershell
& .\scripts\Use-LocalTools.ps1

$controlled = 'C:\approved-controlled-location\executive-report\2026-11'
$subscriptionId = '<subscription-guid>'
$appInsightsId = '/subscriptions/<subscription-guid>/resourceGroups/<resource-group>/providers/Microsoft.Insights/components/<component>'
$costResourceId = '/subscriptions/<subscription-guid>/resourceGroups/<resource-group>/providers/<provider>/<type>/<resource>'

.\scripts\prepare-apim-executive-report-queries.ps1 `
  -Month '2026-11' `
  -AsOfUtc '<ISO-8601-report-as-of-time>' `
  -SubscriptionId $subscriptionId `
  -AppInsightsResourceId $appInsightsId `
  -GatewayRole '<gateway-role>' `
  -CostResourceId $costResourceId `
  -DefaultMonthlyUsdTarget <approved-monthly-target> `
  -RateSnapshotPath "$controlled\reviewed-rates.json" `
  -OutputPath "$controlled\queries.json"
```

The UTC interval is start-inclusive and end-exclusive. An `AsOfUtc` after the month is capped at the next month boundary. The output contains four rendered KQL strings and two Cost Management request bodies.

## 2. Collect evidence explicitly

Review the rendered bundle before execution. The following illustrates the operator-controlled calls; choose the approved API version and scope for the target environment.

```powershell
& .\scripts\Use-LocalTools.ps1

$controlled = 'C:\approved-controlled-location\executive-report\2026-11'
$queries = Get-Content "$controlled\queries.json" -Raw | ConvertFrom-Json -Depth 100

az monitor app-insights query --app '<application-insights-app>' --analytics-query $queries.logAnalytics.callerAttribution --output json |
  Set-Content "$controlled\caller-attribution.json" -Encoding utf8NoBOM
az monitor app-insights query --app '<application-insights-app>' --analytics-query $queries.logAnalytics.groupModelAttribution --output json |
  Set-Content "$controlled\group-model-attribution.json" -Encoding utf8NoBOM
az monitor app-insights query --app '<application-insights-app>' --analytics-query $queries.logAnalytics.dailyModelAttribution --output json |
  Set-Content "$controlled\daily-model-attribution.json" -Encoding utf8NoBOM
az monitor app-insights query --app '<application-insights-app>' --analytics-query $queries.logAnalytics.hourlyDemand --output json |
  Set-Content "$controlled\hourly-demand.json" -Encoding utf8NoBOM

$scope = '/subscriptions/<subscription-guid>'
$api = '2023-11-01'
$managementBase = (az cloud show --query endpoints.resourceManager -o tsv).TrimEnd('/')
az rest --method post --url "$managementBase$scope/providers/Microsoft.CostManagement/query?api-version=$api" --body ($queries.costManagement.detailedActual | ConvertTo-Json -Depth 100 -Compress) --output json |
  Set-Content "$controlled\cost-detailed.json" -Encoding utf8NoBOM
az rest --method post --url "$managementBase$scope/providers/Microsoft.CostManagement/query?api-version=$api" --body ($queries.costManagement.dailyActual | ConvertTo-Json -Depth 100 -Compress) --output json |
  Set-Content "$controlled\cost-daily.json" -Encoding utf8NoBOM
```

Do not paste query output into an issue, pull request, chat, or build log.

## 3. Prepare, render, and verify

### Controlled one-command orchestrator

After the seven external evidence files already exist, the orchestrator is the preferred read-only path. It invokes only the existing prepare, render, and verify stages; it never prepares or executes Azure queries and does not contact Azure. The output directory must already exist outside the repository, and the output name must be new.

```powershell
& .\scripts\Use-LocalTools.ps1

$controlled = 'C:\approved-controlled-location\executive-report\2026-11'
.\scripts\invoke-apim-executive-report.ps1 `
  -QueryBundlePath "$controlled\queries.json" `
  -CallerAttributionPath "$controlled\caller-attribution.json" `
  -GroupModelAttributionPath "$controlled\group-model-attribution.json" `
  -DailyModelAttributionPath "$controlled\daily-model-attribution.json" `
  -HourlyDemandPath "$controlled\hourly-demand.json" `
  -CostDetailedPath "$controlled\cost-detailed.json" `
  -CostDailyPath "$controlled\cost-daily.json" `
  -ReportTitle 'Executive caller usage report' `
  -ClassificationNotice '<customer-approved internal-use/CUI handling notice>' `
  -OutputDirectory $controlled `
  -OutputName 'report-2026-11-snapshot-01'
```

A default run commits four immutable filenames together: `.bundle.json`, `.html`, `.audit.json`, and `.manifest.json`. A PDF run adds the `.pdf` file to the same staged set. Reusing any output name fails without overwriting it. The manifest records verification, the no-query workflow boundary, source coverage, invalid hourly values, and SHA-256 hashes for every committed artifact. Data-complete evidence uses `completed`; verified evidence with explicit incomplete coverage uses `completed-with-limitations` and must not be treated as complete data. Staged output is removed when the pipeline fails; a committed manifest is the completion marker.

### Individual stages

The same behavior remains available as separate commands for operators who need to inspect each stage:

```powershell
& .\scripts\Use-LocalTools.ps1

$controlled = 'C:\approved-controlled-location\executive-report\2026-11'
.\scripts\prepare-apim-executive-report.ps1 `
  -QueryBundlePath "$controlled\queries.json" `
  -CallerAttributionPath "$controlled\caller-attribution.json" `
  -GroupModelAttributionPath "$controlled\group-model-attribution.json" `
  -DailyModelAttributionPath "$controlled\daily-model-attribution.json" `
  -HourlyDemandPath "$controlled\hourly-demand.json" `
  -CostDetailedPath "$controlled\cost-detailed.json" `
  -CostDailyPath "$controlled\cost-daily.json" `
  -ReportTitle 'Executive caller usage report' `
  -ClassificationNotice '<customer-approved internal-use/CUI handling notice>' `
  -OutputPath "$controlled\report-bundle.json"

node .\scripts\render-apim-executive-report.js "$controlled\report-bundle.json" "$controlled\report.html"
node .\scripts\verify-apim-executive-report.js "$controlled\report-bundle.json" "$controlled\report.html" "$controlled\report-audit.json"
```

A successful verifier checks distinct-caller target math, overlapping memberships, Cost Management and telemetry rollups, projection arithmetic, model and heatmap cells, required qualifications, source hashes, and the absence of external HTML resources. Treat a failed check as a stop condition. Do not use a partial report for enforcement.

## Deterministic PDF output

The HTML renderer includes fixed print CSS for US Letter landscape with 0.35-inch margins. Both report tables use fixed layout, explicit column proportions, wrapping, repeated table headers, and row-safe page breaks. The layout is emitted only by the checked-in renderer; the PDF stage does not alter report content or accounting semantics.

This fixes the prior divergence between the checked-in print path and manual/session print artifacts. The checked-in stylesheet previously left the hierarchy table's 1120-pixel minimum width active, used a generic `landscape` page rule nested under `@media print`, and omitted explicit Letter dimensions. A browser print dialog could therefore select a different paper source or apply a different printable area, while the oversized table clipped or acquired excessive horizontal gaps. The current page rule and PDF command options independently specify the same fixed Letter landscape geometry.

To add a PDF, supply `-Pdf` and an explicitly approved local Chromium or Microsoft Edge executable:

```powershell
& .\scripts\Use-LocalTools.ps1

$controlled = 'C:\approved-controlled-location\executive-report\2026-11'
$edge = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
.\scripts\invoke-apim-executive-report.ps1 `
  -QueryBundlePath "$controlled\queries.json" `
  -CallerAttributionPath "$controlled\caller-attribution.json" `
  -GroupModelAttributionPath "$controlled\group-model-attribution.json" `
  -DailyModelAttributionPath "$controlled\daily-model-attribution.json" `
  -HourlyDemandPath "$controlled\hourly-demand.json" `
  -CostDetailedPath "$controlled\cost-detailed.json" `
  -CostDailyPath "$controlled\cost-daily.json" `
  -ReportTitle 'Executive caller usage report' `
  -ClassificationNotice '<customer-approved internal-use/CUI handling notice>' `
  -OutputDirectory $controlled `
  -OutputName 'report-2026-11-snapshot-01' `
  -Pdf `
  -BrowserExecutable $edge
```

Omitting `-Pdf` preserves the default external-inputs-only HTML, audit, and manifest workflow and does not start a browser. `-Pdf` without `-BrowserExecutable` fails before output creation. The renderer starts the named executable with a temporary local profile, connects through the loopback DevTools Protocol, blocks HTTP(S)/WebSocket page requests, disables common browser background networking, validates non-clipping table geometry, and prints with fixed deterministic options. It does not contact Azure, download a browser or converter, or upload the report.

PDF output and input HTML must remain outside the repository. The PDF filename must be new. The manifest records the PDF SHA-256, browser product/version and protocol revision, zero-network assertion, Letter landscape page geometry, page count/media boxes, print options, and measured table-layout metadata. The individual checked-in PDF command is:

```powershell
node .\scripts\render-apim-executive-pdf.js `
  --browser-executable $edge `
  --html "$controlled\report.html" `
  --output "$controlled\report.pdf"
```

The Node PDF renderer has no package dependencies. It requires a Node version with the built-in WebSocket API and an explicitly supplied local Chromium/Edge executable.

## Static validation

The checked-in test uses only `.invalid` identities, synthetic GUIDs, and synthetic costs:

```powershell
& .\scripts\Use-LocalTools.ps1
.\scripts\tests\executive-report.Tests.ps1

# Or explicitly select a local browser build for the PDF assertions:
.\scripts\tests\executive-report.Tests.ps1 -BrowserExecutable 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
```

The test repeats HTML and PDF rendering, compares structural/layout metadata, checks table overflow and repeated headers, validates PDF header/page/EOF/hash data, and verifies PDF manifest integration when local Edge exists. No Azure authentication or billable Azure operation is used by the test.
