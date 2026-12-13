#!/bin/sh
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
REPO_ROOT=$(CDPATH='' cd -- "$ROOT/../.." && pwd)
cd "$ROOT"

PRODUCT="CowchatMac"
APP_NAME="Cowchat.app"
SERVER_NAME="cowchat-server"
BRIDGE_NAME="cowchat-codex"
CLI_NAME="cowchat"
WORKSPACE_MANIFEST="$REPO_ROOT/Cargo.toml"
CARGO_TARGET=${CARGO_TARGET_DIR:-"$REPO_ROOT/target"}
# Core's cowchat-server release this app bundles: tag, version and digest.
SERVER_PIN=${COWCHAT_SERVER_PIN:-"$REPO_ROOT/cowchat-server.env"}
RUST_TOOLCHAIN=${COWCHAT_RUST_TOOLCHAIN:-stable}
APP_INFO_PLIST="$ROOT/AppBundle/Info.plist"
ICON_SOURCE="$ROOT/Sources/CowchatMac/Resources/CowchatIcon.png"
ICON_PACKAGE="$ROOT/Cowchat.icon"
SIGNING_IDENTITY=${COWCHAT_CODESIGN_IDENTITY:--}

WORKSPACE_VERSION=$(awk '
	$0 == "[workspace.package]" { in_workspace_package = 1; next }
	in_workspace_package && /^\[/ { exit }
	in_workspace_package && /^[[:space:]]*version[[:space:]]*=/ {
		version = $0
		sub(/^[^=]*=[[:space:]]*/, "", version)
		gsub(/[[:space:]\"]/, "", version)
		print version
		exit
	}
' "$WORKSPACE_MANIFEST")
if [ -z "$WORKSPACE_VERSION" ]; then
	printf 'Could not resolve the Cowchat workspace version from: %s\n' "$WORKSPACE_MANIFEST" >&2
	exit 1
fi
APP_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
	"$APP_INFO_PLIST" 2>/dev/null || true)
if [ -z "$APP_VERSION" ] || [ "$APP_VERSION" != "$WORKSPACE_VERSION" ]; then
	printf 'Cowchat app/workspace version mismatch (app=%s, workspace=%s).\n' \
		"${APP_VERSION:-<missing>}" "$WORKSPACE_VERSION" >&2
	exit 1
fi
. "$SERVER_PIN"
case $COWCHAT_SERVER_DARWIN_ARM64_SHA256 in
	*[!0-9a-f]*|'')
		printf 'The cowchat-server pin has no darwin-arm64 digest: %s\n' "$SERVER_PIN" >&2
		exit 1
		;;
esac
SERVER_ARCHIVE_NAME="$SERVER_NAME-darwin-arm64.tar.gz"
SERVER_ARCHIVE_URL="https://github.com/cowboyinc/cowboy-cli/releases/download/$CORE_CLI_TAG/$SERVER_ARCHIVE_NAME"
SERVER_FETCH_DIR="$CARGO_TARGET/core-$SERVER_NAME/$CORE_CLI_TAG"

verify_server_binary() {
	server_path=$1
	verification_phase=$2
	if [ ! -f "$server_path" ] || [ ! -x "$server_path" ]; then
		printf 'Cowchat server helper is missing or not executable (%s): %s\n' \
			"$verification_phase" "$server_path" >&2
		exit 1
	fi
	if ! lipo "$server_path" -verify_arch arm64; then
		printf 'Cowchat server helper is not arm64 (%s).\n' "$verification_phase" >&2
		exit 1
	fi
	if ! server_version_output=$("$server_path" --version 2>/dev/null); then
		printf 'Cowchat server helper could not report its version (%s).\n' "$verification_phase" >&2
		exit 1
	fi
	if [ "$server_version_output" != "$SERVER_NAME $COWCHAT_SERVER_VERSION" ]; then
		printf 'Unexpected Cowchat server helper version (%s): %s\n' \
			"$verification_phase" "$server_version_output" >&2
		exit 1
	fi
}

verify_server_signature() {
	server_path=$1
	verification_phase=$2
	if ! codesign --verify --strict "$server_path"; then
		printf 'Cowchat server helper signature is invalid (%s): %s\n' \
			"$verification_phase" "$server_path" >&2
		exit 1
	fi
}

verify_helper_binary() {
	helper_path=$1
	helper_name=$2
	verification_phase=$3
	if [ ! -f "$helper_path" ] || [ ! -x "$helper_path" ] || \
		! lipo "$helper_path" -verify_arch arm64; then
		printf 'Cowchat helper is missing, not executable, or not arm64 (%s): %s\n' \
			"$verification_phase" "$helper_path" >&2
		exit 1
	fi
	if ! helper_version_output=$("$helper_path" --version 2>/dev/null) || \
		[ "$helper_version_output" != "$helper_name $WORKSPACE_VERSION" ]; then
		printf 'Unexpected Cowchat helper version (%s): %s\n' \
			"$verification_phase" "${helper_version_output:-<missing>}" >&2
		exit 1
	fi
}

if [ ! -d "$ICON_PACKAGE" ]; then
	printf 'Missing Icon Composer source: %s\n' "$ICON_PACKAGE" >&2
	exit 1
fi
if ! cmp -s "$ICON_SOURCE" "$ICON_PACKAGE/Assets/icon 2.png"; then
	printf '%s\n' 'The SwiftPM fallback icon does not match the Icon Composer source.' >&2
	exit 1
fi
if ! command -v xcrun >/dev/null 2>&1; then
	printf '%s\n' 'Missing xcrun; Xcode is required to compile Cowchat.icon.' >&2
	exit 1
fi
if ! command -v rustup >/dev/null 2>&1; then
	printf '%s\n' 'Missing rustup; it is required to build the macOS helpers.' >&2
	exit 1
fi
CARGO_BIN=$(rustup which --toolchain "$RUST_TOOLCHAIN" cargo)
RUSTC_BIN=$(rustup which --toolchain "$RUST_TOOLCHAIN" rustc)
if [ ! -x "$CARGO_BIN" ] || [ ! -x "$RUSTC_BIN" ]; then
	printf 'Rust toolchain %s does not provide executable cargo and rustc binaries.\n' \
		"$RUST_TOOLCHAIN" >&2
	exit 1
fi

# Apple Silicon only: Intel Macs are not supported.
for chart_asset in index.html client.js client.css; do
    if [ ! -s "$ROOT/Sources/CowchatMac/Bundled/Charts/$chart_asset" ]; then
        printf 'Missing chart assets. Run pnpm --dir tools/cowchat-charts install --frozen-lockfile and node tools/cowchat-charts/bundle-mac.mjs before packaging.\n' >&2
        exit 1
    fi
done
swift build -c release --arch arm64
BIN_DIR=$(swift build -c release --arch arm64 --show-bin-path)
APP_DIR="$BIN_DIR/$APP_NAME"
RESOURCE_BUNDLE="$BIN_DIR/${PRODUCT}_${PRODUCT}.bundle"
KIT_RESOURCE_BUNDLE="$BIN_DIR/CowchatKit_CowchatKit.bundle"

HELPER_TARGET=aarch64-apple-darwin
if ! rustup target list --installed --toolchain "$RUST_TOOLCHAIN" | \
	grep -Fxq "$HELPER_TARGET"; then
	printf 'Rust target %s is not installed for toolchain %s.\n' \
		"$HELPER_TARGET" "$RUST_TOOLCHAIN" >&2
	printf 'Install it with: rustup target add --toolchain %s %s\n' \
		"$RUST_TOOLCHAIN" "$HELPER_TARGET" >&2
	exit 1
fi
MACOSX_DEPLOYMENT_TARGET=13.0 CARGO_TARGET_DIR="$CARGO_TARGET" \
	RUSTC="$RUSTC_BIN" "$CARGO_BIN" build --locked --release --package "$BRIDGE_NAME" \
	--target "$HELPER_TARGET" --manifest-path "$WORKSPACE_MANIFEST"
MACOSX_DEPLOYMENT_TARGET=13.0 CARGO_TARGET_DIR="$CARGO_TARGET" \
	RUSTC="$RUSTC_BIN" "$CARGO_BIN" build --locked --release --package cowchat-cli \
	--target "$HELPER_TARGET" --manifest-path "$WORKSPACE_MANIFEST"
BUILT_BRIDGE="$CARGO_TARGET/$HELPER_TARGET/release/$BRIDGE_NAME"
BUILT_CLI="$CARGO_TARGET/$HELPER_TARGET/release/$CLI_NAME"
if [ ! -f "$BUILT_BRIDGE" ] || [ ! -f "$BUILT_CLI" ]; then
	printf '%s\n' 'Missing a release cowchat-codex or cowchat CLI build.' >&2
	exit 1
fi

# Core's server comes from its public CLI release, bound by the pinned digest.
SERVER_ARCHIVE="$SERVER_FETCH_DIR/$SERVER_ARCHIVE_NAME"
mkdir -p "$SERVER_FETCH_DIR"
if [ ! -f "$SERVER_ARCHIVE" ]; then
	curl --fail --location --silent --show-error --proto '=https' --tlsv1.2 \
		--output "$SERVER_ARCHIVE.part" "$SERVER_ARCHIVE_URL"
	mv "$SERVER_ARCHIVE.part" "$SERVER_ARCHIVE"
fi
SERVER_ARCHIVE_SHA256=$(shasum -a 256 "$SERVER_ARCHIVE" | awk '{ print $1 }')
if [ "$SERVER_ARCHIVE_SHA256" != "$COWCHAT_SERVER_DARWIN_ARM64_SHA256" ]; then
	printf 'Core cowchat-server archive digest mismatch: got %s, pinned %s (%s).\n' \
		"$SERVER_ARCHIVE_SHA256" "$COWCHAT_SERVER_DARWIN_ARM64_SHA256" "$SERVER_ARCHIVE_URL" >&2
	rm -f "$SERVER_ARCHIVE"
	exit 1
fi
rm -f "$SERVER_FETCH_DIR/$SERVER_NAME"
tar -xzf "$SERVER_ARCHIVE" -C "$SERVER_FETCH_DIR" "$SERVER_NAME"
FETCHED_SERVER="$SERVER_FETCH_DIR/$SERVER_NAME"

if [ ! -f "$BIN_DIR/$PRODUCT" ]; then
	printf '%s\n' "Missing release executable: $BIN_DIR/$PRODUCT" >&2
	exit 1
fi
if [ ! -d "$RESOURCE_BUNDLE" ]; then
	printf '%s\n' "Missing SwiftPM resource bundle: $RESOURCE_BUNDLE" >&2
	exit 1
fi
if [ ! -d "$KIT_RESOURCE_BUNDLE" ]; then
	printf '%s\n' "Missing SwiftPM resource bundle: $KIT_RESOURCE_BUNDLE" >&2
	exit 1
fi
if ! lipo "$BIN_DIR/$PRODUCT" -verify_arch arm64; then
	printf '%s\n' 'Release executable is not arm64.' >&2
	exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" \
	"$APP_DIR/Contents/Helpers" "$APP_DIR/Contents/Frameworks"
cp "$BIN_DIR/$PRODUCT" "$APP_DIR/Contents/MacOS/Cowchat"
cp "$APP_INFO_PLIST" "$APP_DIR/Contents/Info.plist"
cp -R "$RESOURCE_BUNDLE" "$APP_DIR/Contents/Resources/"
cp -R "$KIT_RESOURCE_BUNDLE" "$APP_DIR/Contents/Resources/"
# SwiftPM supplies a binary artifact; copy the complete framework (including
# symlinks and Sparkle's installer services), not just its linked executable.
SPARKLE_FRAMEWORK=$(find "${COWCHAT_SWIFT_ARTIFACTS_DIR:-$ROOT/.build/artifacts}" -type d -path '*/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework' -print)
if [ -z "$SPARKLE_FRAMEWORK" ] || [ "$(printf '%s\n' "$SPARKLE_FRAMEWORK" | wc -l | tr -d ' ')" != 1 ]; then
    printf '%s\n' 'Expected exactly one resolved Sparkle macOS framework.' >&2
    exit 1
fi
ditto "$SPARKLE_FRAMEWORK" "$APP_DIR/Contents/Frameworks/Sparkle.framework"
# The pinned binary distribution includes Sparkle's license and bundled
# third-party notices alongside the xcframework. Redistribute it in full.
SPARKLE_LICENSE="$(dirname "$(dirname "$(dirname "$SPARKLE_FRAMEWORK")")")/LICENSE"
if [ ! -s "$SPARKLE_LICENSE" ]; then
    printf '%s\n' 'The resolved Sparkle distribution is missing its license notices.' >&2
    exit 1
fi
cp "$SPARKLE_LICENSE" "$APP_DIR/Contents/Resources/Sparkle-LICENSE.txt"
SPARKLE="$APP_DIR/Contents/Frameworks/Sparkle.framework/Versions/B"
for component in Sparkle Autoupdate Updater.app XPCServices/Installer.xpc XPCServices/Downloader.xpc; do
    if [ ! -e "$SPARKLE/$component" ]; then
        printf 'Missing Sparkle component: %s\n' "$component" >&2
        exit 1
    fi
done

SERVER_HELPER="$APP_DIR/Contents/Helpers/$SERVER_NAME"
cp "$FETCHED_SERVER" "$SERVER_HELPER"
chmod 755 "$SERVER_HELPER"
verify_server_binary "$SERVER_HELPER" "built app before signing"
BRIDGE_HELPER="$APP_DIR/Contents/Helpers/$BRIDGE_NAME"
cp "$BUILT_BRIDGE" "$BRIDGE_HELPER"
chmod 755 "$BRIDGE_HELPER"
verify_helper_binary "$BRIDGE_HELPER" "$BRIDGE_NAME" "built app before signing"
CLI_HELPER="$APP_DIR/Contents/Helpers/$CLI_NAME"
cp "$BUILT_CLI" "$CLI_HELPER"
chmod 755 "$CLI_HELPER"
verify_helper_binary "$CLI_HELPER" "$CLI_NAME" "built app before signing"

TMP_BASE=$(CDPATH='' cd -- "${TMPDIR:-/tmp}" && pwd)
ICON_BUILD=$(mktemp -d "$TMP_BASE/CowchatIcon.XXXXXX")
INSTALL_DIR=''
INSTALL_APP=''
INSTALL_STAGE=''
INSTALL_BACKUP=''
INSTALL_SWAP_PENDING=0

cleanup() {
	cleanup_status=$?
	trap - EXIT HUP INT TERM
	cleanup_failed=0
	if [ "$INSTALL_SWAP_PENDING" -eq 1 ]; then
		if [ ! -e "$INSTALL_APP" ] && [ ! -L "$INSTALL_APP" ] && [ -e "$INSTALL_BACKUP" ]; then
			if mv "$INSTALL_BACKUP" "$INSTALL_APP"; then
				INSTALL_SWAP_PENDING=0
			else
				cleanup_failed=1
			fi
		else
			cleanup_failed=1
		fi
		if [ "$cleanup_failed" -ne 0 ]; then
			printf 'Could not restore the previous Cowchat.app; recovery files remain at: %s\n' "$INSTALL_STAGE" >&2
		fi
	fi
	if [ -n "$INSTALL_STAGE" ] && [ "$INSTALL_SWAP_PENDING" -eq 0 ]; then
		case $INSTALL_STAGE in
			"$INSTALL_DIR"/.cowchat-install.*)
				if ! /bin/rm -rf -- "$INSTALL_STAGE"; then cleanup_failed=1; fi
				;;
			*)
				printf 'Refusing to clean unexpected install staging path: %s\n' "$INSTALL_STAGE" >&2
				cleanup_failed=1
				;;
		esac
	fi
	case $ICON_BUILD in
		"$TMP_BASE"/CowchatIcon.*)
			if ! /bin/rm -rf -- "$ICON_BUILD"; then cleanup_failed=1; fi
			;;
		*)
			printf 'Refusing to clean unexpected icon staging path: %s\n' "$ICON_BUILD" >&2
			cleanup_failed=1
			;;
	esac
	if [ "$cleanup_status" -eq 0 ] && [ "$cleanup_failed" -ne 0 ]; then
		cleanup_status=1
	fi
	exit "$cleanup_status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$ICON_BUILD/out"
xcrun actool \
	--compile "$ICON_BUILD/out" \
	--platform macosx \
	--minimum-deployment-target 13.0 \
	--target-device mac \
	--app-icon Cowchat \
	--standalone-icon-behavior all \
	--output-partial-info-plist "$ICON_BUILD/partial.plist" \
	--output-format human-readable-text \
	"$ICON_PACKAGE" >/dev/null
cp "$ICON_BUILD/out/Assets.car" "$APP_DIR/Contents/Resources/Assets.car"
cp "$ICON_BUILD/out/Cowchat.icns" "$APP_DIR/Contents/Resources/Cowchat.icns"

if [ ! -s "$APP_DIR/Contents/Resources/Assets.car" ] || \
	[ ! -s "$APP_DIR/Contents/Resources/Cowchat.icns" ]; then
	printf '%s\n' 'Icon Composer did not produce the expected app icon artifacts.' >&2
	exit 1
fi

. "$ROOT/sign-sparkle.sh"
sign_sparkle_framework "$APP_DIR/Contents/Frameworks/Sparkle.framework" "$SIGNING_IDENTITY"

if [ "$SIGNING_IDENTITY" = "-" ]; then
	codesign --force --sign - "$SERVER_HELPER" >/dev/null
	verify_server_signature "$SERVER_HELPER" "built app"
	codesign --force --sign - "$BRIDGE_HELPER" >/dev/null
	verify_server_signature "$BRIDGE_HELPER" "built app"
	codesign --force --sign - "$CLI_HELPER" >/dev/null
	verify_server_signature "$CLI_HELPER" "built app"
	codesign --force --sign - "$APP_DIR" >/dev/null
else
	codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$SERVER_HELPER" >/dev/null
	verify_server_signature "$SERVER_HELPER" "built app"
	codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$BRIDGE_HELPER" >/dev/null
	verify_server_signature "$BRIDGE_HELPER" "built app"
	codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$CLI_HELPER" >/dev/null
	verify_server_signature "$CLI_HELPER" "built app"
	codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$APP_DIR" >/dev/null
fi
codesign --verify --deep --strict "$APP_DIR"

INSTALL_DIR=${COWCHAT_INSTALL_DIR:-"$HOME/Applications"}
mkdir -p "$INSTALL_DIR"
INSTALL_DIR=$(CDPATH='' cd -- "$INSTALL_DIR" && pwd)
INSTALL_APP="$INSTALL_DIR/$APP_NAME"
INSTALL_STAGE=$(mktemp -d "$INSTALL_DIR/.cowchat-install.XXXXXX")
INSTALL_CANDIDATE="$INSTALL_STAGE/$APP_NAME"
ditto "$APP_DIR" "$INSTALL_CANDIDATE"
codesign --verify --deep --strict "$INSTALL_CANDIDATE"
if ! lipo "$INSTALL_CANDIDATE/Contents/MacOS/Cowchat" -verify_arch arm64; then
	printf '%s\n' 'The staged installed app is not arm64.' >&2
	exit 1
fi
INSTALL_SERVER_HELPER="$INSTALL_CANDIDATE/Contents/Helpers/$SERVER_NAME"
verify_server_binary "$INSTALL_SERVER_HELPER" "staged installed app"
verify_server_signature "$INSTALL_SERVER_HELPER" "staged installed app"
INSTALL_BRIDGE_HELPER="$INSTALL_CANDIDATE/Contents/Helpers/$BRIDGE_NAME"
verify_helper_binary "$INSTALL_BRIDGE_HELPER" "$BRIDGE_NAME" "staged installed app"
verify_server_signature "$INSTALL_BRIDGE_HELPER" "staged installed app"
INSTALL_CLI_HELPER="$INSTALL_CANDIDATE/Contents/Helpers/$CLI_NAME"
verify_helper_binary "$INSTALL_CLI_HELPER" "$CLI_NAME" "staged installed app"
verify_server_signature "$INSTALL_CLI_HELPER" "staged installed app"

if [ -e "$INSTALL_APP" ] || [ -L "$INSTALL_APP" ]; then
	INSTALL_BACKUP="$INSTALL_STAGE/previous-$APP_NAME"
	INSTALL_SWAP_PENDING=1
	if ! mv "$INSTALL_APP" "$INSTALL_BACKUP"; then
		# rename(2) is atomic. If the original still exists and no backup was
		# created, there is nothing for cleanup to roll back.
		if { [ -e "$INSTALL_APP" ] || [ -L "$INSTALL_APP" ]; } && \
			[ ! -e "$INSTALL_BACKUP" ] && [ ! -L "$INSTALL_BACKUP" ]; then
			INSTALL_SWAP_PENDING=0
		fi
		printf '%s\n' 'Could not move the previous Cowchat.app into rollback staging.' >&2
		exit 1
	fi
fi
if ! mv "$INSTALL_CANDIDATE" "$INSTALL_APP"; then
	printf '%s\n' 'Could not publish the verified Cowchat.app candidate.' >&2
	exit 1
fi
INSTALL_SWAP_PENDING=0
/bin/rm -rf -- "$INSTALL_STAGE"
INSTALL_STAGE=''

printf 'Built: %s\n' "$APP_DIR"
printf 'Installed: %s\n' "$INSTALL_APP"
