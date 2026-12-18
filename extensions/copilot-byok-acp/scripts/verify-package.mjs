import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile, rm } from "node:fs/promises";
import path from "node:path";
import yauzl from "yauzl";
import { packageExtension } from "./package.mjs";
import { artifactsDirectory, extensionRoot } from "./paths.mjs";

const packageJson = JSON.parse(
  await readFile(path.join(extensionRoot, "package.json"), "utf8")
);
const output = path.join(
  artifactsDirectory,
  `${packageJson.name}-${packageJson.version}.verify.vsix`
);
const primaryOutput = path.join(
  artifactsDirectory,
  `${packageJson.name}-${packageJson.version}.vsix`
);
const sbomPath = `${output}.SBOM.spdx.json`;
const expectedEntries = [
  "[Content_Types].xml",
  "extension.vsixmanifest",
  "extension/LICENSE.txt",
  "extension/README.md",
  "extension/ThirdPartyNotices.txt",
  "extension/SBOM.spdx.json",
  "extension/licenses/agentclientprotocol-sdk.txt",
  "extension/licenses/zod.txt",
  "extension/cli-companion/bridge.cjs",
  "extension/cli-companion/bridgeFiles.cjs",
  "extension/cli-companion/extension.mjs",
  "extension/dist/extension.cjs",
  "extension/dist/extension.cjs.LEGAL.txt",
  "extension/package.json"
].sort();

const manifest = await packageExtension(output);
const bytes = await readFile(output);
const primaryBytes = await readFile(primaryOutput);
assert.equal(
  createHash("sha256").update(bytes).digest("hex"),
  manifest.sha256,
  "manifest hash must match packaged bytes"
);
assert.equal(
  createHash("sha256").update(primaryBytes).digest("hex"),
  manifest.sha256,
  "two clean package inputs must produce identical VSIX bytes"
);

const entries = await new Promise((resolve, reject) => {
  yauzl.fromBuffer(bytes, { lazyEntries: true }, (openError, zipFile) => {
    if (openError) {
      reject(openError);
      return;
    }
    const found = [];
    zipFile.readEntry();
    zipFile.on("entry", (entry) => {
      found.push(entry.fileName);
      zipFile.readEntry();
    });
    zipFile.on("end", () => resolve(found));
    zipFile.on("error", reject);
  });
});

assert.deepEqual(entries.sort(), expectedEntries);
assert.equal(
  manifest.files.some(({ path: entryPath, sha256 }) =>
    entryPath === "extension/dist/extension.cjs" && /^[a-f0-9]{64}$/.test(sha256)
  ),
  true
);
const sbom = JSON.parse(await readFile(sbomPath, "utf8"));
assert.equal(sbom.spdxVersion, "SPDX-2.3");
assert.equal(sbom.dataLicense, "CC0-1.0");
assert.deepEqual(
  sbom.packages.map(({ name }) => name).sort(),
  ["@agentclientprotocol/sdk", "copilot-byok-acp", "zod"].sort()
);
assert.equal(
  sbom.relationships.filter(({ relationshipType }) =>
    relationshipType === "DEPENDS_ON"
  ).length,
  2
);
await rm(output, { force: true });
await rm(`${output}.manifest.json`, { force: true });
await rm(`${output}.SBOM.spdx.json`, { force: true });
process.stdout.write("Verified reproducible VSIX bytes, structure, manifest, and hashes.\n");
