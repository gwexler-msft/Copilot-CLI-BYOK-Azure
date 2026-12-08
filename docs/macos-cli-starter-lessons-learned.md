# macOS starter: prerequisites and dependency repair

This guide describes generic source behavior and local test procedures. It
contains no workstation incident history, real configuration, reported recovery,
enrollment receipt or deployment acceptance.

## Prerequisites and launch

Use an approved Node.js 22+ runtime, its matching npm, and the standalone Copilot
CLI. The CLI and an IDE extension are separate prerequisites. Tool discovery
checks existing Homebrew, npm and user-managed runtime directories without
sourcing shell profiles or installing those tools.

Run the starter with Bash, including from macOS's default zsh shell. Only source
it from Bash. Ship every shell file as valid UTF-8 without a BOM and with LF
line endings; verify distributed file bytes rather than a folder timestamp.
Keep the starter, shared resolver, token helpers and matching Okta package
together. Update private deployment settings through their approved separate
process, not by inserting them into this source review copy.

The generic starter retains subscription-key defaults. Okta mode needs explicit
private configuration and renewable-credential support. Keep actual endpoint,
client and user data outside this tree. A new shared configuration must leave
the user subject empty; do not redistribute another user's pin or encrypted cache.

## Automatic macOS Okta preparation

Before enrollment or Copilot startup, the shared resolver imports the helper and
checks native-keystore loading with the selected Node runtime. This probe does
not acquire a credential. A healthy package skips installation, even when npm
is unavailable.

For an unloadable package, automatic preparation requires:

- The readable matching manifest, lockfile and token helper.
- npm, a writable helper directory and approved access to the locked packages.
- A Node runtime supporting `--use-system-ca`; approved Node.js 22.19+ or a
  current 24+ release is recommended for repair.

The starter performs one `npm ci --include=optional --ignore-scripts --no-fund`
in the physical helper directory, then checks native loading again. Optional
packages include the required platform/architecture binding; never distribute
another OS or architecture's `node_modules`.

Installation uses `NODE_USE_SYSTEM_CA=1` and appends `--use-system-ca` to its
process-local `NODE_OPTIONS`, retaining existing options. Caller CA settings,
registry, manifest, lockfile, private client settings, subject and encrypted
cache are preserved. This trust selection applies to npm installation, not
later helper HTTPS requests. It does not install CA certificates.

Set `BYOK_INSTALL_DEPS=0` to disable automatic preparation on a managed Mac.
An unloadable package then stops with support guidance. Missing inputs,
installation errors, unsupported repair runtimes and failed verification also
stop before enrollment. Node/npm and Copilot are never installed by this path.
Linux/Windows Bash retain manual dependency setup, and the standalone token
helper never installs dependencies.

## Manual repair and troubleshooting

When automatic preparation is disabled or an older package needs manual repair,
use the same approved Node runtime for installation and launch. Restore the
matching package files and platform dependencies before retrying. Do not use
`sudo`, disable certificate verification, replace protected token storage with
plaintext, or change registries without approval.

For `SELF_SIGNED_CERT_IN_CHAIN`, have support validate the approved system trust
or supply an approved PEM bundle for `NODE_EXTRA_CA_CERTS`. Do not trust a
certificate copied from a failed connection. See
[Node.js system CA support](https://nodejs.org/api/cli.html#node_use_system_ca1).

Diagnose shell encoding, executable discovery, physical helper paths, native
loading, browser authentication, protected local persistence, token acquisition
and gateway admission separately. Empty credential output with exit zero is
not success. Never collect passwords, tokens, authorization codes or browser
callback URLs in support notes.

## Local checks and acceptance limits

The [mocked dependency/startup suite](../scripts/tests/copilot-macos-dependencies.Tests.sh)
exercises healthy/repair paths, feature-supported runtimes, scoped certificate
settings, opt-out, invalid flags, missing files/tools, failed install/verification,
preserved settings/cache and standalone-helper isolation. The prerequisite and
credential suites additionally cover discovery, encoding and existing startup
behavior.

These are synthetic checks, not proof of a real Mac's Keychain persistence,
enrollment, long-running renewal, actual model responses or distribution.
Target-Mac and any production acceptance require separately approved evidence.
Current local review results and limitations are in [VALIDATION.txt](../VALIDATION.txt).
