#!/usr/bin/env node
// Writes the signed version.json that the 5K builds read from this
// repository's own update host.
//
// The app (see upstream's version_checker.cpp and updater/update_core.cpp)
//   - fetches https://<host>/version.json and compares its version with its own;
//   - takes downloads[<platform>], whose version, filename and url must be the
//     ones it expects for that release;
//   - installs only what downloads[<platform>].update says: a JSON payload and
//     an Ed25519 signature over exactly those bytes, checked against the public
//     key compiled into the app. The payload carries the installer's size and
//     SHA-256, so the installer itself needs no separate signature.
//
// Usage:
//   CROSSDESK_UPDATE_PRIVATE_KEY=<PEM> CROSSDESK_UPDATE_PUBLIC_KEY=<64 hex> \
//   node make-update-manifest.mjs --tag v1.2.3-20260101 --host update.example.com \
//     --site <dir> [--name <text>] [--notes <file>] [--current <file>]
//
// <dir> must already hold every installer under the name the app asks for
// (the upstream release name, without "-5k"). The script adds version.json and
// index.html to it. Exit code 3: the published manifest is already newer than
// --tag, nothing was written.
import { createHash, createPrivateKey, createPublicKey, sign, verify } from "node:crypto";
import { existsSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";

// Platform key the app reports -> installer name for a version (no leading v).
const PLATFORMS = {
  "windows-x64": (version) => `crossdesk-win-x64-v${version}.exe`,
  "macos-arm64": (version) => `crossdesk-macos-arm64-v${version}.pkg`,
};
const MAX_PACKAGE_SIZE = 2 * 1024 ** 3; // the app refuses anything larger
// RFC 8410 SubjectPublicKeyInfo prefix of an Ed25519 public key.
const SPKI_PREFIX = "302a300506032b6570032100";

function fail(message) {
  console.error(`make-update-manifest: ${message}`);
  process.exit(1);
}

function parseArgs(argv) {
  const known = new Set(["tag", "host", "site", "name", "notes", "current"]);
  const args = {};
  for (let i = 0; i < argv.length; i += 2) {
    const key = argv[i].replace(/^--/, "");
    if (!argv[i].startsWith("--") || !known.has(key) || i + 1 >= argv.length)
      fail(`unexpected argument: ${argv[i]}`);
    args[key] = argv[i + 1];
  }
  for (const key of ["tag", "host", "site"]) if (!args[key]) fail(`--${key} is required`);
  return args;
}

// Same three spellings as upstream's update_version_manifest.py:
// 1.2.3-<patch>-<yyyymmdd>, 1.2.3-<yyyymmdd>[-<patch>], 1.2.3[-<patch>].
function versionFields(text) {
  const version = text.replace(/^v/, "");
  const base = String.raw`[0-9]+(?:\.[0-9]+){1,3}`;
  const spellings = [
    new RegExp(`^(?<base>${base})-(?<patch>[0-9]+)-(?<date>[0-9]{8})$`),
    new RegExp(`^(?<base>${base})-(?<date>[0-9]{8})(?:-(?<patch>[0-9]+))?$`),
    new RegExp(`^(?<base>${base})(?:-(?<patch>[0-9]+))?$`),
  ];
  for (const spelling of spellings) {
    const match = spelling.exec(version);
    if (match) return { version, ...match.groups };
  }
  throw new Error(`invalid release version: ${text}`);
}

function releaseDate(fields) {
  if (!fields.date) return new Date().toISOString().slice(0, 10);
  const iso = `${fields.date.slice(0, 4)}-${fields.date.slice(4, 6)}-${fields.date.slice(6, 8)}`;
  const parsed = new Date(`${iso}T00:00:00Z`);
  if (Number.isNaN(parsed.getTime()) || parsed.toISOString().slice(0, 10) !== iso)
    throw new Error(`invalid release date in ${fields.version}`);
  return iso;
}

// The app orders releases by numeric components, then patch; never by date.
function releaseOrder(metadata) {
  const version = metadata.latest_version || metadata.version;
  if (typeof version !== "string" || !version) return null;
  const fields = versionFields(version);
  const numbers = fields.base.split(".").map(Number);
  while (numbers.length < 4) numbers.push(0);
  const inline = fields.patch || "0";
  let patch = inline.length <= 4 ? Number(inline) : 0;
  const explicit =
    typeof metadata.patch === "string" && /^[0-9]+$/.test(metadata.patch)
      ? Number(metadata.patch)
      : metadata.patch;
  if (Number.isInteger(explicit) && explicit >= 0 && explicit <= 2147483647) patch = explicit;
  return [...numbers, patch];
}

function compareOrder(a, b) {
  for (let i = 0; i < a.length; i += 1) if (a[i] !== b[i]) return a[i] < b[i] ? -1 : 1;
  return 0;
}

function loadKeys() {
  const pem = process.env.CROSSDESK_UPDATE_PRIVATE_KEY || "";
  const publicHex = process.env.CROSSDESK_UPDATE_PUBLIC_KEY || "";
  if (!pem.trim()) fail("CROSSDESK_UPDATE_PRIVATE_KEY is not set");
  if (!/^[0-9a-f]{64}$/.test(publicHex))
    fail("CROSSDESK_UPDATE_PUBLIC_KEY must be 64 lowercase hex characters");
  let privateKey;
  try {
    privateKey = createPrivateKey(pem);
  } catch {
    fail("CROSSDESK_UPDATE_PRIVATE_KEY is not a readable PEM private key");
  }
  if (privateKey.asymmetricKeyType !== "ed25519")
    fail("CROSSDESK_UPDATE_PRIVATE_KEY must be an Ed25519 key");
  const derived = createPublicKey(privateKey).export({ type: "spki", format: "der" });
  if (derived.toString("hex") !== SPKI_PREFIX + publicHex)
    fail("the signing key does not match the public key compiled into the app");
  const publicKey = createPublicKey({
    key: Buffer.from(SPKI_PREFIX + publicHex, "hex"),
    type: "spki",
    format: "der",
  });
  return { privateKey, publicKey };
}

function sha256File(path) {
  return createHash("sha256").update(readFileSync(path)).digest("hex");
}

// Repeats the checks of the app's VerifyEnvelope and DownloadUrl, so a
// manifest the app would reject is never published.
function checkLikeTheApp(manifest, host, publicKey) {
  const root = manifest.latest_version;
  if (!/^[0-9.-]+$/.test(root)) throw new Error(`the app rejects the version ${root}`);
  for (const [platform, filenameFor] of Object.entries(PLATFORMS)) {
    const download = manifest.downloads[platform];
    const filename = filenameFor(root);
    const url = `https://${host}/${filename}`;
    if (download.version !== root || download.filename !== filename || download.url !== url)
      throw new Error(`${platform}: download entry does not match the release`);
    const { payload, signature } = download.update;
    if (!/^[0-9a-f]{128}$/.test(signature) ||
        !verify(null, Buffer.from(payload, "utf8"), publicKey, Buffer.from(signature, "hex")))
      throw new Error(`${platform}: signature does not verify`);
    const signed = JSON.parse(payload);
    if (signed.schema !== 1 || signed.platform !== platform || signed.version !== root ||
        signed.filename !== filename || signed.url !== url ||
        !/^[0-9a-f]{64}$/.test(signed.sha256) ||
        !Number.isInteger(signed.size) || signed.size <= 0 || signed.size > MAX_PACKAGE_SIZE)
      throw new Error(`${platform}: signed payload is not what the app expects`);
  }
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  if (!/^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$/.test(args.host))
    fail(`--host must be a bare lowercase host name, got ${args.host}`);
  if (!args.tag.startsWith("v")) fail(`--tag must be a version tag such as v1.2.3, got ${args.tag}`);

  let fields;
  let metadata;
  try {
    fields = versionFields(args.tag);
    metadata = {
      latest_version: fields.version,
      version: fields.version,
      releaseDate: releaseDate(fields),
      patch: Number(fields.patch || 0),
    };
  } catch (error) {
    fail(error.message);
  }

  if (args.current && existsSync(args.current)) {
    let currentOrder = null;
    try {
      currentOrder = releaseOrder(JSON.parse(readFileSync(args.current, "utf8")));
    } catch {
      console.error("make-update-manifest: ignoring an unreadable current manifest");
    }
    if (currentOrder && compareOrder(releaseOrder(metadata), currentOrder) < 0) {
      console.error(`make-update-manifest: ${args.tag} is older than the published release; nothing written`);
      process.exit(3);
    }
  }

  const { privateKey, publicKey } = loadKeys();
  const downloads = {};
  for (const [platform, filenameFor] of Object.entries(PLATFORMS)) {
    const filename = filenameFor(fields.version);
    const path = join(args.site, filename);
    if (!existsSync(path)) fail(`missing installer: ${path}`);
    const size = statSync(path).size;
    if (size <= 0 || size > MAX_PACKAGE_SIZE) fail(`${filename} has an unusable size: ${size}`);
    const sha256 = sha256File(path);
    const url = `https://${args.host}/${filename}`;
    // Sorted keys, no spaces: the same bytes upstream's script signs.
    const payload = JSON.stringify({
      filename, platform, schema: 1, sha256, size, url, version: fields.version,
    });
    const signature = sign(null, Buffer.from(payload, "utf8"), privateKey).toString("hex");
    downloads[platform] = {
      url, filename, version: fields.version, releaseDate: metadata.releaseDate,
      size, sha256, update: { payload, signature },
    };
  }

  const manifest = {
    ...metadata,
    releaseName: args.name || `CrossDesk ${args.tag} (5K)`,
    releaseNotes: args.notes && existsSync(args.notes) ? readFileSync(args.notes, "utf8") : "",
    tagName: args.tag,
    downloads,
  };
  try {
    checkLikeTheApp(manifest, args.host, publicKey);
  } catch (error) {
    fail(error.message);
  }

  writeFileSync(join(args.site, "version.json"), `${JSON.stringify(manifest, null, 2)}\n`);
  writeFileSync(
    join(args.site, "index.html"),
    `<!doctype html>\n<meta charset="utf-8">\n<title>CrossDesk 5K updates</title>\n` +
      `<p>Update channel of the unofficial CrossDesk 5K builds. Current release: ${args.tag}.</p>\n`,
  );
  console.log(`version.json written for ${args.tag}: ${Object.keys(downloads).join(", ")}`);
}

main();
