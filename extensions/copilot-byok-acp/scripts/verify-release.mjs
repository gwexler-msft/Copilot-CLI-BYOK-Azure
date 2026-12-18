import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import path from "node:path";
import { artifactsDirectory, extensionRoot } from "./paths.mjs";

const repositoryRoot = path.resolve(extensionRoot, "..", "..");
const packageJson = JSON.parse(
  await readFile(path.join(extensionRoot, "package.json"), "utf8")
);
const release = JSON.parse(
  await readFile(path.join(repositoryRoot, "scripts", "vscode-acp-release.json"), "utf8")
);
const artifactPath = path.join(
  artifactsDirectory,
  `${packageJson.name}-${packageJson.version}.vsix`
);
const manifestPath = `${artifactPath}.manifest.json`;
const artifact = await readFile(artifactPath);
const manifest = JSON.parse(await readFile(manifestPath, "utf8"));
const sha256 = createHash("sha256").update(artifact).digest("hex");

assert.equal(release.version, packageJson.version);
assert.equal(release.extensionId, `${packageJson.publisher}.${packageJson.name}`);
assert.equal(manifest.sha256, sha256);
assert.equal(release.sha256, sha256, "Update the independently pinned release receipt.");
assert.equal(release.distribution, "github-enterprise-side-load");
assert.equal(release.signing, "sha256-github-provenance");
process.stdout.write(
  `Verified approved enterprise side-load release ${release.version}: ${sha256}\n`
);
