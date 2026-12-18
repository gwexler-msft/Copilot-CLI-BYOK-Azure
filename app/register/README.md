# BYOK self-serve register app

## Status — M1 (infra + hosting skeleton)

This milestone ships only the deployable skeleton:

- External Azure Container Apps environment + Container App fronted by Entra Easy Auth
  (`infra/modules/register-app.bicep`).
- A least-privilege user-assigned managed identity + custom APIM role
  (`infra/modules/apim-register-role.bicep`): APIM subscription CRUD + key actions +
  product read only.
- A Blazor placeholder page and the minimal-API route contract (`/healthz`, `/api/*`),
  with the privileged bodies stubbed for later milestones.

Subsequent milestones:

- **M2** — backend: per-dev APIM subscription provisioning
  (gwexler-msft/copilot-cli-byok-azure#65),
  tier gating (gwexler-msft/copilot-cli-byok-azure#67),
  offboarding (gwexler-msft/copilot-cli-byok-azure#72).
- **M3** — frontend + three-artifact local config installer
  (gwexler-msft/copilot-cli-byok-azure#69,
  gwexler-msft/copilot-cli-byok-azure#70).
- **M4** — docs + rollout
  (gwexler-msft/copilot-cli-byok-azure#71).

## Layout

```
app/register/
  Dockerfile            # .NET 10 multi-stage build, Kestrel on :8080
  src/
    register.csproj
    Program.cs          # Blazor Web App + minimal-API wiring
    appsettings.json
    Components/          # App/Routes/Layout/Pages (Blazor)
    Endpoints/           # ConfigEndpoints.cs (route contract)
    Services/            # IdentityContext, ApimProvisioner, TierResolver, ConfigRenderer
    wwwroot/             # static assets
```

## Build / run locally

```pwsh
dotnet build app/register/src/register.csproj
dotnet run --project app/register/src/register.csproj
```

## Onboarding downloads

The VS Code configuration/download section is **hidden by default**, not removed.
`Byok:ShowVsCodeDownloads` defaults to `false`; set `Byok__ShowVsCodeDownloads=true` on the
Container App to show it again. The existing markup, download endpoints, renderer, merge helpers
and platform handling remain intact. This is a UI visibility setting, not an access-control change.
The overview omits download instructions while the section is hidden.

Product selection remains backward compatible by default: an unmatched caller receives
`Byok:DefaultProductId`, currently `byok-standard`. Set
`Byok__RequireExplicitProductEntitlement=true` (or
`registerRequireExplicitProductEntitlement=true` in Bicep parameters) to deny registration and
regeneration unless exactly one configured Entra group maps to an APIM product. Conflicting
matched products always fail closed.

Visible steps are **1 Get your key -> 2 Set the key in VS Code -> 3 Set up IntelliJ ->
4 Manage your access**. When downloads are restored, Configure VS Code becomes step 2,
and the remaining steps automatically become 3, 4 and 5, including their cross-references.
The download behavior below applies when the section is shown or its authenticated endpoints
are used directly.

See the [register runbook](../../docs/register-app-runbook.md) for developer instructions and
configuration and secret-storage details.

## Deploy

For the existing Government production environment with private ACR, use the
[local review guidance and exclusions](../../docs/local-review-guide.md).
That path does not require Docker, ACR hosted-build access, or registry firewall changes.

Provisioned behind the `deployRegisterApp` flag in `infra/main.bicep` and the `register`
service in `azure.yaml`:

```pwsh
azd provision --parameters deployRegisterApp=true
azd deploy register
```

The first provision uses a placeholder image (`mcr.microsoft.com/dotnet/samples:aspnetapp`,
port 8080) so hosting comes up before the Entra app registration exists; supply
`registerEasyAuthClientId` / `registerEasyAuthClientSecret` on a later provision to turn on
the login redirect, then `azd deploy register` to push this image.

Full provisions preserve existing Container App custom domains only when every live binding is
represented in `registerCustomDomains`. The paired pre/post-provision hook refuses an ambiguous or
incomplete domain inventory; targeted `azd deploy register` image updates do not alter ingress.
