import { createHash } from "node:crypto";
import { createWriteStream } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import yazl from "yazl";
import { artifactsDirectory, extensionRoot } from "./paths.mjs";
import { generateSbom } from "./generate-sbom.mjs";

const packageJson = JSON.parse(
  await readFile(path.join(extensionRoot, "package.json"), "utf8")
);
const fixedDate = new Date(2000, 0, 1, 0, 0, 0);

function xmlEscape(value) {
  return String(value)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&apos;");
}

function contentTypesXml() {
  return [
    '<?xml version="1.0" encoding="utf-8"?>',
    '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">',
    '<Default Extension=".cjs" ContentType="application/octet-stream"/>',
    '<Default Extension=".json" ContentType="application/json"/>',
    '<Default Extension=".md" ContentType="text/markdown"/>',
    '<Default Extension=".txt" ContentType="text/plain"/>',
    '<Default Extension=".vsixmanifest" ContentType="text/xml"/>',
    "</Types>",
    ""
  ].join("\n");
}

function vsixManifestXml() {
  const extensionId = packageJson.name;
  const publisher = xmlEscape(packageJson.publisher);
  const displayName = xmlEscape(packageJson.displayName);
  const description = xmlEscape(packageJson.description);
  const engine = xmlEscape(packageJson.engines.vscode);
  return [
    '<?xml version="1.0" encoding="utf-8"?>',
    '<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011">',
    "  <Metadata>",
    `    <Identity Language="en-US" Id="${extensionId}" Version="${packageJson.version}" Publisher="${publisher}"/>`,
    `    <DisplayName>${displayName}</DisplayName>`,
    `    <Description xml:space="preserve">${description}</Description>`,
    "    <Tags>ACP,BYOK,Copilot CLI,Chat</Tags>",
    "    <Categories>AI,Other</Categories>",
    "    <Properties>",
    `      <Property Id="Microsoft.VisualStudio.Code.Engine" Value="${engine}"/>`,
    '      <Property Id="Microsoft.VisualStudio.Code.ExtensionKind" Value="ui"/>',
    '      <Property Id="Microsoft.VisualStudio.Code.ExecutesCode" Value="true"/>',
    '      <Property Id="Microsoft.VisualStudio.Services.GitHubFlavoredMarkdown" Value="true"/>',
    '      <Property Id="Microsoft.VisualStudio.Services.Content.Pricing" Value="Free"/>',
    "    </Properties>",
    "    <License>extension/LICENSE.txt</License>",
    "  </Metadata>",
    '  <Installation><InstallationTarget Id="Microsoft.VisualStudio.Code"/></Installation>',
    "  <Dependencies/>",
    "  <Assets>",
    '    <Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/>',
    '    <Asset Type="Microsoft.VisualStudio.Services.Content.Details" Path="extension/README.md" Addressable="true"/>',
    '    <Asset Type="Microsoft.VisualStudio.Services.Content.License" Path="extension/LICENSE.txt" Addressable="true"/>',
    "  </Assets>",
    "</PackageManifest>",
    ""
  ].join("\n");
}

async function requiredFile(relativePath) {
  const contents = await readFile(path.join(extensionRoot, relativePath));
  if (/\.(?:cjs|js|json|md|mjs|txt|ts)$/i.test(relativePath)) {
    return Buffer.from(contents.toString("utf8").replace(/\r\n?/g, "\n"));
  }
  return contents;
}

export async function packageExtension(outputPath = path.join(
  artifactsDirectory,
  `${packageJson.name}-${packageJson.version}.vsix`
)) {
  const bundledLegalPath = "dist/extension.cjs.LEGAL.txt";
  const sbom = Buffer.from(`${JSON.stringify(await generateSbom(), null, 2)}\n`);
  const entries = [
    ["[Content_Types].xml", Buffer.from(contentTypesXml())],
    ["extension.vsixmanifest", Buffer.from(vsixManifestXml())],
    ["extension/LICENSE.txt", await requiredFile("LICENSE.txt")],
    ["extension/README.md", await requiredFile("README.md")],
    ["extension/ThirdPartyNotices.txt", await requiredFile("ThirdPartyNotices.txt")],
    ["extension/SBOM.spdx.json", sbom],
    ["extension/licenses/agentclientprotocol-sdk.txt",
      await requiredFile("node_modules/@agentclientprotocol/sdk/LICENSE")],
    ["extension/licenses/zod.txt", await requiredFile("node_modules/zod/LICENSE")],
    ["extension/cli-companion/bridge.cjs", await requiredFile("cli-companion/bridge.cjs")],
    ["extension/cli-companion/bridgeFiles.cjs", await requiredFile("cli-companion/bridgeFiles.cjs")],
    ["extension/cli-companion/extension.mjs", await requiredFile("cli-companion/extension.mjs")],
    ["extension/dist/extension.cjs", await requiredFile("dist/extension.cjs")],
    ["extension/dist/extension.cjs.LEGAL.txt", await requiredFile(bundledLegalPath)],
    ["extension/package.json", await requiredFile("package.json")]
  ];

  await mkdir(path.dirname(outputPath), { recursive: true });
  const zip = new yazl.ZipFile();
  for (const [name, contents] of entries.sort(([left], [right]) =>
    left < right ? -1 : left > right ? 1 : 0
  )) {
    zip.addBuffer(contents, name, {
      mtime: fixedDate,
      mode: 0o100644,
      forceDosTimestamp: true
    });
  }

  const output = createWriteStream(outputPath);
  zip.outputStream.pipe(output);
  await new Promise((resolve, reject) => {
    output.once("error", reject);
    output.once("finish", resolve);
    zip.outputStream.once("error", reject);
    zip.end();
  });

  const bytes = await readFile(outputPath);
  const sha256 = createHash("sha256").update(bytes).digest("hex");
  const manifest = {
    format: 1,
    name: packageJson.name,
    version: packageJson.version,
    publisher: packageJson.publisher,
    publisherVerification: "not claimed",
    artifact: path.basename(outputPath),
    bytes: bytes.length,
    sha256,
    files: entries.map(([name, contents]) => ({
      path: name,
      bytes: contents.length,
      sha256: createHash("sha256").update(contents).digest("hex")
    }))
  };
  await writeFile(
    `${outputPath}.manifest.json`,
    `${JSON.stringify(manifest, null, 2)}\n`,
    "utf8"
  );
  await writeFile(
    `${outputPath}.SBOM.spdx.json`,
    sbom
  );
  return manifest;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const manifest = await packageExtension();
  process.stdout.write(
    `Packaged ${manifest.name} ${manifest.version}: ${manifest.artifact} (${manifest.sha256})\n`
  );
}
