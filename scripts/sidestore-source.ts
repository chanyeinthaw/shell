/**
 * Writes a SideStore/AltStore source listing one Shell build. Adding the source's stable URL
 * (releases/latest/download/source.json) to SideStore lets it install and update Shell.
 *
 *   node scripts/sidestore-source.ts --version 0.2.0 --build 12 --ipa Shell.ipa \
 *     --download-url <url to Shell.ipa> --icon-url <url> --out source.json
 */
import { statSync, writeFileSync } from "node:fs"
import { parseArgs } from "node:util"

const { values } = parseArgs({
  options: {
    version: { type: "string" },
    build: { type: "string" },
    ipa: { type: "string" },
    "download-url": { type: "string" },
    "icon-url": { type: "string" },
    out: { type: "string" },
  },
})
const { version, build, ipa, "download-url": downloadURL, "icon-url": iconURL, out } = values
if (!version || !build || !ipa || !downloadURL || !iconURL || !out) {
  throw new Error("usage: --version --build --ipa --download-url --icon-url --out are all required")
}

const source = {
  name: "Shell",
  identifier: "dev.chan.shell.source",
  apps: [
    {
      name: "Shell",
      bundleIdentifier: "dev.chan.shell",
      developerName: "Chan",
      localizedDescription: "Host for personal web mini apps.",
      iconURL,
      versions: [
        {
          version,
          buildVersion: build,
          date: new Date().toISOString(),
          downloadURL,
          size: statSync(ipa).size,
          minOSVersion: "17.0",
        },
      ],
      appPermissions: {
        entitlements: [],
        privacy: {
          NSCameraUsageDescription: "Mini apps can use the camera.",
          NSFaceIDUsageDescription: "Mini apps can ask you to confirm with Face ID.",
        },
      },
    },
  ],
  news: [],
}

writeFileSync(out, JSON.stringify(source, null, 2))
