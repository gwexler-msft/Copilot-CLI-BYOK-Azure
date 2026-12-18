# VS Code Chat through the interactive Copilot CLI

**Status:** source-first implementation merged to `main`; Government acceptance remains active.
**Tracking:** epic #312
with seven implementation and acceptance sub-issues.

This document defines the proposed VS Code extension that routes native VS Code Chat through
the developer's existing interactive GitHub Copilot CLI session. The CLI remains the agent,
model client, tool host, conversation owner, and authentication owner. The extension is the
VS Code presentation and control surface.

The reusable foundation exists on the private `example/acp-vscode` branch. That branch should
be adopted selectively into a reproducible source-first project. It must not be merged
wholesale with its generated bundle, duplicated VSIX files, stale wrapper copies, or
unreachable legacy implementation paths.

For the gateway and caller-authentication contracts, see [architecture](architecture.md) and
authentication. For the supported client and operating-system gates,
see [authentication experience](authentication-experience.md).

## Decision summary

1. **Use one SDK-owned CLI session for native Chat.** The launcher starts the CLI through the
   extension-enabled SDK owner instead of relying on a raw interactive CLI to load extensions.
2. **Keep JWT acquisition and renewal in the CLI.** VS Code does not receive, store, mint,
   inspect, or refresh Entra or Okta access tokens.
3. **Reuse the existing per-request credential command.** The CLI continues to use the
   `COPILOT_PROVIDER_API_KEY_COMMAND` configured by the BYOK launchers.
4. **Expose the CLI session only to same-user local VS Code.** A CLI companion provides a
   capability-authenticated loopback adapter; discovery files are not provider credentials.
5. **Preserve one conversation and one authority.** Terminal prompts and VS Code Chat prompts
   enter the same CLI session. The CLI remains authoritative for history, tools, permissions,
   model state, cancellation, and errors.
6. **Distinguish this path from native Custom Endpoint.** It does not configure VS Code's
   `chatLanguageModels.json`, and it does not make Custom Endpoint JWT renewable.
7. **Release Windows first.** macOS, Linux, Remote SSH, WSL, dev containers, browser VS Code,
   and other remote execution hosts require separate qualification.
8. **Release only from rebuildable source.** The installed VSIX, CLI companion, manifests,
   notices, hashes, and release evidence must be generated from reviewed source.

## Architecture

```mermaid
flowchart LR
    DEV["Developer"]
    VSC["VS Code native Chat"]
    EXT["VS Code ACP extension"]
    BR["Authenticated localhost ACP adapter"]
    COMP["Copilot CLI companion<br/>joined to the live session"]
    CLI["Interactive GitHub Copilot CLI<br/>conversation + tools + model state"]
    CRED["Pinned Entra / Okta<br/>credential command"]
    IDP["Entra ID or approved Okta tenant"]
    APIM["Private APIM AI gateway"]
    MODEL["Private Foundry / Azure OpenAI"]

    DEV -->|type and approve| VSC
    VSC <-->|Chat Participant / model APIs| EXT
    EXT <-->|ACP over 127.0.0.1| BR
    BR <-->|live-session SDK events| COMP
    COMP <-->|existing session| CLI
    CLI -->|credential request| CRED
    CRED <-->|sign-in / renewal| IDP
    CRED -->|usable access JWT| CLI
    CLI -->|API request with one JWT| APIM
    APIM -->|managed identity| MODEL
    MODEL -->|stream| APIM
    APIM -->|stream| CLI
    CLI -->|ACP updates| COMP
    COMP -->|ACP stream| BR
    BR -->|ACP notifications| EXT
    EXT -->|Chat response| VSC
```

The gateway-to-backend path is unchanged. The extension introduces a local presentation path
between VS Code and the CLI; it does not introduce a second inference ingress or an alternate
gateway credential.

### Component ownership

```mermaid
flowchart TB
    subgraph Editor["VS Code extension host"]
        CHAT["Native Chat participant"]
        MODELS["CLI model picker adapter"]
        CLIENT["ACP client"]
        UX["Stream, progress, permissions,<br/>cancellation, errors"]
    end

    subgraph CLIProcess["Existing interactive Copilot CLI process"]
        SESSION["Live conversation and history"]
        TOOLS["Tools, hooks and permissions"]
        PROVIDER["Configured BYOK provider"]
        COMPANION["CLI companion / ACP adapter"]
    end

    subgraph User["Same OS user profile"]
        DISCOVERY["Private bridge descriptor"]
        CACHE["Existing IdP caches / OS key store"]
    end

    subgraph Azure["Private Azure model plane"]
        GW["APIM AI gateway"]
        FOUNDRY["Foundry / Azure OpenAI"]
    end

    CHAT --> CLIENT
    MODELS --> CLIENT
    CLIENT --> UX
    CLIENT <-->|capability-authenticated localhost| COMPANION
    COMPANION <--> SESSION
    SESSION <--> TOOLS
    SESSION <--> PROVIDER
    PROVIDER <--> GW
    GW <--> FOUNDRY
    COMPANION --> DISCOVERY
    CLIENT --> DISCOVERY
    PROVIDER --> CACHE
```

## What each component owns

| Component | Owns | Must not own |
|---|---|---|
| VS Code extension | Chat registration, display, local context attachments, ACP connection, model selection UI, permission UI, cancellation UI | Gateway JWTs, provider configuration, model request construction, CLI history, tool authorization |
| CLI companion | Existing-session discovery, ACP-shaped loopback adapter, CLI event translation, prompt ownership, permission forwarding, model catalog | Authentication, token refresh, inference retry, alternate endpoint selection, process spawning |
| Interactive Copilot CLI | Conversation state, model request, tools, permissions, model switching, cancellation, provider environment | VS Code UI state or VS Code-owned credentials |
| Credential helper | Pinned cloud/issuer/audience/account, usable access token, protected refresh state and explicit failure | Model prompts, tool calls, VS Code discovery files |
| APIM gateway | Caller validation, quotas, attribution, credential stripping, backend routing | Local IDE/CLI lifecycle or IdP refresh state |

## Source and packaging layout

The target repository layout is source-first and keeps release artifacts out of source control:

```text
extensions/
  copilot-byok-acp/
    package.json
    package-lock.json
    tsconfig.json
    esbuild.mjs
    src/
      extension.ts
      nativeChat.ts
      acpClient.ts
      acpTransport.ts
      modelProvider.ts
      permissions.ts
      stream.ts
      settings.ts
    cli-companion/
      extension.mjs
      bridge.cjs
      bridgeFiles.cjs
    tests/
      unit/
      integration/
      extension-host/
      fixtures/

scripts/
  start-vscode-acp.ps1
  start-vscode-acp.sh
  tests/
```

The build produces one VSIX plus a release manifest, notices, and checksums. The VSIX packages
the generated extension runtime and the CLI companion files. The source repository does not
commit duplicate or hand-edited binaries.

## Startup and installation workflow

```mermaid
sequenceDiagram
    actor Dev as Developer
    participant Launcher as BYOK launcher
    participant Build as Approved ACP package
    participant Code as VS Code
    participant CLIHome as Copilot CLI home
    participant Owner as SDK-owned CLI session
    participant CLI as Interactive Copilot CLI
    participant Bridge as CLI companion

    Dev->>Launcher: Start renewable JWT profile with VS Code Chat
    Launcher->>Launcher: Configure and preflight provider credential command
    Launcher->>Build: Verify package identity and checksum
    Launcher->>Code: Install extension VSIX
    Launcher->>CLIHome: Install companion files
    Launcher->>Code: Open exact local workspace
    Launcher->>Owner: Start pinned CLI with --extension-sdk-path
    Owner->>CLI: Create session with requestExtensions: true
    Owner->>Owner: Approve companion bootstrap only
    CLI->>Bridge: Load companion and join live session
    Bridge->>Bridge: Open authenticated 127.0.0.1 listener
    Bridge->>CLIHome: Write short-lived private discovery descriptor
    Code->>Bridge: Discover exact workspace and authenticate
    Code->>Dev: Prepare native Chat for ordinary input
```

### Ordering requirements

Installation must complete before CLI startup so the CLI loads the companion on session creation.
A process already running before companion installation cannot be assumed to discover it without
an extension reload or restart. A raw `copilot` interactive process does not request extensions
through the qualified SDK path; `--extension-sdk-path` alone does not opt it into loading the
companion. The production launcher therefore creates an SDK-owned session with
`requestExtensions: true`.

The SDK owner grants only the extension-management bootstrap request needed to enable the
installed companion. It returns no permission decision for shell, file, URL, MCP, or other tool
requests; those continue through the companion to the VS Code ACP permission UI. The owner never
uses a blanket approval handler.

The launcher must fail before opening VS Code or starting a CLI when:

- The package checksum or identity is invalid.
- The CLI/VS Code versions are outside the qualified matrix.
- The provider profile is static or otherwise incompatible with renewal.
- The CLI is a shell shim rather than a qualified executable/runtime.
- The CLI home or companion destination crosses an unsafe symlink/junction boundary.
- A required nonsecret profile cannot be validated.

The Code child process must not inherit provider, IdP, BYOK, or token-related environment
variables. The interactive CLI process inherits the already-configured provider environment from
the launcher.

## Prompt workflow

```mermaid
sequenceDiagram
    actor Dev as Developer
    participant VS as VS Code Chat
    participant Ext as VS Code extension
    participant Comp as CLI companion
    participant CLI as Interactive CLI
    participant Helper as Credential command
    participant GW as APIM gateway

    Dev->>VS: Send prompt
    VS->>Ext: Native Chat request
    Ext->>Ext: Validate trust, workspace, size, model and active turn
    Ext->>Comp: session/prompt over authenticated loopback
    Comp->>CLI: Admit prompt into existing conversation
    CLI->>CLI: Build model request and run agent loop
    CLI->>Helper: Request usable gateway credential
    Helper-->>CLI: Access JWT or explicit failure
    CLI->>GW: Send one inference request and identity-bearing JWT
    GW-->>CLI: Stream model events
    CLI-->>Comp: Session text, tool, permission and plan events
    Comp-->>Ext: ACP session/update notifications
    Ext-->>VS: Render streamed Chat response
    CLI-->>Comp: session.idle
    Comp-->>Ext: end_turn
    Ext-->>VS: Finish or report failure
```

No request is replayed after an ambiguous transport failure. A failed credential command produces
an explicit failure and no provider request.

## ACP and CLI extension boundary

Standard ACP covers the transport semantics used between VS Code and the companion:

- `initialize`
- `session/new` attaching to the exact existing session
- `session/prompt`
- `session/cancel`
- `session/update`
- `session/request_permission`

The companion must keep any product-specific methods explicitly namespaced and documented.
The prototype uses namespaced model-catalog operations and local bridge authentication outside
the normal ACP prompt payload.

The connection behavior differs intentionally from a standalone ACP server:

- `session/new` does not reset the terminal conversation.
- The returned session ID must equal the joined live-session ID.
- `session/load` is not advertised unless the actual CLI contract supports it.
- `/new` and provider-changing behavior are not accepted as model prompts.
- One Chat client owns the bridge connection.
- Read-only catalog connections cannot attach, prompt, cancel, switch models, or seize Chat.
- MCP servers cannot be replaced through ACP initialization.

## Bridge discovery and authentication

The discovery descriptor may contain only:

- Protocol/version and instance identifiers.
- Live CLI session identifier.
- Canonical workspace.
- CLI process identifier.
- Loopback port.
- Random per-instance capability.
- Short-lived automatic-open marker, if explicitly requested by the launcher.

The descriptor must not contain:

- Access or refresh tokens.
- APIM keys.
- Okta or Entra client secrets.
- Provider endpoints that identify a customer environment.
- User prompts or tool results.
- Authorization headers.
- Raw session transcripts.

On discovery:

1. Ignore corrupt, oversized, stale, linked, or wrong-workspace records.
2. Verify the CLI process remains present.
3. Bind the record to the exact canonical local workspace.
4. Present the random capability before ACP initialization.
5. Reject a second Chat client.
6. Rotate the capability whenever the bridge stops and restarts.
7. Remove the descriptor after clean shutdown and treat stale records as invalid.

Loopback transport is local convenience, not a confidentiality boundary. The OS user profile,
desktop session, workspace trust, private file permissions, and capability all remain part of
the security model.

## Session and turn ownership

The CLI terminal and VS Code share one session, so the companion enforces one active turn:

| Event | Required behavior |
|---|---|
| VS Code prompt while terminal is active | Reject as busy; do not queue silently |
| Terminal prompt while VS Code owns a turn | Block the terminal prompt through the CLI hook |
| VS Code cancellation before execution | Withdraw the queued IDE-owned message |
| VS Code cancellation during execution | Abort only the IDE-owned turn |
| VS Code disconnect during a turn | Cancel the IDE-owned work, retain the CLI and bridge |
| CLI exits | Close the bridge, reject pending requests, remove discovery |
| Workspace or provider context changes | Disconnect; never continue into a different session |
| Reconnect after disconnect | Reattach to the same live session without resetting history |

Cancellation cannot promise rollback of completed external side effects. The UI must state that
file edits, commands, MCP calls, or remote writes may already have completed.

## Permissions and tools

The CLI remains the permission authority.

1. The CLI exposes the pending tool action and exact offered option IDs.
2. VS Code presents allow/reject choices without rewriting the action.
3. Cancellation, dismissal, lost trust, stale requests, and invalid responses grant nothing.
4. The companion passes the selected option back to the CLI.
5. The extension never invents a persistent approval or bypasses CLI policy.

Native VS Code tool attachments are not CLI ACP tools. The first release should reject native
IDE image/tool-call payloads unless each shape is explicitly implemented and qualified. CLI
tools remain available through the CLI's existing permission loop.

## Token lifecycle

The extension and companion must not implement a parallel IdP stack.

```mermaid
flowchart LR
    CHAT["VS Code Chat prompt"]
    CLI["Interactive CLI"]
    CMD["Credential command"]
    AAD["Entra / approved Okta"]
    GW["Private APIM"]

    CHAT -->|ACP prompt; no credential| CLI
    CLI -->|per-request invocation| CMD
    CMD <-->|reuse, renew, or fail| AAD
    CMD -->|JWT to stdout for this CLI request| CLI
    CLI -->|one api-key credential| GW
```

The launcher pins:

- Azure cloud or Okta issuer.
- Tenant/audience and approved scope.
- Expected account or immutable subject.
- Protected cache location.
- Gateway base URL and wire API.
- Exact helper command.
- CLI and workspace versions.

Renewal preserves the CLI conversation. Interactive sign-in and enrollment remain explicit
launcher/helper operations; they must not occur as hidden retries during an inference request.

## Model selection

The bridge may publish the model catalog exposed by the live CLI:

- Exclude policy-disabled entries.
- Use opaque, bridge-instance-bound model IDs in VS Code.
- Do not expose gateway endpoint, provider secrets, account metadata, or token state.
- Revalidate the catalog immediately before prompt admission.
- Apply a changed model atomically to the same session.
- Fail without fallback if the model disappeared, changed, or the switch was deferred.
- Treat a single `auto` entry as a single CLI selection; the APIM gateway may still choose the
  underlying deployment.

Changing the model in VS Code must preserve the CLI conversation and identity.

## Failure and recovery

| Failure | User-visible result | Recovery |
|---|---|---|
| Missing/stale bridge | Explicit attach guidance | Start or reconnect the same CLI session |
| Wrong workspace | Refuse attachment | Open the exact local workspace |
| Second Chat client | Refuse attachment | Disconnect the existing editor client |
| CLI busy | Busy response | Wait or cancel the owning turn |
| Model unavailable | No prompt sent | Refresh model catalog and select an available model |
| Credential helper fails | No provider request | Sign in or repair the pinned auth/cache outside Chat |
| 401/403/429 | Preserve CLI/gateway classification | Authentication, authorization, and quota recovery differ |
| Socket loss | Mark turn failed; no replay | Reconnect explicitly and inspect side effects |
| Permission timeout/dismissal | No permission granted | Retry the action explicitly |
| Cleanup failure | Block unsafe reconnect | Run disconnect/cleanup before retrying |

Metadata-only protocol logging is the default. Content logging is opt-in, warns the user, and
must never be treated as safe merely because gateway-token redaction exists.

## Phased delivery plan

```mermaid
flowchart LR
    P0["Phase 0<br/>approve design"] --> P1["Phase 1<br/>source recovery"]
    P1 --> P2["Phase 2<br/>companion foundation"]
    P2 --> P3["Phase 3<br/>VS Code UX"]
    P3 --> P4["Phase 4<br/>launcher + auth"]
    P4 --> P5["Phase 5<br/>local qualification"]
    P5 --> P6["Phase 6<br/>Government Entra"]
    P6 --> P7["Phase 7<br/>Okta gate + release"]
```

Phase 0 is complete as a design decision. Work now starts with source recovery and a
reproducible package, before adding new UI behavior or touching live gateways.

### Immediate execution sequence

| Change | Contents | Review focus |
|---|---|---|
| PR 1 | Extension source skeleton, lockfile, strict TypeScript, build/package pipeline, licenses, notices, and copied test contracts | No generated dependency on the old 2.9 MB bundle; reproducible output |
| PR 2 | CLI companion join/discovery/ACP attach and adversarial transport tests | Session ownership, capability validation, no credential access |
| PR 3 | Native Chat participant and model picker against the real CLI + synthetic provider | Streaming, cancellation, exact model, no GitHub/Custom Endpoint dependency |
| PR 4 | Launcher integration using the current `main` Entra/Okta wrappers | PowerShell/Bash parity, Code environment stripping, installation order |
| PR 5 | Security/lifecycle hardening, installed-VSIX smoke, upgrade/uninstall and evidence format | No skipped real-CLI gate, clean shutdown, bounded logging/resources |
| PR 6 | Government Entra attended acceptance and documentation | Actual expiry, recovery, private routing, attribution and rollback |
| PR 7 | Okta acceptance and signed release only when the separate customer gate passes | Native keystore, refresh rotation, MFA/revocation, publisher and distribution |

### Phase 0 — Approve the architecture

Deliverables:

- This design and its client/authentication boundaries.
- Explicit shared-session decision.
- Supported API and CLI-version strategy.
- Windows-first scope and deferred remote-host policy.

Exit gate:

- No unresolved decision that changes who owns conversation state or token renewal.
- Product/API dependencies identified with named owners.

### Phase 1 — Recover a rebuildable source foundation

Deliverables:

- Selectively port readable companion, transport, participant, model-provider, and tests.
- Reconstruct missing TypeScript source or replace the patched bundle.
- Add package lockfile, strict type checking, deterministic build, notices, and VSIX packaging.
- Preserve the prototype's tests but run them from source.
- Remove duplicated binaries and unreachable direct-provider/panel/authentication code.

Do not do:

- Wholesale merge the old branch.
- Replace the current `main` wrappers with stale branch copies.
- Treat the branch VSIX hash as publisher provenance.

Exit gate:

- Clean checkout builds byte-for-byte reproducible release inputs under pinned tooling.
- No generated VSIX or compiled extension bundle is required in source control.

### Phase 2 — CLI companion foundation

Deliverables:

- Existing-session join through a qualified Copilot CLI extension SDK.
- Capability-authenticated localhost bridge.
- Private descriptor validation and cleanup.
- ACP initialization/attach/prompt/cancel/update behavior.
- One-turn ownership and no terminal/IDE concurrency.
- Model catalog and permission forwarding.
- Negative tests for malformed descriptors, frames, Unicode, stale sessions, second clients,
  wrong workspaces, busy prompts, queue withdrawal, and cleanup faults.

Exit gate:

- Installed real CLI + synthetic provider passes same-session, streaming, permission,
  cancellation, and reconnect tests.
- The companion never reads or emits a provider credential.

### Phase 3 — Native VS Code Chat integration

Deliverables:

- Native Chat participant and model registration.
- Streaming, errors, cancellation, workspace references, model selection, and session status.
- Trust-bound editor actions and bounded logs.
- Prefix-free prepared Chat workflow.
- Read-only change review only where the CLI content-exclusion service allows it.

Exit gate:

- Installed VSIX in an isolated VS Code profile routes real native Chat UI requests through
  the actual CLI and synthetic provider.
- Direct Custom Endpoint, Agent Host, and GitHub sign-in are not required for this path.

### Phase 4 — Launcher and authentication integration

Deliverables:

- Integrate `start-vscode-acp.ps1` into current `main` launchers without reverting newer
  Entra/Okta enrollment behavior.
- PowerShell/Bash launcher parity.
- VSIX and companion identity validation.
- Strip provider/credential variables from VS Code while retaining them in the CLI child.
- Entra first; Okta follows the same CLI-owned contract.
- No key/JWT paste or auth-mode selection in the managed developer workflow.

Exit gate:

- Actual helper command is unchanged across install, VS Code launch, prompt, renewal, and
  failed-helper recovery.
- The Code process contains no provider/JWT environment variables.

### Phase 5 — Local security, lifecycle, and qualification matrix

Deliverables:

- Protocol adversarial suite and extension-host integration.
- Process ownership and cleanup fault tests.
- Actual installed CLI versions and synthetic provider matrix.
- Windows upgrade/uninstall tests.
- Package/SBOM/license/source-provenance review.
- Measured resource and latency budgets.

Exit gate:

- Reproducible qualification evidence identifies exact extension, CLI, SDK, VS Code, Node,
  OS, profile, and source hashes.
- No skipped real-CLI test in the release path.

### Phase 6 — Government Entra acceptance

Use an approved in-VNet workstation or VM. Do not open firewall rules, deploy Azure resources,
or mutate pilot gateway state merely because extension testing is needed.

Required scenarios:

- First sign-in and cached sign-in.
- Long-running Chat session across actual access-token expiry.
- Revoked/expired refresh grant and sign-in-again recovery.
- Wrong account, cloud, audience, or tenant failure.
- Responses and tool-calling models.
- Streaming, permissions, cancellation, and busy/reconnect behavior.
- Model switching and `auto` routing.
- APIM caller attribution and tier/quota behavior.
- Stateful Responses ownership and follow-up requests.
- No duplicate identity, fallback credential, or backend request after local auth failure.

Exit gate:

- Government Windows Entra path passes end to end.
- A failed run remains documented as failed; an unexecuted test remains unexecuted.

### Phase 7 — Okta gate and release

Okta is a separate acceptance phase:

- Customer custom authorization server and gateway-audience scope approved.
- PKCE, refresh-token grant, MFA/device policy, account pinning, and key rotation accepted.
- OS-protected refresh state and concurrent refresh rotation pass.
- Gateway validates direct Okta claims and no fallback to Entra or keys.
- Real customer sign-in, renewal, revocation, and offboarding are exercised.

Release gate:

- Entra Windows release may proceed independently only if the approved scope explicitly permits
  it and remains accurately labeled.
- Direct Okta cannot be labeled supported before the customer acceptance gate passes.

## CI and release workflow

```mermaid
flowchart TD
    PR["Pull request"] --> S["Source checks<br/>type-check + lint + unit tests"]
    S --> C["Companion / ACP contract tests"]
    C --> B["Reproducible VSIX build"]
    B --> P["Package identity + SBOM + secret scan"]
    P --> R["Real CLI + synthetic provider"]
    R --> I["Installed VSIX + native Chat smoke"]
    I --> A["Manual approved Government window"]
    A --> O["Okta customer gate when in scope"]
    O --> REL["Signed/reviewed release artifact"]
```

Self-hosted Linux jobs can run source, protocol, packaging, and synthetic transport checks. A
qualified Windows interactive runner or attended VM is required for real extension-host UI,
process lifecycle, and native desktop credential-storage acceptance.

Extension CI must not provision, mutate, or tear down Azure resources.

## Acceptance evidence

Every accepted combination records:

- Source commit and generated artifact hash.
- VSIX version, publisher identity, and installation method.
- VS Code, Node, Copilot CLI, extension SDK, and companion versions.
- Windows build and whether the run was desktop or in-VNet VM.
- Entra or Okta profile category, without tenant, account, endpoint, or token values.
- Exact workspace and feature scenario, sanitized.
- Pass, fail, blocked, or not run.
- Cancellation and cleanup outcomes.
- Sanitized gateway request/telemetry correlation.

Fixture success does not certify live Government behavior. Conversely, existing CLI renewal
evidence does not certify that the installed VS Code extension uses the intended CLI session.

## Explicit non-goals for v1

- Replacing native VS Code Custom Endpoint.
- Adding a second direct inference credential to VS Code.
- Shared remote/multi-user CLI services.
- Port-forwarded or Remote SSH bridge access.
- Browser-only VS Code hosts.
- Native VS Code Agent/Edit tool parity.
- Automatic CLI download or unapproved upgrade.
- GitHub sign-in or entitlement bypass.
- APIM policy changes solely for extension traffic.
- Unattended workload identity, service accounts, or CI developer sessions.
- Direct-Okta release before customer validation.
