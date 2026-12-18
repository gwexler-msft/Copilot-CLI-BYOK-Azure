# Copilot BYOK ACP Client

Source-first VS Code extension package for presenting an existing interactive Copilot CLI
conversation in native VS Code Chat.

The package includes a source-readable CLI companion and a native VS Code Chat participant.
The participant discovers one matching SDK-owned Copilot CLI session and routes prompts through
the authenticated same-user ACP bridge. It does not configure a provider or acquire credentials.
The BYOK launcher installs the companion, opens VS Code without provider credentials, and owns
the lifetime of the CLI session.

## Development

Requires Node.js 22.18+ and npm.

```powershell
npm ci
npm run verify
```

The build writes generated files only under `dist` and `artifacts`. The VSIX package contains
the generated runtime, CLI companion sources, package manifest, README, MIT license, and
third-party notice, plus an SPDX SBOM.

## Security boundary

The extension must never acquire or receive gateway tokens. The interactive Copilot CLI owns
provider configuration and the pinned Entra/Okta credential command. VS Code receives only
presentation and ACP session updates.

Launch from a trusted workspace with the repository's renewable BYOK launcher:

```powershell
.\scripts\copilot-cli-byok.ps1 -AuthMode jwt -RefreshToken -VSCodeChat `
  -VSCodeSdkPath '<pinned @github/copilot-sdk package>' ...
```

The launcher installs the approved VSIX and companion, opens VS Code without provider
credentials, then starts an SDK-owned CLI session with `requestExtensions: true` and the pinned
SDK's `dist\extension.js` supplied through `--extension-sdk-path`. A raw interactive CLI process
does not request extension loading and therefore is not a supported substitute. The owner
automatically approves only the companion's bootstrap permission; ordinary tool permissions
remain in the VS Code ACP permission flow. Run **Copilot BYOK ACP: Open Native Copilot Chat**
after the bridge is running.

See the repository's [architecture and phased delivery plan](../../docs/vscode-acp-extension.md).
Release identity and enterprise side-load distribution are defined in the
[release and provenance guide](../../docs/vscode-acp-release.md).

`local-foundry` is a private placeholder, not a verified VS Code Marketplace publisher.
