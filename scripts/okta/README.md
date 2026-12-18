# Okta Credential Helper

Opt-in public-client credentials for the shared gateway contract. This helper is locally tested;
real customer Okta acceptance remains issue #146. It does not enable Okta on APIM or add Okta
sign-in to the registration app. Native APIM subscription keys remain the default. Okta
administrators should complete the [gateway setup procedure](../../docs/okta-admin-setup.md) and
return its non-secret worksheet before client testing.

## Requirements

- Node.js 22+, HTTPS access to the configured Okta custom authorization server and its JWKS.
- An Okta native/public application with authorization-code + PKCE and refresh-token grants,
  token endpoint authentication `none`, and the exact registered loopback callback URI.
- A custom API audience and `cli.invoke` scope. The signed access JWT must use RS256, contain
  the configured `cid`, and set both `sub` and `uid` to the same immutable Okta user ID.
- The matching issuer, audience, client and scope must be explicitly allowed by the gateway.
  Org-authorization-server tokens and confidential-client secrets are not supported.
- Windows Credential Manager, macOS Keychain, or Linux Secret Service. Linux has no plaintext
  or in-memory fallback; headless machines need an approved Secret Service session.

Check the customer's API Access Management licensing, compliance boundary, sign-in policies,
user assignment, refresh-token rotation and IdP egress before activation.

## Setup

Run `npm ci --include=optional --ignore-scripts --no-fund` in this directory, or let the PowerShell launcher install
missing locked packages with `-InstallDeps`. The launcher refreshes registered Windows machine
and user paths before discovering tools, checks installed Node commands for a compatible version,
and checks the standard system-wide Node location before private portable copies. A compatible
selection is put first on the current process PATH so helpers and npm use the same executable.
Existing process PATH overrides otherwise remain intact.

If an existing Node executable returns no usable version, exits unsuccessfully, or cannot be
accessed, setup stops with an error instead of classifying it as missing and installing another
copy. Fix the existing installation or execution policy first. On managed machines, use the
IT-provided Node.js 22+/npm, PowerShell 7+ and Copilot CLI; `-InstallDeps` is unnecessary when
all prerequisites are already available.

When Node is genuinely missing or verified as older than 22, approved setup can install it from
the verified official ZIP under `%LOCALAPPDATA%\Microsoft\NodeJS-BYOK`; it does not invoke WinGet,
an MSI or elevation. Locked npm packages remain in this directory and are still required. Use
[client.example.json](client.example.json) as the shape for a local, nonsecret configuration. The
ignored `client.local.json` is one option; never commit live domain, client or user values. No
password, access token or refresh token belongs in this configuration.

### Platform-native keystore dependency

Install dependencies on each target computer. Do not distribute `node_modules` from Windows
to macOS, or reuse native modules after changing Node architecture. The Keychain binding for
Apple Silicon (`darwin/arm64`) differs from Windows and Intel Mac bindings. These binaries are
optional npm packages, but the matching native keystore binding is required by this helper.

For **macOS Okta startup**, the Bash starter now checks helper/native-module loading
before enrollment. A healthy package skips installation. An unloadable package is
repaired once with `npm ci --include=optional --ignore-scripts --no-fund`, then
checked again before enrollment or Copilot startup. Distribute the matching starter
and [shared helper](../resolve-copilot-tools.sh) together.

Automatic repair requires npm, a writable helper directory and Node support for
`--use-system-ca`; approved Node.js 22.19+ or a current 24+ release is recommended.
The installation uses process-local `NODE_USE_SYSTEM_CA=1` and appends
`--use-system-ca` to the existing `NODE_OPTIONS`. Caller CA settings, the registry,
lockfile, client JSON, user pin and encrypted cache remain unchanged. This trust
setting applies to installation, not later helper HTTPS calls. The starter never
installs Node/npm or Copilot itself.

Set `BYOK_INSTALL_DEPS=0` to disable automatic preparation on a managed Mac.
An unloadable package then stops with explicit support guidance. Installation or
verification failures also stop before enrollment. The standalone token helper
never installs dependencies; Linux/Windows Bash keep manual setup.
Do not use `sudo` or disable TLS verification.

If `import('@napi-rs/keyring')` fails, browser authentication may succeed while enrollment
cannot save the session in an older package. For manual repair, run from the starter's folder:

```bash
(cd ./okta && npm ci --include=optional --ignore-scripts --no-fund) &&
bash ./copilot-cli-byok.sh
```

Use the same Node runtime for installation and launch; do not run this with `sudo`.
Keep the local client JSON and encrypted user cache. The command replaces only dependencies
according to the existing lockfile, not the client settings or user pin. Approved npm registry
access is required. If installation cannot download the platform package, resolve that error
before retrying enrollment; do not disable the OS keystore or substitute plaintext token storage.
The helper now checks native module loading before enrollment opens the browser and reports
platform/architecture-specific repair guidance without exposing loader details or tokens.

If npm reports `SELF_SIGNED_CERT_IN_CHAIN`, do not disable certificate verification. With
Node.js 22.19+ or a current Node.js 24 release, enable the certificates already trusted by the
operating system for the installation process:

```bash
(cd ./okta &&
 NODE_USE_SYSTEM_CA=1 npm ci --include=optional --ignore-scripts --no-fund &&
 node --input-type=module -e 'const { Entry } = await import("@napi-rs/keyring"); console.log("Native keystore module:", typeof Entry, process.platform, process.arch);')
```

For an Apple Silicon Node runtime, the final line should report
`Native keystore module: function darwin arm64`. Then retry the starter. This preserves TLS
verification, the configured npm registry, the lockfile and local client settings.
If the certificate error remains, have IT deploy the approved CA chain to the system trust
store or supply a PEM CA bundle for `NODE_EXTRA_CA_CERTS`; do not trust certificates taken
from a failed connection or change registries without approval.
See [Node's system CA documentation](https://nodejs.org/api/cli.html#node_use_system_ca1).

### One-script startup and user enrollment

For a shared setup package, populate the issuer, client ID, audience, scope and callback,
but leave `subject` empty as in the example. Do not distribute another person's pinned user ID
or their credential cache. Distribute the updated starter, both token-helper scripts and the
whole `okta` package together; updating the starter alone is not sufficient.

Users run only the starter. From the repository root:

```powershell
.\scripts\copilot-cli-byok.ps1 -AuthMode okta -InstallDeps `
  -OktaConfigFile .\scripts\okta\client.local.json `
  -ApimBaseUrl 'https://<GATEWAY_HOST>' -Model gpt-5.6-sol
```

With a standalone package whose starter defaults already select Okta, its local configuration,
gateway and model, the command is simply:

```powershell
.\copilot-cli-byok.ps1
```

The PowerShell starter installs missing prerequisites first, using `-InstallDeps` or interactive
approval without elevation. It then validates the public configuration. An empty `subject`
starts first-time browser enrollment, saves the verified user pin and protected renewable
session, verifies that session, persists provider settings and starts Copilot by default.
Later runs reuse/refresh that session or open pinned-account sign-in when needed. They do not
enroll a different user automatically.

If a copied configuration already contains another person's pin, add `-Enroll` to the
**starter** for an intentional rebind; it still performs setup and starts Copilot in one run.
Do not combine `-Enroll` with `-Login`. Only use `-Login` to reauthenticate the existing user.
The Bash equivalent is `BYOK_ENROLL=1` (cannot be combined with `BYOK_LOGIN=1`).
Bash also enrolls an empty subject during normal startup. macOS prepares unloadable
Okta dependencies as described above; other Bash platforms require manual setup.

Standalone helper enrollment remains available without starting Copilot:

```powershell
.\get-okta-token.ps1 -ConfigFile .\okta\client.local.json -Enroll
```

```bash
bash scripts/get-okta-token.sh --config scripts/okta/client.local.json --enroll
```

Enrollment forces browser authentication and derives the user ID from the verified access JWT,
not Windows/Entra identity, an unverified token decode, or an administrator API token. The
access token must satisfy issuer, signature, audience, client and scope checks, have matching
immutable `sub`/`uid`, and identify the same user as the validated ID token.
Only then is a renewable session saved under that user's configuration hash and `subject`
atomically replaced in the local JSON. No token is printed or placed in that JSON.
Enrollment also accepts a previously pinned subject, allowing explicit rebinding of a copied
configuration. The other five public settings do not change. Keep a separate writable local
configuration per user; do not share the enrolled file between users or edit it during sign-in.

The token-only helper, ordinary helper `-Login`/`--login`, and credential refresh never enroll or
switch the pin. An empty subject fails in those helper operations with enrollment guidance.
The starter's nonsecret enrollment-status check accepts an empty subject but still validates
all trust settings; invalid settings do not trigger enrollment. A different account remains
rejected for an existing pin unless the user explicitly requests enrollment. Persisted
credential commands contain neither login nor enrollment/status operations. The standalone
helper does not start Copilot itself.
If changing accounts on an already used machine, log out under the old configuration first;
enrolling a new user does not revoke an old user's grant.

From the repository root:

```powershell
./scripts/get-okta-token.ps1 -ConfigFile ./scripts/okta/client.local.json -ValidateOnly
./scripts/copilot-cli-byok.ps1 -AuthMode okta -Login -OktaConfigFile ./scripts/okta/client.local.json -ApimBaseUrl 'https://<GATEWAY_HOST>' -Model '<MODEL>'
```

On later PowerShell launches, omit `-Login` and `-Enroll`. The launcher reuses and verifies the cached renewable
credential. If no usable cache exists, it starts browser sign-in automatically without an approval
prompt, including from a noninteractive launcher invocation. The user must still complete sign-in
in the browser. `-Login` forces reauthentication even with a usable cache. Running
`get-okta-token.ps1 -Login` directly remains supported for standalone credential setup.

After successful setup, the PowerShell launcher starts Copilot automatically. Add
`-StartCopilot:$false` to configure without starting it. `-PrintOnly` and `-Test` never start Copilot.

On Windows, managed provider/model/budget settings, the renewable credential command,
`COPILOT_OFFLINE=true`, `COPILOT_AUTO_UPDATE=false` and launcher-managed portable tool directories on the user PATH persist by
default. The helper command contains no tokens and still never signs in while Copilot is running.
Offline mode disables GitHub authentication, telemetry, web tools, GitHub MCP and auto-update;
Okta and APIM HTTPS access remain required. Restart existing terminal hosts to inherit updates.
Use `-PersistEnvironment:$false` for process-only settings. `-PrintOnly` still persists when enabled.
In static subscription-key/Entra JWT modes, persistence stores the credential unencrypted in the
Windows user environment; Okta always uses the protected renewable cache instead.

```bash
bash scripts/get-okta-token.sh --config scripts/okta/client.local.json --validate-config
AUTH_MODE=okta OKTA_CONFIG_FILE="$PWD/scripts/okta/client.local.json" \
  bash scripts/copilot-cli-byok.sh 'https://<GATEWAY_HOST>' '<MODEL>'
```

The Bash launcher enrolls an empty subject, otherwise reuses a usable cache or automatically starts
pinned browser sign-in, then starts Copilot after successful setup. Add `BYOK_LOGIN=1` to force
reauthentication, `BYOK_ENROLL=1` to deliberately rebind the user, `START_COPILOT=0` to
configure without startup, or `PRINT_ONLY=1` to configure/print without startup. Direct helper
sign-in remains available with `bash scripts/get-okta-token.sh --config <CONFIG> --login`; the
token-only helper never starts login implicitly and now checks for Node.js 22+.
Use `bash` from macOS's default zsh shell; `source` is supported only inside Bash. Both
the starter and standalone credential helper discover preinstalled Homebrew and user-managed
tools through [the shared path helper](../resolve-copilot-tools.sh), which must be distributed
alongside both scripts. Test mode is opt-in (`TEST=1`); leave `TEST` unset or set `TEST=0`
for a normal launch.

Distribute every `.sh` file as UTF-8 without a BOM and with LF line endings, including
the shared path helper. Windows CRLF endings in a sourced helper cause `command not found`
errors on macOS/Linux even when the starter itself uses LF. From an existing package's
directory on macOS, repair CRLF endings before starting again:

```bash
sed -i '' -e $'s/\r$//' ./*.sh
bash ./copilot-cli-byok.sh
```

The prerequisite regressions check the actual file bytes, including on Windows, rather than
relying only on a Bash syntax check. To check a packaged copy, pass its directory to
`scripts/tests/copilot-prerequisites.Tests.ps1 -ShellScriptDirectory <PACKAGE_DIRECTORY>`.

On Linux/macOS, Bash persists all managed exports by default, including `COPILOT_OFFLINE=true`,
`COPILOT_AUTO_UPDATE=false` and the renewable helper command, in
`${XDG_CONFIG_HOME:-$HOME/.config}/copilot-byok/environment.sh` (file mode `0600`, directory `0700`).
Setup preserves existing startup-file content and adds loading to `.bashrc` and the active login
profile, so new Bash shells inherit the settings. `PERSIST_ENVIRONMENT=0` keeps settings process-only;
`PRINT_ONLY=1` still persists unless that opt-out is set. Static subscription keys/Entra JWTs are
saved unencrypted in this protected file, but Okta access/refresh tokens are never saved there.
Outside automatic macOS Okta preparation, run
`npm ci --include=optional --ignore-scripts --no-fund` in this helper directory after
installing Node. Use the PowerShell launcher for Windows User-scope persistence;
Git Bash on NTFS does not reliably enforce Unix file modes.

Sign-in opens the system browser and binds only the registered `127.0.0.1` port for at most three
minutes. PKCE, state and nonce are fresh per attempt. A different signed-in user is rejected, not
silently adopted. Normal credential-command invocations never open a browser.

The CLI must advertise `COPILOT_PROVIDER_API_KEY_COMMAND`. The launcher clears static key and
Bearer-token settings, keeps Responses as the default wire API, and sends one access token in
`api-key`. Do not add an `Authorization` credential through custom headers. Do not run the token-only
helper in a terminal transcript or paste its output into chat: stdout is intentionally the access
token for its consuming client. Diagnostics go to stderr; enrollment/user-mismatch guidance
does not include claims, tokens, authorization codes or underlying provider responses.

### Empty Credential Output From A Linked Package

`COPILOT_PROVIDER_API_KEY_COMMAND returned an empty API key` means Copilot received no credential;
it does not by itself identify an Okta group or sign-in failure. An earlier helper could exit
successfully without running its CLI entry point when invoked through a linked folder or file:
the argument path differed from Node's resolved module path. The helper now compares canonical
paths, including with `--preserve-symlinks-main`, and the Bash wrapper uses its physical directory.
Library imports still do not run the CLI. This works throughout the supported Node.js 22+ range
without requiring `import.meta.main`.

Refresh [the Bash wrapper](../get-okta-token.sh) and [the Node helper](./token.mjs) together in the
affected package. Preserve the configured starters, local client settings, installed dependencies
and encrypted user cache. Confirm the Mac has received the updated files; a local OneDrive update
alone does not establish that.

From an issued package's directory, check acquisition without displaying the token:

```bash
bash -o pipefail -c 'bash ./get-okta-token.sh --config ./okta/client.local.json | wc -c; printf "helper_exit=%s\n" "$?"'
```

Successful token acquisition produces a positive byte count and `helper_exit=0`. Zero bytes with
exit zero is not success; verify the deployed helper version and the command actually used by
Copilot. A nonzero exit with sanitized stderr is an acquisition failure to investigate separately.
After refreshing the helpers, restart the configured starter to regenerate its credential command.
This check does not prove gateway inference or subsequent token renewal.

## Storage And Recovery

The OS keystore holds only a random 256-bit cache-encryption key. Access/refresh tokens are encrypted
with AES-256-GCM under the user's home directory at `.copilot/byok-okta/<configuration-hash>`.
Authenticated encryption binds the cache to issuer, client, audience, scope, user and callback.
An interprocess lock serializes refresh-token rotation. No refresh secret is placed in process
arguments, provider configuration or plaintext files. Cache corruption, unavailable keystore,
identity mismatch and renewal failure produce no access-token output.

`invalid_grant` clears local credentials. Correct settings or user assignment and explicitly sign
in again outside Copilot. Issuer/client/user changes create a different cache; log out of the old
configuration before retiring it. Do not delete ownership keys or APIM subscriptions as a substitute
for IdP revocation.

```powershell
./scripts/get-okta-token.ps1 -ConfigFile ./scripts/okta/client.local.json -Logout
```

```bash
bash scripts/get-okta-token.sh --config scripts/okta/client.local.json --logout
```

Logout attempts refresh-grant revocation and always removes the local cache, including when
discovery/revocation fails. A failed remote revocation still needs operator follow-up. Already
issued access tokens can remain valid until expiry; signing out does not revoke an APIM key.

The approved renewable editor route is the configured native Copilot CLI, including an IntelliJ
custom CLI ACP agent. Actual editor launch, expiry and failure/recovery still need acceptance;
the CLI fixture test alone does not prove either UI integration. Native VS Code Custom Endpoint
and IntelliJ AI Assistant keep per-user APIM subscription keys. Neither invokes this helper or
renews a pasted JWT automatically; no new native-provider adapter is part of this scope.

## Tests

`bash scripts/tests/copilot-macos-dependencies.Tests.sh` uses mocked tools to
exercise skip/repair, system trust, scoped environment settings, opt-out, missing
package/tool inputs, failed installation/verification, startup ordering and
token-helper isolation. Pass a standalone package directory and
`--configured-defaults` only for an explicitly prepared local test package.
These checks do not prove macOS Keychain persistence or authorize workstation
enrollment, actual renewal or deployment.

`npm test` uses locally signed fixture JWTs and a mocked keystore. It covers issuer/client/user/scope
checks, PKCE, expired-token refresh, rotation, concurrent callers, revoked grants, vault failures,
encrypted-cache tampering and configuration binding. Enrollment tests also cover UID discovery,
ID/access identity agreement, unchanged trust settings, user-bound storage, failed writes and
concurrent configuration changes. Launcher regressions cover first-run enrollment, explicit
rebinding, status/configuration failures, pin preservation and noninteractive credential-command
isolation. Native-module failure tests verify sanitized platform-specific guidance and rejection
before enrollment discovery, browser access or configuration changes. Entry-point regressions cover
direct and linked-directory execution, preserved main-module symlinks, linked files on Unix and
library imports with eval/non-file arguments. They verify nonempty status output and nonzero
token-acquisition failure rather than silent empty success. `BYOK_TEST_OS_KEYRING=1 npm test` additionally
creates and deletes one unique synthetic OS-keystore entry. The native Windows test passed; this
does not establish macOS/Linux keystore or real Okta acceptance. `npm audit --omit=dev` checks the
pinned dependency inventory.
