# Uniform developer authentication: Okta + JWT

**Planning baseline: 2026-10-08.** The target is one developer-facing authentication
experience across clients and operating systems: **sign in with Okta, then use the private
AI gateway without acquiring, copying or rotating an API key.**

This document proposes **Authentication Phase 1** and records its delivery gates. It does not
enable Okta, change an approved client boundary, remove existing keys or certify a release.
It is separate from the content-safety/budgeting phases elsewhere in the roadmap.
The authentication contract remains the implementation and rollout record.

## Decision summary

- **End state:** every supported inference client uses managed Okta sign-in and renewable,
  gateway-audience access JWTs. OS-specific installation is acceptable; OS-specific
  authentication choices and key-acquisition instructions are not.
- **Recommended Phase 1:** package one Okta/JWT workflow around the renewable Copilot CLI.
  Include CLI-backed editor integrations only after their actual launch and renewal paths pass.
  Target Windows, macOS and desktop Linux, but publish support per tested client/OS combination.
- **No key fallback for the new cohort.** An unvalidated client is not yet supported by this
  experience; developers are not told to get a key or paste a JWT to make it work.
- **Existing key clients remain a compatibility track**, managed by operators during migration,
  not a second onboarding choice for new developers.
- **Full native-editor parity is not a Phase 1 promise.** If native VS Code Chat/Agent and native
  IntelliJ AI Assistant must all be keyless in Phase 1, additional integration design and scope
  approval are required. Limiting supported surfaces is preferable to disguising that gap.

## 1. The developer contract

These are proposed experience labels, not claims that new buttons or commands already exist.

1. **Install the approved package** for the workstation. It supplies a nonsecret, pinned
   environment/client profile; the developer does not choose `subscriptionKey`, Entra or Okta.
2. **Sign in with Okta** in the system browser and satisfy customer MFA/device policy.
   The package acquires the gateway access token and protects the renewal grant locally.
3. **Open an approved client** and use the private gateway. The client/helper obtains a usable
   access token for requests, renewing it before expiry without interrupting normal sessions.
4. **Sign in again when required**, using the same entry point. Interactive recovery happens
   outside the model request/ACP protocol, not through a pasted token or a browser on every request.
5. **Sign out** through the same managed experience. Local credentials are removed and remote
   refresh-grant revocation is attempted; unsuccessful remote revocation needs operator follow-up.

The published developer quickstart must have **zero steps to obtain, display, paste, store or
regenerate APIM/model keys or raw tokens**. Issuer, audience, client ID, scope, cloud profile and
credential headers are platform-owned configuration. Existing low-level helpers remain operator
and diagnostic interfaces; their token stdout must never become a developer onboarding step.

Uniform experience does not mean sharing token caches between machines, OS users or clouds.
Each execution host/user has its own protected grant. Browser SSO can reduce prompts but does not
guarantee one lifetime login, bypass MFA or make a remote process use the laptop's credentials.

## 2. Identity and trust boundaries

| Path | Who authenticates the user / issues the gateway token | Delivery interpretation |
|---|---|---|
| **Direct Okta JWT: working target** | Okta sign-in; customer custom authorization server issues an API access JWT | Gateway validates the exact Okta issuer, signing keys, audience, lifetime, scope and permitted delegated user/client. Customer acceptance is mandatory. |
| **Okta federated to Entra** | Okta sign-in; Entra issues the API access JWT | Can preserve an Okta-looking sign-in, but requires Entra identities/permissions and tenant/cloud federation acceptance. It is not direct Okta validation. Use only after an explicit platform/customer decision, never as a hidden Phase 1 fallback or developer choice. |
| **Gateway to Foundry/AOAI** | APIM managed identity obtains its separate backend token | Unchanged by either user-token path. Caller JWTs and keys are stripped; the backend does not need to trust Okta. |

Direct Okta requires a licensed/approved **custom authorization server**, a public/native app
with authorization-code + PKCE and refresh-token grants, approved loopback redirect, gateway
audience and `cli.invoke` scope. The current helper/validator also requires the configured `cid`
and matching immutable user-ID `sub`/`uid` claims. An ordinary Okta ID token, org-server token,
Azure management token or shared desktop client secret is not a substitute.

Clients need approved IdP sign-in/token connectivity; APIM needs discovery/JWKS connectivity
and tested signing-key rollover. The private model data plane does not make the IdP private.
Commercial and Government require separate reviewed trust, access and compliance profiles.
Equivalent UX does not mean accepting one token in both clouds or switching an Azure CLI cache.

### Sign-ins that this contract does not automatically replace

- GitHub product entitlement, repository access and Git operations, where required by the client.
- VPN/private-network access and workstation/VDI sign-in.
- MCP/tool authorization. Tool traffic is a separate plane; an inference JWT does not grant every tool.
- The existing registration portal's Entra session, which currently provisions subscription keys.
  Phase 1 must not send the new JWT cohort through **Register / Get my key**.

## 3. What exists versus what is accepted

| Component | Existing evidence | What must not be inferred |
|---|---|---|
| Same-endpoint key/Entra JWT gateway | Implemented; approved pilot coexistence/control-plane rollout and dev smoke recorded | Not universal client, security, retained-object rollback or production acceptance |
| Direct Okta gateway and helper | Opt-in validator/configuration, PKCE, encrypted cache and renewal fixtures exist; default off | No real customer Okta/MFA/refresh-policy acceptance; Entra success does not prove Okta |
| Copilot CLI renewal | CLI 1.0.85 credential-command and Government Entra actual-expiry/Responses evidence exist | Not an Okta acceptance pass or proof for every CLI version, OS, editor or cloud |
| Protected Okta storage | Windows keystore round-trip was recorded; mocked fixtures cover helper behavior | Not a macOS/Linux native-keystore or customer-managed-device acceptance pass |
| Pinned editor launcher | Real-CLI HTTPS ACP fixture renewed and rejected failed-helper output | Not proof that the installed VS Code/IntelliJ UI actually launches that runtime/helper |
| Native editor providers | Current approved compatibility path is per-user APIM keys | Secret storage and header interpolation do not provide Okta OAuth acquisition/renewal |
| Registration app/installers | Entra-authenticated key provisioning/configuration exists | No shipped keyless Okta enrollment facade or automatic Okta offboarding |

Evidence is summarized from the authentication contract,
client capability record and
[Okta helper](../scripts/okta/README.md), not from new live probes.
Gateway support, helper implementation and supported developer experience are three separate gates.

## 4. Client scenario matrix

**Candidate** means realistic Phase 1 scope after acceptance, not supported today by assertion.
**Conditional** means include only if the exact runtime/integration passes the same gates.
**Deferred** means no key/token workaround in the new cohort's quickstart.

| Client / surface | OS / execution context | Current constraint | Authentication Phase 1 | End-state requirement |
|---|---|---|---|---|
| Copilot CLI in a standalone terminal | Windows, macOS, desktop Linux | Renewable credential-command path exists; direct Okta acceptance remains open | **Candidate core.** One managed profile/sign-in/launch path | Renewable Okta JWT on all required model, utility and discovery requests |
| Copilot CLI in VS Code's integrated terminal | Windows, macOS, desktop Linux | A terminal-launched CLI is not native VS Code Chat/Agent | **Candidate core**, validated inside that terminal | Same CLI identity and renewal; do not describe it as native-editor parity |
| VS Code integration demonstrably using the configured native CLI | Windows, macOS, desktop Linux | The shared-session [ACP extension design](vscode-acp-extension.md) is approved, but the intended executable/helper, native Chat dispatch and renewal path still require acceptance | **Conditional** on actual editor acceptance | Same sign-in contract, continued-session expiry and failure recovery |
| Native VS Code Custom Endpoint Chat / ordinary Agent using that provider | Windows, macOS, Linux | Static secret-backed `apiKey`; no accepted Okta renewal integration for this gateway | **Deferred** for the keyless cohort; existing key use remains compatibility-only | Supported OAuth/credential hook or separately approved managed integration; no pasted JWT |
| Native VS Code Background / Agent Host sessions | Windows, macOS, Linux | Agent Host BYOK/model bridging is not proof of the CLI's credential-command path | **Deferred unless separately proven**; prior native-UI acceptance requirement remains open | Validate the actual bridge/runtime and token lifecycle, not an inherited terminal environment |
| IntelliJ custom Copilot CLI ACP agent | Windows, macOS, desktop Linux | Launcher/ACP evidence exists independently of actual IDE launch | **Conditional** on actual IntelliJ acceptance | Same pinned CLI/helper, expiry, recovery and private routing |
| Native Visual Studio OpenAI / IntelliJ AI Assistant providers | Windows, macOS, Linux where the vendor supports the client | Existing per-user key profiles use the [generic ACA proxy](../samples/byok-proxy/CLIENTS.md); it is not an Okta token broker | **Deferred** for the keyless cohort | Supported renewable credential integration or separately approved adapter |
| Other OpenAI-compatible/Bearer-only IDEs and extensions | Any vendor-supported desktop OS | Ability to send a header says nothing about OAuth/renewal or request coverage | **Deferred by default**; individually admit only after equivalent evidence | Integrate the common sign-in lifecycle without distributing APIM keys |
| SDKs, curl and direct API utilities | Supported execution host | Can present a valid JWT, but raw token handling is not the developer experience | **Operator diagnostics only** unless a managed helper integration is explicitly accepted | One managed credential source; no token-copy instructions |
| Anthropic-wire routes/clients | Any OS | New shared authentication was explicitly deferred; current auth remains unchanged | **Deferred**; Foundry/AOAI acceptance does not cover these routes | Separate protocol, token-metering and renewable-auth acceptance |
| Browser-only VS Code / hosted workspaces | Browser plus remote execution host | Private routing, browser OAuth, remote runtime and storage need separate design | **Deferred by default** | Same user contract with approved network and token handling in the actual execution host |

Changing the UI label from Chat to Agent, or selecting BYOK in Agent Host, does not change
the underlying provider's authentication capability. Native VS Code's built-in Azure provider
uses a Cognitive Services token path, not this gateway's custom audience, and is not a drop-in
Okta solution.

### OS and execution-host scenarios

| Scenario | Required behavior / delivery boundary |
|---|---|
| Windows desktop | PowerShell entry points, supported Node.js/CLI dependencies and Windows Credential Manager; test as the signed-in user, not Run Command/SYSTEM. This is the initial reference acceptance platform, not proof for other OSes. |
| macOS desktop | Bash entry points and macOS Keychain; test native installation, locked/unavailable keychain, browser callback and real renewal. The shared ACP Bash launcher additionally requires PowerShell 7.4+. |
| Linux desktop | Bash entry points and a working user Secret Service session; no plaintext/in-memory fallback. Test the distribution/desktop/keyring combinations actually in the fleet. The shared ACP launcher additionally requires PowerShell 7.4+. |
| WSL2, Remote SSH or dev containers | The execution host owns its callback, protected grant, dependencies and private routing. Host Windows/browser success does not certify Linux/remote renewal. **Defer until an explicit host-specific flow is accepted**; do not copy caches or forward raw tokens. |
| Interactive VDI / managed test VM | Treat as its own workstation/user. Accept only with working browser callback, persistent protected storage and private access; test session reconnect/profile reset. A laptop pass is not VM evidence. |
| Headless host / no browser or usable keystore | Current direct Okta helper expects browser PKCE plus loopback and protected storage. It does not implement an Okta device-code alternative. **Deferred**, unless a separately approved interactive/session design satisfies those requirements. Entra device-code capability is not Okta device-code support. |
| CI, scheduled jobs and service accounts | Current caller contract is delegated-user, not app-only/client-credentials. **Separate workload-identity design**, not a developer token, shared user or API-key exception. |
| Off-network laptop / VPN disconnected | Fail with private-access guidance; sign-in alone cannot fix DNS/routing/TLS. No public model endpoint or SaaS fallback. |
| Multiple devices, users or clouds | Separate protected grants/profiles; same logical user contract. Never share caches or silently adopt a different user/issuer. |

## 5. Session and recovery scenarios

| Event | Uniform user outcome | Required technical behavior |
|---|---|---|
| First enrollment | Install, then **Sign in with Okta** | Platform assigns access and pins the nonsecret profile; browser PKCE/MFA; no key provisioning step |
| Routine launch / existing browser SSO | Open the approved client; authenticate only if needed | Reuse a usable protected grant; SSO does not bypass current IdP policy |
| Access-token expiry during a long session | Continue normally while renewal is allowed | Obtain a renewed token in the same session; do not require manual helper execution or restart |
| Refresh grant expired/revoked, or MFA required again | Clear **Sign in again** guidance through the same entry point | No credential output on failure, no model request from failed acquisition, no key/other-issuer fallback |
| Wrong/unassigned user or changed group/tier | **Access not granted** guidance and operator escalation | Exact user/client/scope validation; token acquisition is not authorization. Claim changes can require a newly issued token and propagation; repeated login is not a universal 403 remedy. |
| IdP/JWKS outage, locked keystore or corrupt cache | Explicit connectivity/storage/recovery error | Respect cached-token validity and trust rules; fail when no usable credential can be obtained/validated. Never extend token lifetime or weaken validation. |
| Gateway 401 / 403 / 429 | Distinguish authentication, authorization and quota failures | Do not classify every denial as expiry, retry indefinitely, request a key or silently change endpoint |
| Parallel CLI/editor sessions | Same user identity and one sign-in lifecycle per protected host/profile | Serialize refresh-token rotation; preserve per-user quota/ownership and prevent cross-user cache adoption |
| Sign-out / offboarding | Local sign-out; operator explains the residual access window | Clear local cache and attempt refresh revocation. Offline-validated access JWTs can remain valid until expiry; existing APIM keys require separate approved revocation. |

## 6. Realistic Authentication Phase 1 deliverables

1. **One versioned, managed onboarding package and quickstart.** Reuse the existing Okta
   helper and launchers behind a pinned profile/sign-in/launch/recovery facade. OS installers
   can differ, but do not expose auth-mode selection or secrets. That facade/distribution work
   is still to be delivered; handing developers today's low-level flags is not uniform onboarding.
   An approved managed distribution channel can supply profiles without replacing the web portal.
2. **A bounded renewable-client cohort.** Start with interactive Copilot CLI, including the
   VS Code terminal. Admit CLI-backed VS Code/IntelliJ integrations only after actual UI tests.
   Windows is the reference pass; macOS/Linux join only after their native-keystore and customer
   sign-in tests pass. An unpassed combination stays visibly unaccepted, not silently key-based.
3. **Customer Okta enablement and validation.** Confirm licensing, app/server/grants, claims,
   assignment/MFA, rotation, egress and Commercial/Government boundaries. Use real customer
   tokens/policies under approved test budgets. Keep direct Okta default off until that gate passes.
4. **Consistent gateway authorization and attribution.** Use the existing issuer-qualified
   immutable caller identity for limits and Responses ownership across admitted clients.
   Validate the configured authorization/limits; group-based JWT tiering remains an explicitly
   selected enhancement with its own acceptance, not an automatically added release prerequisite.
5. **One recovery/support playbook.** Cover the scenarios above without exposing tokens or
   instructing users to change identity provider, auth mode or credential source.
6. **A controlled migration plan.** Preserve existing URLs, backend managed identity and approved
   key compatibility until a separately approved cutover. Keep legacy key onboarding out of the
   new cohort's quickstart; retire per-user keys only with owner/quota/rollback evidence and approval.

### What Phase 1 does not honestly deliver yet

- Keyless native Custom Endpoint/AI Assistant parity by pasting an expiring JWT into an API-key field.
- Automatic Okta portal login, directory synchronization or offboarding simply by enabling gateway trust.
- Every remote/headless/browser/workload scenario, or every OS/client version without acceptance.
- One sign-in that also replaces GitHub, VPN, OS and MCP authorization.
- Production acceptance from fixture tests, compiled policies or a control-plane rollout alone.

For later native-client coverage, evaluate a vendor-supported renewable credential API first.
If unavailable, a common managed local credential broker/provider integration is a possible
**separate design**, not an existing feature or approved Phase 1 shortcut. It must validate local
caller access, bind to the correct user/profile, protect refresh grants, renew every required
request path, preserve TLS/private routing and attribution, and never become an anonymous/shared-key
proxy. The existing Bearer-to-key proxy and Agent Host bridge do not satisfy this by themselves.

## 7. Acceptance and release gates

For each claimed client/OS/cloud combination, retain sanitized evidence identifying the exact
package, CLI/editor/extension versions, execution host and approved profile.

- [ ] **Customer prerequisite gate:** actual Okta custom server, public app, required user claims,
  scope, assignments, MFA/refresh policy, egress and compliance boundary are approved.
- [ ] **Zero-secret onboarding gate:** a fresh user follows one quickstart with no key/token
  acquisition, copy/paste or auth-mode choice; no secret in config, arguments, logs or support bundles.
- [ ] **Native storage gate:** exercise the real OS keystore, encrypted-cache recovery, restart and
  concurrent refresh rotation. Mocked storage and Windows results do not certify macOS/Linux.
- [ ] **Actual client gate:** prove the intended runtime/helper and private endpoint are used for
  inference, streaming, required utility/model discovery and authorized Responses follow-ups.
  Responses is the configured CLI path for the recorded tools-plus-reasoning model contract.
- [ ] **Actual expiry gate:** keep one client/editor session running past its first real access-token
  expiry; a subsequent normal request succeeds with a later token expiry and matching accounting,
  without manual helper calls, sign-in, configuration edits or client restart.
- [ ] **Recovery/negative gate:** revoked grant, reauthentication/MFA, wrong issuer/audience/client/
  user/scope, expired/tampered token, ambiguous credentials and unavailable storage/trust reject
  securely. Failed acquisition produces no credential/provider traffic; recovery uses the same entry point.
- [ ] **Identity/governance gate:** two users remain isolated; the same Okta user across admitted
  clients retains the configured counter/ownership identity. Verify quotas, telemetry and retained
  Responses ownership without assuming key, Entra and Okta identities are automatically linked.
- [ ] **Network/release gate:** normal private DNS/TLS and IdP signing-key rollover work in each
  approved cloud; no public-model/SaaS fallback. Complete applicable package/security/rollback
  gates, including retained objects, before approved rollout.

Publish the support matrix only for combinations that pass. A terminal pass does not close native
VS Code Agent/Background acceptance; previous editor gates remain open until separately satisfied.
Releasing a smaller Phase 1 cohort instead of the previously selected native-UI scope requires
an explicit delivery-owner scope decision; this document does not make that decision.
If customer Okta access is unavailable, ship only clearly labeled implementation/preparation
evidence, **not an accepted Okta Phase 1**, and do not silently substitute Entra or keys.

## 8. Delivery dependencies and decisions

| Dependency / decision | Accountable team | Why it matters |
|---|---|---|
| Direct Okta versus explicitly approved Okta-to-Entra federation | Customer identity/security + platform | Determines token issuer, identity prerequisites, trust and cloud boundary; not a developer choice |
| Customer authorization server, licensing, policies and test users | Customer Okta team | Blocks real Okta acceptance, tracked as #146 in the authentication contract |
| Exact Phase 1 client/OS/remote-host fleet and managed distribution | Developer platform + endpoint management | Defines which matrix rows need native acceptance and package support |
| Mandatory native Chat/Agent versus permitted CLI-backed workflow | Product/delivery owner | If all native surfaces are mandatory now, rescope integration work; do not approve a key fallback by implication |
| Client expiry/UI, dual-cloud and release evidence | Engineering + operations | Existing #145 and #147 gates in the roadmap are not waived by this proposal |
| Existing-key migration, identity continuity and revocation window | Platform/security + operations | Requires reviewed rollout/rollback and clear offboarding semantics |

No calendar commitment is inferred from existing code. The largest dependencies are customer
Okta access, managed onboarding and actual OS/editor acceptance. Universal native-client support
requires additional integration scope; it is not just another APIM policy switch.

## References

- Authentication implementation, evidence and rollout contract
- Client renewal capabilities and approved compatibility boundary
- [Okta helper prerequisites, storage and local-test evidence](../scripts/okta/README.md)
- [Current key-based registration runbook](register-app-runbook.md)
- [Architecture and separate model/tool trust boundaries](architecture.md)
- [VS Code model/provider documentation](https://code.visualstudio.com/docs/agent-customization/language-models)
- [Okta authorization servers](https://developer.okta.com/docs/concepts/auth-servers/)
- [Okta authorization code with PKCE](https://developer.okta.com/docs/guides/implement-grant-type/authcodepkce/main/)
- [Okta refresh-token rotation](https://developer.okta.com/docs/guides/refresh-tokens/main/)
- [APIM JWT validation](https://learn.microsoft.com/en-us/azure/api-management/validate-jwt-policy)
