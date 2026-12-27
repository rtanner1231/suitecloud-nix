#!/usr/bin/env bash
set -euo pipefail

FLAKE_FILE="flake.nix"
LOCK_FILE="package-lock.json"
PKG_NAME="@oracle/suitecloud-cli"

write_output() {
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "$1=$2" >> "$GITHUB_OUTPUT"
  fi
}

# Read current version from flake.nix
CURRENT_VERSION=$(grep -oP 'version = "\K[^"]+' "$FLAKE_FILE" | head -n1)
echo "Current version in ${FLAKE_FILE}: ${CURRENT_VERSION}"

# Fetch latest package metadata from npm registry
METADATA=$(curl -fsSL "https://registry.npmjs.org/${PKG_NAME}/latest")
LATEST_VERSION=$(echo "$METADATA" | jq -r '.version')
TARBALL_URL=$(echo "$METADATA" | jq -r '.dist.tarball')
TARBALL_INTEGRITY=$(echo "$METADATA" | jq -r '.dist.integrity // empty')

echo "Latest version on npm: ${LATEST_VERSION}"

if [[ "$LATEST_VERSION" == "$CURRENT_VERSION" && "${FORCE_UPDATE:-false}" != "true" ]]; then
  echo "Already up to date (${CURRENT_VERSION})."
  write_output "updated" "false"
  exit 0
fi

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

TARBALL="${WORK_DIR}/suitecloud-cli-${LATEST_VERSION}.tgz"
curl -fsSL "$TARBALL_URL" -o "$TARBALL"

# Compute sha256 SRI hash for the npm tarball (flake.nix uses the `sha256` attribute)
if [[ "$TARBALL_INTEGRITY" == sha256-* ]]; then
  TARBALL_HASH="$TARBALL_INTEGRITY"
else
  TARBALL_HASH=$(nix hash file --type sha256 --sri "$TARBALL")
fi

# Extract package/package.json from the tarball
PKG_DIR="${WORK_DIR}/pkg"
mkdir -p "$PKG_DIR"
tar -xzf "$TARBALL" -C "$PKG_DIR" --strip-components=1 package/package.json

# Read SDK JAR metadata from package.json
SDK_FILENAME=$(jq -r '.sdkFilename' "$PKG_DIR/package.json")
SDK_BASE_PATH=$(jq -r '.sdkDownloadUrl' "$PKG_DIR/package.json")
SDK_SHA256=$(jq -r '.sdkSha256 // empty' "$PKG_DIR/package.json")

if [[ -z "$SDK_FILENAME" || "$SDK_FILENAME" == "null" || -z "$SDK_BASE_PATH" || "$SDK_BASE_PATH" == "null" ]]; then
  echo "Error: missing sdkFilename or sdkDownloadUrl in package.json" >&2
  exit 1
fi

if [[ -n "$SDK_SHA256" ]]; then
  SDK_HASH=$(nix hash convert --hash-algo sha256 --from base16 --to sri "$SDK_SHA256")
else
  RAW_JAR_HASH=$(nix-prefetch-url --type sha256 "${SDK_BASE_PATH}/${SDK_FILENAME}")
  SDK_HASH=$(nix hash convert --hash-algo sha256 --to sri "$RAW_JAR_HASH")
fi

# Strip postinstall and any private bundleDependencies before regenerating package-lock.json
CLEAN_DIR="${WORK_DIR}/clean"
mkdir -p "$CLEAN_DIR"
jq '
  (.bundleDependencies // []) as $bundled |
  del(.scripts.postinstall, .bundleDependencies) |
  reduce $bundled[] as $dep (.; del(.dependencies[$dep]))
' "$PKG_DIR/package.json" > "$CLEAN_DIR/package.json"

npm install --package-lock-only --ignore-scripts --prefix "$CLEAN_DIR"
cp "$CLEAN_DIR/package-lock.json" "$LOCK_FILE"

NPM_DEPS_HASH=$(prefetch-npm-deps "$LOCK_FILE")

echo "Updating ${FLAKE_FILE}:"
echo "  version:          ${CURRENT_VERSION} -> ${LATEST_VERSION}"
echo "  src.sha256:       ${TARBALL_HASH}"
echo "  npmDepsHash:      ${NPM_DEPS_HASH}"
echo "  sdfFileName:      ${SDK_FILENAME}"
echo "  basePath:         ${SDK_BASE_PATH}"
echo "  suiteCloudCliJar: ${SDK_HASH}"

# Update flake.nix in place
LATEST_VERSION="$LATEST_VERSION" \
TARBALL_HASH="$TARBALL_HASH" \
NPM_DEPS_HASH="$NPM_DEPS_HASH" \
SDK_FILENAME="$SDK_FILENAME" \
SDK_BASE_PATH="$SDK_BASE_PATH" \
SDK_HASH="$SDK_HASH" \
node -e '
const fs = require("fs");
const path = process.argv[1];
let content = fs.readFileSync(path, "utf8");

function replaceOnce(regex, replacement, label) {
  const matches = content.match(new RegExp(regex.source, regex.flags.includes("g") ? regex.flags : regex.flags + "g"));
  if (!matches || matches.length !== 1) {
    throw new Error(`Expected exactly 1 match for ${label}, found ${matches ? matches.length : 0}`);
  }
  content = content.replace(regex, replacement);
}

replaceOnce(/version = "[^"]+";/, `version = "${process.env.LATEST_VERSION}";`, "version");
replaceOnce(
  /(url = "https:\/\/registry\.npmjs\.org\/@oracle\/suitecloud-cli\/-\/suitecloud-cli-\$\{version\}\.tgz";\s*\n\s*sha256 = ")[^"]+(";)/,
  `$1${process.env.TARBALL_HASH}$2`,
  "src.sha256"
);
replaceOnce(/npmDepsHash = "[^"]+";/, `npmDepsHash = "${process.env.NPM_DEPS_HASH}";`, "npmDepsHash");
replaceOnce(/sdfFileName = "[^"]+";/, `sdfFileName = "${process.env.SDK_FILENAME}";`, "sdfFileName");
replaceOnce(/basePath = "[^"]+";/, `basePath = "${process.env.SDK_BASE_PATH}";`, "basePath");
replaceOnce(
  /(url = "\$\{basePath\}\/\$\{sdfFileName\}";\s*\n\s*sha256 = ")[^"]+(";)/,
  `$1${process.env.SDK_HASH}$2`,
  "suiteCloudCliJar.sha256"
);

fs.writeFileSync(path, content);
' "$FLAKE_FILE"

write_output "updated" "true"
write_output "old_version" "$CURRENT_VERSION"
write_output "new_version" "$LATEST_VERSION"
write_output "sdk_filename" "$SDK_FILENAME"
