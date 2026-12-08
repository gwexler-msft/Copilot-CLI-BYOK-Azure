# Attended POC deployment onto existing APIM and private networking

This path is for a POC where the customer already operates a private VNet and an
internal-mode APIM instance. It intentionally does not run `infra/main.bicep`, create or
replace a VNet/APIM instance, or create Azure Private DNS zones.

## Operator boundary

Run the commands from an in-VNet workstation or customer runner with:

- Azure CLI and Bicep
- PowerShell 7
- Contributor on the APIM resource group
- permission to create the APIM MI role assignment on Foundry
- access to the existing VNet subnets and Log Analytics workspace
- Entra app-registration rights when finalizing the register app

The APIM resource and all new Azure resources deploy into the same resource group. Existing
VNet subnets can be in another resource group in the same subscription. The Container Apps
infrastructure subnet must already be delegated to `Microsoft.App/environments`.

## One-time input

Copy and sanitize the parameter file locally:

```pwsh
Copy-Item infra/poc-existing.parameters.example.json infra/poc-existing.parameters.json
```

Replace every `<PLACEHOLDER>`. The active file is gitignored. Never add credentials to it.
Keep `authMode` out of this file: this POC entry point is fixed to `subscriptionKey`.

## Attended sequence

Use the same `ResourceGroup` and parameter file for every phase. `SubscriptionId` is
optional but recommended as an additional stop check.

```pwsh
$rg = '<EXISTING_APIM_RESOURCE_GROUP>'
$sub = '<SUBSCRIPTION_ID>'

# 1. Read-only topology, ownership and collision checks.
./scripts/deploy-poc-existing.ps1 -Mode Preflight -ResourceGroup $rg -SubscriptionId $sub

# 2. Review a local ARM what-if. The script stops on delete/unsupported changes.
./scripts/deploy-poc-existing.ps1 -Mode Preview -ResourceGroup $rg -SubscriptionId $sub

# 3. Explicitly apply after reviewing .validation/poc-existing/what-if.json.
./scripts/deploy-poc-existing.ps1 -Mode Apply -Approve -ResourceGroup $rg -SubscriptionId $sub

# 4. Generate the local central-DNS handoff. Do not commit this file.
./scripts/deploy-poc-existing.ps1 -Mode Dns -ResourceGroup $rg -SubscriptionId $sub
```

The DNS phase writes `.validation/poc-existing/dns-handoff.json`, which contains private
endpoint FQDN/IP pairs. Send only that file through the customer's approved DNS handoff
channel. Wait until every record resolves from the in-VNet execution point.

```pwsh
# 5. Verify DNS, build the register image, create/reuse Easy Auth, and apply the final image.
./scripts/deploy-poc-existing.ps1 -Mode FinalizeRegister -Approve -ResourceGroup $rg -SubscriptionId $sub

# 6. Test model discovery, chat, Responses, missing-key rejection, and register health.
./scripts/deploy-poc-existing.ps1 -Mode Smoke -ResourceGroup $rg -SubscriptionId $sub
```

On macOS/Linux, run [deploy-poc-existing.sh](../scripts/deploy-poc-existing.sh) with the
same PowerShell-style named arguments:

```bash
./scripts/deploy-poc-existing.sh -Mode Preflight -ResourceGroup '<RESOURCE_GROUP>' -SubscriptionId '<SUBSCRIPTION_ID>'
```

## Required stop points

- Do not continue after a failed preflight or what-if review.
- Do not guess DNS records; only use the generated handoff.
- Do not finalize the register app until all generated FQDNs resolve to the expected private IPs.
- Do not automatically retry a failed ARM deployment. Inspect its exact failed operation first.
- If Entra app registration is blocked, have an authorized administrator run the command
  printed by the finalization phase, then rerun only `FinalizeRegister`.

## POC exit criteria

The smoke phase returns success only when:

- `/openai/v1/models`, chat completions, and Responses return HTTP 200;
- a missing APIM subscription key returns HTTP 401;
- the register app is reachable or correctly redirects to Easy Auth.

The entries in `smokeSubscriptions` are temporary. After one real developer verifies the
register-app flow, remove or approve those subscriptions through the normal APIM ownership
process.

## Private DNS zone migration

Keep the first POC on central DNS. Move to Azure Private DNS zones as a separate approved
change using a resolver overlap period, exact zone-link review, record validation, and rollback
records. Do not bundle that migration with model, policy, or register-app bring-up.
