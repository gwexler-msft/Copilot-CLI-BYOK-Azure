# Synthetic monthly-group sizing example

This guide describes the generic source contract, not actual membership,
pricing, configured limits, operational receipts or deployment acceptance.

Use the [synthetic catalog](../infra/apim-tier-catalog.example.json) and
[synthetic reference](../infra/apim-monthly-token-sizing.example.json) only for
local validation. The example uses four fictitious developers, a USD 25 planning
input each and synthetic input/output rates of USD 2/4 per million tokens.
An 80/20 example mix yields USD 2.40 per million; a four-million-token example
seed has reference cost USD 9.60. These are not verified prices or a hard USD cap.

## Source behavior

Named BYOK-GROUP STD/PW examples and explicitly configured legacy Standard/Power
pools retain separate native/JWT counters. Missing legacy monthly limits remain
uncapped; the native-only Agentic tier is not silently enrolled in JWT or group
monthly accounting. Keep existing counter identities and scopes stable.

The headcount tool takes explicit catalog, private settings, pricing reference
and authoritative bindings files. Inputs must remain distinct, complete,
positive and valid. Headcount/Fixed modes and last-managed limits protect
manual edits; no scheduler or automatic price/directory sync is enabled.

Catalog-only preparation is not live activation. Existing-policy preparation
requires a consistent baseline, explicit review, exact forward/rollback requests,
ETags and independent readback. Do not edit live policies, rename private group
identities, or apply this example as a customer configuration.

Usage estimates are reference-only, not invoices, exact remaining counters or
per-person financial entitlements. Quota responses and nonblocking warning
thresholds remain source features; administrator delivery and activation need
separate explicit configuration and approval. No such approval is recorded here.
