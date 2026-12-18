import { readFile } from "node:fs/promises";
import path from "node:path";
import { extensionRoot } from "./paths.mjs";

function spdxId(value) {
  return value.replace(/[^A-Za-z0-9.-]/g, "-").replace(/^-+|-+$/g, "");
}

function npmPurl(name, version) {
  return `pkg:npm/${encodeURIComponent(name).replaceAll("%2F", "/")}@${version}`;
}

export async function generateSbom() {
  const lock = JSON.parse(
    await readFile(path.join(extensionRoot, "package-lock.json"), "utf8")
  );
  const root = lock.packages[""];
  const productionEntries = Object.entries(lock.packages)
    .filter(([name, value]) =>
      name.startsWith("node_modules/") && value.dev !== true && !value.optional
    )
    .sort(([left], [right]) => left.localeCompare(right));
  const rootId = `SPDXRef-${spdxId(root.name)}-${spdxId(root.version)}`;
  const dependencyPackages = productionEntries.map(([location, value]) => {
    const name = location.slice("node_modules/".length);
    const id = `SPDXRef-${spdxId(name)}-${spdxId(value.version)}`;
    return {
      id,
      name,
      version: value.version,
      license: value.license || "NOASSERTION",
      downloadLocation: value.resolved || "NOASSERTION",
      purl: npmPurl(name, value.version),
      integrity: value.integrity || "NOASSERTION"
    };
  });
  const packages = [{
    name: root.name,
    SPDXID: rootId,
    versionInfo: root.version,
    downloadLocation: "NOASSERTION",
    licenseConcluded: root.license || "NOASSERTION",
    licenseDeclared: root.license || "NOASSERTION",
    filesAnalyzed: false,
    primaryPackagePurpose: "APPLICATION"
  }, ...dependencyPackages.map((dependency) => ({
    name: dependency.name,
    SPDXID: dependency.id,
    versionInfo: dependency.version,
    downloadLocation: dependency.downloadLocation,
    licenseConcluded: dependency.license,
    licenseDeclared: dependency.license,
    filesAnalyzed: false,
    externalRefs: [{
      referenceCategory: "PACKAGE-MANAGER",
      referenceType: "purl",
      referenceLocator: dependency.purl
    }],
    sourceInfo: `package-lock.json integrity: ${dependency.integrity}`
  }))];

  return {
    spdxVersion: "SPDX-2.3",
    dataLicense: "CC0-1.0",
    SPDXID: "SPDXRef-DOCUMENT",
    name: `${root.name}-${root.version}`,
    documentNamespace:
      `https://github.com/gwexler-msft/Copilot-CLI-BYOK-Azure/spdx/${root.name}/${root.version}`,
    creationInfo: {
      created: "2000-01-01T00:00:00Z",
      creators: ["Tool: copilot-byok-acp-sbom"],
      licenseListVersion: "3.25"
    },
    packages,
    relationships: [{
      spdxElementId: "SPDXRef-DOCUMENT",
      relationshipType: "DESCRIBES",
      relatedSpdxElement: rootId
    }, ...dependencyPackages.map((dependency) => ({
      spdxElementId: rootId,
      relationshipType: "DEPENDS_ON",
      relatedSpdxElement: dependency.id
    }))]
  };
}
