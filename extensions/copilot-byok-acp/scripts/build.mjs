import { existsSync } from "node:fs";
import { mkdir, writeFile } from "node:fs/promises";
import { build } from "esbuild";
import path from "node:path";
import { distDirectory, extensionRoot } from "./paths.mjs";

await mkdir(distDirectory, { recursive: true });

await build({
  entryPoints: [path.join(extensionRoot, "src", "extension.ts")],
  outfile: path.join(distDirectory, "extension.cjs"),
  bundle: true,
  format: "cjs",
  platform: "node",
  target: "node22.18",
  sourcemap: false,
  legalComments: "linked",
  external: ["vscode"],
  logLevel: "info",
  metafile: true
});

const legalNotices = path.join(distDirectory, "extension.cjs.LEGAL.txt");
if (!existsSync(legalNotices)) {
  await writeFile(
    legalNotices,
    "Bundled runtime legal notices\n\nNo third-party production code is bundled in this build.\n",
    "utf8"
  );
}
