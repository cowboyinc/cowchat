#!/bin/sh
# Fetches Core's cowchat-server for one platform (darwin-arm64, linux-arm64 or
# linux-x64) from the Core CLI release that cowchat-server.env pins, into a
# folder, and prints the extracted binary's path. The archive is refused, and
# deleted, unless its SHA-256 matches the pin. An archive already in the folder
# is checked the same way instead of downloaded again.
#
# Usage: scripts/fetch-core-server.sh PLATFORM FOLDER
# COWCHAT_SERVER_PIN names a different pin file.
set -eu

PLATFORM=$1
FOLDER=$2
PIN=${COWCHAT_SERVER_PIN:-"$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)/cowchat-server.env"}
. "$PIN"
case $PLATFORM in
	darwin-arm64) PINNED=${COWCHAT_SERVER_DARWIN_ARM64_SHA256:-} ;;
	linux-arm64) PINNED=${COWCHAT_SERVER_LINUX_ARM64_SHA256:-} ;;
	linux-x64) PINNED=${COWCHAT_SERVER_LINUX_X64_SHA256:-} ;;
	*)
		printf 'Unsupported cowchat-server platform: %s\n' "$PLATFORM" >&2
		exit 64
		;;
esac
case $PINNED in
	*[!0-9a-f]*|'')
		printf 'The cowchat-server pin has no %s digest: %s\n' "$PLATFORM" "$PIN" >&2
		exit 1
		;;
esac
NAME="cowchat-server-$PLATFORM.tar.gz"
URL="https://github.com/cowboyinc/cowboy-cli/releases/download/$CORE_CLI_TAG/$NAME"
ARCHIVE="$FOLDER/$NAME"
mkdir -p "$FOLDER"
if [ ! -f "$ARCHIVE" ]; then
	curl --fail --location --silent --show-error --proto '=https' --tlsv1.2 \
		--output "$ARCHIVE.part" "$URL"
	mv "$ARCHIVE.part" "$ARCHIVE"
fi
DIGEST=$(shasum -a 256 "$ARCHIVE" | awk '{ print $1 }')
if [ "$DIGEST" != "$PINNED" ]; then
	printf 'Core cowchat-server archive digest mismatch: got %s, pinned %s (%s).\n' \
		"$DIGEST" "$PINNED" "$URL" >&2
	rm -f "$ARCHIVE"
	exit 1
fi
rm -f "$FOLDER/cowchat-server"
tar -xzf "$ARCHIVE" -C "$FOLDER" cowchat-server
printf '%s\n' "$FOLDER/cowchat-server"
