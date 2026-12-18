# Terraform translation of the BYOK infrastructure

This directory is the Terraform deployment surface corresponding to `infra/main.bicep`, `infra/production-register.bicep`, `infra/group-usage-notifications.bicep`, and the deployment modules under `infra/modules`.

The configuration is intentionally split along the same functional boundaries as the Bicep deployment:

| Terraform module | Bicep surface |
| --- | --- |
| `foundation` | observability, network, firewall/VPN subnets, cognitive/private DNS zones, NAT, and shared egress controls |
| `cognitive` | classic AOAI, Microsoft Foundry, regional backend-pool accounts, RAI policies, deployments, and private endpoints |
| `apim` | internal APIM, Application Insights/log diagnostics, named values, backends, policy fragments, APIs/operations/policies, products/subscriptions, JWT product, and group-quota alerts |
| `access` | test VM/Bastion, GitHub runner identity/KV/job/RBAC, subkey-proxy ACI, and isolated private-client peering validation |
| `register` | `production-register.bicep`: APIM custom role, Key Vault, ACR/agent pool, Container Apps environment/app/auth, identities, and RBAC |
| `notifications` | group-usage ACA Job, workload/health identities, custom query roles, RBAC, and health alert |

## Use

1. Authenticate to the intended Azure cloud and select a subscription. This repository's solution-local Azure CLI convention still applies to scripts that invoke Azure CLI:

   ```powershell
   & .\scripts\Use-LocalTools.ps1
   az account show
   ```

2. Copy `terraform.tfvars.example` to an ignored local filename and replace only non-secret example values. Supply client secrets, GitHub credentials, VM passwords, response-owner keys, and notification payloads through an approved secret mechanism such as a CI secret store or environment variables; do not put them in source control.

3. Initialize and review from the repository-root `infra-terraform` directory:

   ```powershell
   terraform init
   terraform fmt -check -recursive
   terraform validate
   terraform plan
   ```

No backend is declared. Select and configure a remote state backend in the consuming deployment environment; do not create or check in local state. The checked-in `.gitignore` excludes state, plans, local tfvars, `.terraform`, and lock files.

## Mapping decisions

- `azurerm` is used for stable first-class resources (VNet/subnets, DNS, RBAC, Key Vault, ACR, VMs, action groups, and similar resources).
- `azapi` is used where the selected AzureRM provider does not faithfully expose the required resource/API shape: APIM children and backend pools, ACR agent pools, Foundry/RAI/deployments, Container Apps environments/jobs/auth, Bastion, scheduled-query rules, and selected preview API versions.
- Existing APIM XML policies are read from the repository rather than copied. Foundry/AOAI group-usage and prompt-telemetry injection mirrors the Bicep string transformations, while named values supply routing, quota, and cross-cloud behavior.
- API operations, native product limits, JWT admission, backend URL/pool naming, VNet CIDRs, private DNS records, model-deployment serialization, and opt-in runner/register/notification conditions retain the Bicep intent.
- The `register` module is independently optional. It can also be instantiated for the shared ACR when only the ACR runner image is required, matching `deploySharedAcr` in `main.bicep`.
- The notification module accepts resource IDs for an existing ACA environment, ACR, Log Analytics workspace, and action group; secrets remain sensitive Terraform inputs and are never included in the example tfvars.

## Translation gaps and operational differences

- Azure's Bicep/ARM `uniqueString(...)` algorithm is not reproducible by a Terraform language built-in. The suffix is therefore stable only within a retained Terraform state (`random_string` keepers: subscription, environment, location). An existing Bicep estate cannot be adopted solely by resource name prediction; perform an explicit `terraform import` plan before cutover.
- Bicep's subscription/resource-group deployment scopes and deployment-history semantics do not exist in Terraform state. Cross-scope role definitions and assignments use explicit provider scope arguments; the deploying identity therefore needs the same subscription and resource-group permissions as the Bicep deployment.
- APIM's Bicep `@batchSize(1)` controls are represented by Terraform dependency edges, but Terraform can still schedule unrelated APIM child writes concurrently. For a service that returns stale-ETag errors during a large first apply, use a narrow second `apply`; do not mix a Terraform apply with a concurrent Bicep provision.
- The checked-in policy source remains authoritative. Terraform reproduces the normal policy composition and rollout inputs, but Bicep-only modules that intentionally patch an already-reviewed ETag/policy baseline (`apim-foundry-caller-rollout`, `apim-caller-upgrade`, and group-usage rollout helpers) are not a safe unattended diff primitive in Terraform. Import the service and review the Terraform plan/policy diff before enabling `caller_auth.rollout` or replacing a live reviewed rollout.
- `servicePrincipalFederated` commercial backend policy behavior is preserved through named values and source XML, but the external commercial tenant's service-principal federated credential cannot be created by this Azure subscription configuration. It remains an explicit cross-tenant prerequisite/sign-off, as in the Bicep design.
- The Azure Firewall translation includes the shared firewall/public IPs, approved FQDN and DNS collections, and default route associations. The source Bicep contains a more environment-specific FQDN/cidr renderer; review the generated policy rule collection whenever optional APIM/runner egress destinations change. This costed component remains disabled by default.
- The private-client access path is an isolated validation aid, not a steady-state route. It updates existing subnet NSG associations and creates both sides of a peering; plan that action against disposable client/gateway networks and review the exact plan before apply.
- Notification health detection verifies job/reporting and mail-submission signals. It does not prove inbox delivery, model quality, quota depletion, or unobserved customer acceptance.
- Terraform cannot embed Bicep's mutable ARM deployment guard conditions. The configuration uses explicit booleans and resource counts instead; changing a condition that controls an immutable subnet, ACA environment, APIM VNet mode, or Key Vault networking can require recreation. Review plans carefully.

## Verification scope

The configuration passes `terraform fmt -check -recursive` and `terraform validate` with Terraform 1.11.4. No plan or apply is part of this source translation. Provider initialization and static validation do not prove deploy-time behavior; several generic `azapi` bodies and Azure preview APIs can only be fully checked by ARM during an explicitly authorized plan/apply.
