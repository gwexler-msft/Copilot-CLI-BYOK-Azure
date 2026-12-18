# BYOK Proxy on Container Apps

Tracking: GitHub issue #138 (follow-up to the VM implementation in #115).

Status: **Deployed and HTTP-protocol validated in the private Government target on 2026-10-19.**
This is a bounded engineering smoke test, not production sizing, compliance certification,
or acceptance of every IDE/provider version.

Current validation:

Actual Visual Studio/IntelliJ provider acceptance, other model capabilities, long streams,
load/capacity, and rollback still require their own validation. The older pilot evidence below
is historical and does not expand this acceptance scope.

Historical evidence: **an earlier Government pilot proxy was deployed alongside the register app in its private-endpoint environment on 2026-09-17; basic runtime checks passed.** The final app used the proxy name; the original runner-hosted and temporary relocation copies were removed after testing. Existing VM deployments
remain unchanged. This alternative removes the customer-managed proxy VM, not the need for
private networking. Clients can be **any supported OpenAI-compatible provider**, including
capable Visual Studio and IntelliJ providers or extensions. See the
[common connection contract](README.md#client-connection). A GitHub Copilot service connection
or a custom ACP agent is not automatically this provider path.

```text
OpenAI-compatible client -> private ACA HTTPS ingress -> nginx -> private APIM -> Foundry
```

The pilot passed private HTTPS model discovery and chat for two subscription tiers, missing/invalid
key rejection, incremental SSE with `[DONE]`, health checks, and unrelated-path rejection. The
existing in-VNet Windows demo VM reached both endpoints; the laptop could not reach ACA ingress.
An in-VNet workspace query confirmed distinct request and auto-route metrics for both test users.
This is not final production acceptance: actual IDE use, long-running/idle streams, large contexts,
concurrency, cancellation, and revision draining still need testing. Keep the VM available while
evaluating Container Apps. Concrete endpoint values belong in local deployment outputs, not Git.

The opt-in [shared caller implementation](README.md#shared-caller-authentication) and raw-header
njs guard added afterward are **not covered by that historical pilot result**. They remain local
engineering changes. No-push tests on 2026-09-23 passed the actual main and standalone nginx
images, including 33 selector cases and 88 real forwarding/TLS/conflict checks per runtime across
four configurations. APIM accepted all sixteen main/standalone/wizard policy consumers in both
clouds behind mandatory diagnostic denials. Full feature execution, a package deployment and
end-to-end acceptance remain open; no image was published and no pilot was upgraded.

## What This Deploys

- One Container App in an **existing private, VNet-integrated environment** and existing RG.
- nginx translates each developer's Bearer key to `api-key`. APIM still validates subscriptions.
- Only the configured `/proxy/` prefix is forwarded; `/healthz` is an unauthenticated local probe.
- Upstream APIM TLS certificate verification is enabled, with gateway hostname used for Host/SNI.
- Unbuffered request/response forwarding, one warm replica, HTTP concurrency scaling (20 requests
  per replica), and at most three replicas by default. Warm replicas reduce cold starts, not all
  platform restart delays. This is not an HA guarantee.
- Optional APIM configuration using the existing shared module, including telemetry and products.

No VM, NIC, environment, subnet, registry, Foundry resource, or resource group is created.
Anonymous image pulls create no identity or role assignment. Setting `acrName` opts into a
new dedicated user-assigned image-pull identity and an `AcrPull` assignment scoped only to that
existing registry. Both are managed in `acrResourceGroup` (defaults to the proxy RG). No APIM
or Foundry roles are granted to the proxy, and the registry configuration is not changed.
The pull identity uses `identitySettings.lifecycle=None`, so it is available to the platform
for image pulls but not to code in the proxy container. No Entra app registration or Easy Auth
configuration is needed.
DNS is customer-managed by default; `configurePrivateDns=true`
explicitly adds the internal environment's private DNS zone, wildcard A record, and a
non-registering link to that environment's VNet in the proxy resource group. Do not enable it
over a zone managed by another deployment. Supply an approved nginx image through the required `proxyImage`
parameter; there is no implicit public image dependency. Configuration is mounted through an ACA
secret volume, but contains **no developer or backend keys**. Its hash is
part of the revision template so a configuration change rolls the app. Image/config maintenance
is still the customer's responsibility. Access logs omit query strings and authorization headers;
do not enable verbose logging or request-body capture for inference traffic.

## Mandatory Go/No-Go Gate

The network/platform owner must confirm all of the following before deployment:

| Requirement | PASS condition |
| --- | --- |
| Cloud and region | The target cloud supports the ACA environment, API version, container sizing, probes, and scaling configuration. Confirm Government support in the actual region, not by assuming Commercial parity. |
| Environment | An existing healthy VNet-integrated environment has a route to APIM. Default `environmentIngressMode=internal` requires internal ingress. Opt-in `privateEndpoint` requires an external environment, public access Disabled, and an approved/provisioned Private Endpoint. |
| Private client path | Developer workstations reach the environment's internal ingress IP on HTTPS via the VNet, peering, VPN, or ExpressRoute. Bastion management alone is not application connectivity. |
| DNS | The ACA app's default hostname resolves privately from developer networks. Use customer-managed DNS or the explicit `configurePrivateDns` option for the environment VNet; customers still own forwarding from other networks. No per-replica A-record reconciler is required. |
| APIM | Classic Internal APIM; the configured private IPv4 address is a current gateway VIP. Private-endpoint-only APIM is not implemented in this proof of concept. |
| TLS | The configured hostname matches a gateway hostname, and APIM presents a certificate trusted by the nginx system CA bundle. Private-CA custom domains require an approved image with that CA installed; do not disable verification. |
| Image delivery | The environment can pull the approved image anonymously, or `acrName` selects an existing reachable ACR in `LegacyRegistryPermissions` mode. The deployment creates a dedicated pull identity and registry-scoped `AcrPull`, not registry passwords. Do not change an existing registry's network or authorization mode. Verify the image exists and pin its immutable digest. |
| Access | Deployment identity can deploy into the proxy RG, read/join the environment, and read APIM. With APIM configuration enabled, it also needs APIM write permissions and read access to the existing App Insights. |
| Streaming budget | The ingress timeouts and request-size limits fit real client requests, including delayed first tokens, silent reasoning intervals, large contexts, and SSE. A 600-second nginx read timeout does not override ACA or APIM limits. |

**Important:** app-level `external: true` means publish at the environment boundary. An internal
environment is VNet-only; the supported external-plus-PE mode blocks public access at the environment.
Setting
the app to internal ingress would restrict its default hostname to other apps in that environment.
This distinction must be tested when revisiting the earlier ACA 404 observations; those observations
do not prove that all internal-environment configurations are unusable.

The deployment helpers enforce the control-plane subset of this gate before running what-if or
create. They do not change cloud or sign in. Use an already authenticated, cloud-pinned terminal.
The top-level template also reads the environment's actual topology, subnet and PE settings and passes
the result to a nested parameter that accepts only `true`, rejecting a public environment before
the app is created. **Use the helpers rather than deploying the child module directly**: the
helpers additionally validate APIM topology, gateway inputs, and existing API authentication.
Environment changes after validation require repeating the gate.

## Prepare and Preview

Use `containerapp.parameters.example.json` as the shape for a local
`containerapp.parameters.json` (gitignored). Populate environment, existing RG, APIM gateway, and
location values locally. Do not commit identifying values or credentials.

Prefer the register application's environment for application workloads; keep CI runners separate.
For its external-plus-PE topology, explicitly set `environmentIngressMode=privateEndpoint` and
`configurePrivateDns=false`. Reuse its existing PE, DNS zone and VNet link; the internal-mode DNS
option must not be used here. Relocation requires a separately named app for overlap testing because
an existing app cannot move between environments. Keep the prior proxy until retirement is approved.

Set `proxyImage` to an approved nginx image, preferably pinned by digest.
For private ACR, also set `acrName` and, when different from the proxy RG, `acrResourceGroup`.
The image hostname must match that registry's `loginServer`; Government uses `.azurecr.us`.
`imagePullIdentityName` defaults to `id-byok-proxy-pull`; choose a different name for independently
owned proxy deployments. Existing registry credentials and existing application identities are
not reused or modified. Allow time for a newly granted pull role to propagate before startup.
If the deployer cannot create role assignments, an administrator can grant `AcrPull` through
the registry's **Access control (IAM)** page: choose **Managed identity**, then **User-assigned
managed identity**, and select the dedicated proxy identity. The identity can exist before the
Container App; it is not the registration app's identity. Set `configureAcrPullRole=false`
after that grant. The helpers verify the identity and exact registry-scoped role, while the
app deployment skips RBAC writes. Changing this flag does not remove an existing role.
It must include the standard `/etc/nginx/conf.d` layout,
`/usr/lib/nginx/modules/ngx_http_js_module.so` and `/etc/ssl/certs/ca-certificates.crt`. The template
loads njs explicitly and mounts the shared raw-header guard beside the configuration. Slim images
without njs fail startup. Do not assume MCR mirrors every upstream nginx release:
the proposed `1.28` mirror tag returned 404 during preparation. This package installs no packages
at container startup; the deployment template does not build or publish an image.

### Daemonless image preparation on Windows

The solution-local .NET SDK 10.0.401 includes
`Containers\containerize\containerize.dll`. It can package an existing Linux nginx image
without Docker, WSL, a build VM, or a dummy .NET application. It cannot execute Dockerfile
`RUN` steps: select an approved full nginx base that already includes njs and CA certificates.
Do not use a slim image without checking its actual contents.

For a private registry, reuse the protected, short-lived ACR credential-file procedure in the
[local review guidance and exclusions](../../docs/local-review-guide.md).
This is an SDK input, not a Docker installation. Keep the file outside the build context,
restrict its filesystem permissions, never print its contents, and remove it in `finally`.
Use the operator's ACR credential to publish; the proxy's pull identity is for image pulls only.
Reuse only that runbook's credential setup and cleanup, not its registration-app publish or update commands.

When direct anonymous Docker Hub pulls fail in the SDK's credential provider, an authorized
operator can first import the approved Linux amd64 base by digest into a **new** ACR repository.
Registry import is a server-side copy, not ACR Tasks or a VM build. It must work with the
registry's existing network/trusted-services policy; do not enable public network access,
change its authorization mode, or open a firewall to make it work. The SDK can then read the
private mirror using the operator's short-lived ACR credential.

With `$sdk` pointing to the local SDK directory and `$dotnet` to its local host, the essential
builder arguments are:

```powershell
& $dotnet "$sdk\Containers\containerize\containerize.dll" $emptyContext `
  --baseregistry $registryHost --baseimagename $baseRepository `
  --baseimagedigest $approvedBaseDigest `
  --repository byok-proxy --imagetags $newImageTag `
  --workingdirectory /app --rid linux-x64 `
  --ridgraphpath "$sdk\PortableRuntimeIdentifierGraph.json" `
  --entrypoint nginx --entrypointargs=-g `
  '--entrypointargs=load_module /usr/lib/nginx/modules/ngx_http_js_module.so; daemon off;' `
  --generate-labels --generate-digest-label --image-format OCI `
  --archiveoutputpath $archivePath
```

Use an empty context: the template mounts nginx configuration and the credential guard separately,
so no application code, developer keys, or registry credentials need to enter an image layer.
`/app` is the container working directory; using `/` with an empty context fails in this SDK.
Before publishing, inspect the OCI archive for Linux amd64, the pinned base digest, nginx, njs,
the CA bundle, the configuration directory, and the explicit startup command. Verify layer hashes
and that the added application layer is only the empty directory. For publication, replace
`--archiveoutputpath` with `--outputregistry $registryHost`, keep the same approved base and
startup arguments, and use a new tag without overwriting existing tags. Resolve and deploy the
published immutable digest, not a mutable tag. This preparation does not prove live runtime
or IDE acceptance.

### Existing or dedicated APIM API

The default `configureApim=false` and `existingApiName=byok-proxy` require an existing API with the same path,
`subscriptionRequired=true`, and subscription header `api-key`. This mode changes **only the proxy**
plus any explicitly enabled image-pull resources, and preserves API ownership in Terraform,
Bicep, or another deployment.

For the lowest-impact deployment against an existing gateway, set `existingApiName` to its API
resource name and `proxyApiPath` to that API's path. For example, an existing
`copilot-byok-foundry` API at `openai` uses `existingApiName=copilot-byok-foundry`,
`proxyApiPath=openai`, and `configureApim=false`; the client URL ends in `/openai/v1`.
No API, policy, backend, named value, product, or APIM identity is changed. The selected API
must satisfy the helper's admission checks. Caller JWT preparation is not an implicit upgrade
of an existing API. The proxy forwards each developer's credential; its image-pull identity
does not authenticate inference calls to APIM.

For a **new Bicep-managed API**, set `configureApim=true` and add wrapped parameter values for
`existingBackendName`, `appInsightsName`, and `appInsightsResourceGroup`. Supply all desired product
and routing settings from the existing VM entry point: `existingProductName`,
`additionalProductNames`, `apiVersion`, `autoRouteSentinel`, `autoRouteMiniDeployment`,
`autoRouteFullDeployment`, `autoRouteLengthThreshold`, and `autoRouteAmbiguousBand`. Omitting these
uses the same shared-module defaults, not the settings from a previous deployment.

For side-by-side VM and Container Apps hosting, deploy the shared API once with the VM entry
point and keep `configureApim=false` here. Both proxies still send each user's subscription key
to APIM. Bicep API deployments can opt into `foundryAuthMode=managedIdentity` for the
APIM-to-Foundry hop when backend key authentication is disabled. The existing APIM identity needs
appropriate Foundry data-plane RBAC; no proxy identity or direct proxy-to-Foundry route is added.
Key authentication remains the default. Container Apps is the intended final option after
runtime acceptance; retaining the VM is an independent opt-in choice.

Only one IaC deployment/state should own the APIM API. Do not enable `configureApim` over a
Terraform-owned API. Where the existing backend does not carry its own credential, set
`FOUNDRY_API_KEY` securely in the local environment before using `configureApim=true`. Helpers pass
it as a secure ARM parameter and never print it; do not use shell tracing/debug logs. The value is
still present in the child CLI process arguments, as with the existing deployment helpers.

From this directory, with PowerShell 7+ and Azure CLI:

```powershell
./deploy-containerapp.ps1 -ParametersFile ./containerapp.parameters.json -ValidateOnly
./deploy-containerapp.ps1 -ParametersFile ./containerapp.parameters.json
```

Or with bash, jq, and Azure CLI:

```bash
./deploy-containerapp.sh --parameters-file ./containerapp.parameters.json --validate-only
./deploy-containerapp.sh --parameters-file ./containerapp.parameters.json
```

The second invocation defaults to **what-if**, not deployment. Review its changes and obtain the
resource owner's approval. After the network gate passes and deployment is approved:

```powershell
./deploy-containerapp.ps1 -ParametersFile ./containerapp.parameters.json -Deploy -NetworkValidated
```

```bash
./deploy-containerapp.sh --parameters-file ./containerapp.parameters.json --deploy --network-validated
```

The deployment prints an HTTPS client base URL, normally ending in `/proxy/v1`. Use it in a
supported OpenAI-compatible provider, with the developer's existing **APIM subscription key**, not a Foundry
key. Keep the existing VM endpoint working until the managed endpoint passes the tests below.

## Local Regression Tests

From this directory, run the dependency-free guard suite with PowerShell 7+:

```powershell
pwsh -NoProfile -File ./tests/deployment-guards.Tests.ps1
```

The 76 cases mock every Azure CLI call and parameter-file read. They cover both private topologies,
APIM subscription authentication, unsafe inputs, failed reads, what-if as the default, explicit
deployment acknowledgement, active-cloud backend lookup, shared caller settings, owner-key inputs
and reused-API admission. No Azure resources are accessed
or changed. This suite exercises the PowerShell helper; Bash runtime parity, nginx, image pulls,
and the live acceptance checks below remain separate validation requirements.

Run the 16 Bash parity guards as well; they also mock Azure:

```bash
bash tests/deployment-guards.Tests.sh
```

The shared parameter guard separately has 13 matching PowerShell/Bash standalone cases. On a
Linux host with nginx, njs, Node.js and OpenSSL, run
`node --test samples/byok-proxy/tests/proxy-credentials.test.mjs` from the repository root
for real forwarding/TLS and credential-conflict tests. A Node-only selector test does not replace
this runtime gate.

## Runtime Acceptance

Run from the actual developer network, with certificate verification enabled:

1. Resolve the ACA hostname to the approved private ingress IP; verify `/healthz` returns 200.
   Also test from outside the private network and confirm the endpoint is inaccessible.
2. With the APIM key in `Authorization: Bearer`, verify `GET /proxy/v1/models` returns the
   expected models and the IDE dropdown populates. No key and an invalid key must return 401.
3. Verify `/openai/v1/models` and unrelated paths return 404 through the proxy. Only the configured
   API prefix and the local health endpoint are exposed.
4. Verify a non-streaming chat and then `stream=true`, including incremental chunks and `[DONE]`,
   rather than one buffered response. Compare with the VM baseline.
5. Exercise delayed first tokens and silent intervals near/beyond four minutes, streams exceeding
   four minutes, representative maximum request bodies, concurrent IDE workloads, and client
   cancellation. Check request failures and backend activity after cancellation.
6. Verify existing per-subscription request metrics, auto-routing decisions, and available token
   usage telemetry. Do not promise new streaming-token metrics from a hosting change.
7. Redeploy a configuration change and verify the new revision becomes ready. Test draining and
   interruption behavior; probes alone do not establish APIM/Foundry reachability.

ACA documentation lists a 240-second default HTTP timeout. Advanced **idle** timeout configuration
(4-30 minutes) requires premium ingress on dedicated workload-profile nodes, with at least two
nodes. Do not assume periodic SSE chunks or nginx's timeout resolve every platform limit; measure
both active streams and idle gaps. Premium ingress is deliberately not enabled by this package.

## Cost and Rollback

One warm Consumption replica has an ongoing cost; scaling and environment logging add usage.
Reuse of an existing environment reduces new infrastructure, but is subject to its capacity and
ownership rules. Premium ingress would introduce dedicated compute costs and needs a separate
decision. This package does not claim a priced saving versus the small VM.

For rollback, point clients back to the retained VM endpoint. With `configureApim=false`, no APIM
rollback is necessary. Do not destroy the Terraform VM stack to remove only its VM: that stack also
owns APIM resources. Any eventual VM retirement or Container App deletion needs explicit approval
and an ownership-aware change plan.

## Current Limits

- Local validation is not a successful deployment or an end-to-end Visual Studio/IntelliJ test.
- New ACA environment/network/Private Endpoint provisioning is not included; existing private topologies are reused.
- Private registry authentication and private CA injection are not included.
- The Terraform route remains VM-only until the managed-hosting runtime proof passes.

References: [ACA ingress](https://learn.microsoft.com/azure/container-apps/ingress-overview),
[private DNS](https://learn.microsoft.com/azure/container-apps/private-endpoints-with-dns),
[advanced ingress settings](https://learn.microsoft.com/azure/container-apps/ingress-environment-configuration).
