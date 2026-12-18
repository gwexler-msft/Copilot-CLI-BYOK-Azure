# VS Code ACP enterprise release and provenance

**Status:** internal enterprise side-load release plan; not a Marketplace publication.

The approved distribution model is a GitHub Release artifact for controlled enterprise
side-loading. The VSIX publisher string `local-foundry` is a private placeholder and is
not a verified VS Code Marketplace publisher identity. Do not publish this package to the
Marketplace under that name.

## Trust model

The release does not claim an embedded VSIX code-signing certificate. It uses:

1. A reviewed source commit on `main`.
2. Deterministic extension and VSIX builds from `package-lock.json`.
3. An independently reviewed SHA-256 receipt in
   [`scripts/vscode-acp-release.json`](../scripts/vscode-acp-release.json).
4. A GitHub Actions workflow identity, exact commit, run, and artifact hashes.
5. An SPDX 2.3 SBOM and bundled third-party licenses.
6. Enterprise installation from the approved GitHub Release URL or a controlled internal mirror.

The adjacent generated manifest is useful for consistency checks but is not an independent
trust anchor. The launcher accepts an artifact only when its hash also matches the reviewed
receipt committed in the repository.

## Release gate

Before creating a GitHub Release:

- The exact source is merged to `main` and static CI has passed.
- `npm run verify:release` passes.
- Native VS Code Chat, real CLI, cancellation, model selection, and VSIX lifecycle evidence
  passes for the supported host matrix.
- The publisher remains `local-foundry` and the artifact is labeled internal side-load only.
- No customer identifiers, endpoints, credentials, IPs, prompts, or telemetry content are in
  release metadata.
- Direct Okta is not claimed supported unless #146 and #316 are accepted.

## Release workflow

Use [release-vscode-acp.yml](../.github/workflows/release-vscode-acp.yml). It:

- accepts only a `main` dispatch ref;
- installs locked dependencies and pins the qualified CLI/SDK;
- runs source, real-CLI, package, trusted-hash, and launcher verification;
- writes an exact-source SHA-256 manifest and GitHub provenance record;
- uploads the VSIX, generated package manifest, SPDX SBOM, and checksum file;
- creates a draft GitHub Release by default.

Creating a release is a shared, hard-to-reverse publication action. Review the generated draft,
artifact hashes, notes, and source SHA before publishing it.

## Publisher and signing non-goals

Unless a future approved decision changes this document:

- No Marketplace publisher account is created or shared.
- `local-foundry` is not represented as Microsoft, GitHub, or a verified publisher.
- No Authenticode/Trusted Signing certificate is asserted for the VSIX.
- No SHA-256 receipt alone is described as cryptographic code signing.
- No caller is instructed to bypass VS Code extension policy or enterprise allowlists.

## Enterprise installation

Download the approved VSIX and adjacent release manifest from the GitHub Release. Install through
the repository launcher or VS Code's `--install-extension` path. Distribution teams should
retain the release URL, workflow run, source SHA, artifact SHA, SBOM, and approval record.

## Future Marketplace option

Marketplace publication requires a separate approved organization-owned publisher identity,
token/secret handling model, marketplace metadata, signing/provenance policy, and support owner.
It is not implied by the internal `local-foundry` package identity and remains outside the
current release.
