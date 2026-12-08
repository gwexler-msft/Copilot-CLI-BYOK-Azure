# Copilot BYOK Existing-Infrastructure POC Deployment

Repository: https://github.com/gwexler-msft/Copilot-CLI-BYOK-Azure

This package deploys the Copilot BYOK POC while reusing the customer's existing private VNet
and internal Azure API Management instance. It does not replace APIM, recreate the VNet, or
create Azure Private DNS zones.

## Deployment prerequisites

Run the commands from an approved Windows workstation or runner with in-VNet connectivity.
The execution environment requires:

- PowerShell 7
- Azure CLI
- Bicep CLI
- Access to the target Azure subscription
- Contributor access to the target resource group
- Permission to grant the APIM managed identity access to Microsoft Foundry
- Access to the existing VNet subnets and Log Analytics workspace
- Entra app-registration permissions for register-app Easy Auth, either for the operator or
  through a separate Entra administrator handoff

The operator should have the following customer-specific values available:

- Existing APIM resource group and APIM name
- Subscription, tenant, and deployment region
- Private Endpoint subnet resource ID
- Container Apps infrastructure subnet resource ID
- Log Analytics workspace name
- Approved Foundry model name, version, SKU, and capacity
- Register-app Entra group IDs, when admin or tier groups are used

Do not send passwords, client secrets, APIM keys, or access tokens through chat. Do not commit
customer-specific deployment values.

## 1. Clone the repository

```powershell
git clone https://github.com/gwexler-msft/Copilot-CLI-BYOK-Azure.git
cd Copilot-CLI-BYOK-Azure
```

## 2. Create the local deployment parameters

```powershell
Copy-Item infra/poc-existing.parameters.example.json `
  infra/poc-existing.parameters.json
```

Replace every `<PLACEHOLDER>` in `infra/poc-existing.parameters.json`. This local file is
excluded from Git.

## 3. Select the target cloud and subscription

For Azure Commercial:

```powershell
az cloud set --name AzureCloud
```

For Azure Government:

```powershell
az cloud set --name AzureUSGovernment
```

Then authenticate and verify the target subscription:

```powershell
az login
az account set --subscription '<SUBSCRIPTION_ID>'
az account show
```

## 4. Run the read-only preflight

```powershell
$rg = '<EXISTING_APIM_RESOURCE_GROUP>'
$sub = '<SUBSCRIPTION_ID>'

./scripts/deploy-poc-existing.ps1 `
  -Mode Preflight `
  -ResourceGroup $rg `
  -SubscriptionId $sub
```

This command makes no Azure changes. After any required redaction, share the console output with
the deployment team. Resolve every preflight error before continuing.

## 5. Generate and review the deployment preview

```powershell
./scripts/deploy-poc-existing.ps1 `
  -Mode Preview `
  -ResourceGroup $rg `
  -SubscriptionId $sub
```

Review the generated file:

```text
.validation/poc-existing/what-if.json
```

Stop at this point until the preview has been reviewed and approved. The script rejects
destructive, replacement, or unsupported changes unless they are explicitly approved and
reviewed.

## 6. Apply the approved deployment

After approval:

```powershell
./scripts/deploy-poc-existing.ps1 `
  -Mode Apply `
  -Approve `
  -ResourceGroup $rg `
  -SubscriptionId $sub
```

If deployment fails, do not automatically retry it. Retain the console output and the exact
failed Azure deployment operation for review.

## 7. Create the central-DNS handoff

```powershell
./scripts/deploy-poc-existing.ps1 `
  -Mode Dns `
  -ResourceGroup $rg `
  -SubscriptionId $sub
```

This creates:

```text
.validation/poc-existing/dns-handoff.json
```

Provide this file to the DNS team through the customer's approved internal channel. It contains
private IP addresses and must not be committed to Git.

The DNS team must create the listed A records. Before continuing, verify that every generated
FQDN resolves to its expected private endpoint IP from the in-VNet execution environment.

## 8. Finalize the register application

After central DNS is resolving:

```powershell
./scripts/deploy-poc-existing.ps1 `
  -Mode FinalizeRegister `
  -Approve `
  -ResourceGroup $rg `
  -SubscriptionId $sub
```

This phase:

- Builds and pushes the register-app image
- Updates the Container App revision
- Creates or reuses the Entra application registration for Easy Auth
- Stores the Easy Auth client secret in Key Vault
- Applies the final Easy Auth configuration

An Entra administrator may need to run the manual command displayed by the script if the
deployment operator lacks directory-write permissions. Retain the displayed instructions and
do not rerun the deployment blindly.

## 9. Run the POC smoke test

```powershell
./scripts/deploy-poc-existing.ps1 `
  -Mode Smoke `
  -ResourceGroup $rg `
  -SubscriptionId $sub
```

The smoke test verifies:

- Model discovery
- Chat Completions
- Responses API
- Missing subscription-key rejection
- Register-app reachability

The results are written to:

```text
.validation/poc-existing/smoke.json
```

## POC completion criteria

The POC is complete when:

1. Every private endpoint FQDN resolves through central DNS.
2. Model discovery returns the approved model.
3. Chat Completions and Responses return successful results.
4. Requests without a valid APIM subscription key are rejected.
5. The register app is reachable through its private endpoint.
6. The register app can issue a developer APIM subscription and usable client configuration.
7. A smoke result has been retained for deployment acceptance.

## Important operational boundaries

- Use subscription-key authentication for the initial POC. Entra JWT and Okta are follow-on
  authentication work.
- Keep central DNS for the first POC. Private DNS-zone migration is a separate approved change.
- Do not run `infra/main.bicep` against the customer's existing estate.
- Do not place credentials or customer-specific parameter values in the repository.
- Do not retry a failed write blindly; investigate the exact failed operation first.
- The temporary `smokeSubscriptions` entries should be removed or formally approved after one
  developer has validated the register-app flow.
