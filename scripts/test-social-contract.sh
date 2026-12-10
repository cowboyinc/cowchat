#!/usr/bin/env bash
# Checks the server's real replies against the apps' decoders. The server's
# Rust tests write the replies into a temporary folder, and the Swift tests in
# CowchatKit and CowchatMac decode them.
set -euo pipefail

cowchat_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
repository_root="$(git -C "$cowchat_root" rev-parse --show-toplevel)"
contract_dir="$(mktemp -d "${TMPDIR:-/tmp}/cowchat-social-contract.XXXXXX")"
trap 'rm -rf "$contract_dir"' EXIT
export COWCHAT_SOCIAL_CALLBACK_FIXTURE="$contract_dir/callback.json"
export COWCHAT_CONTRACT_FIXTURES_DIR="$contract_dir/replies"
mkdir "$COWCHAT_CONTRACT_FIXTURES_DIR"

cd "$repository_root"
cargo test --locked -p cowchat-server --lib -- social::tests social::contract_tests
test -s "$COWCHAT_SOCIAL_CALLBACK_FIXTURE"
for reply in rooms participants invitation-create inbox inbox-read inbox-done inbox-undone team setup credential-create credential-handover; do
  test -s "$COWCHAT_CONTRACT_FIXTURES_DIR/$reply.json"
done

# `swift test` exits 0 when its filter matches nothing or the test skips, so
# the test must also print that it passed.
swift_test() {
  local log="$contract_dir/swift-test.log"
  swift test --package-path "$1" --filter "$2" 2>&1 | tee "$log"
  if ! grep -qF "${2##*/}]' passed" "$log"; then
    echo "$2 did not run and pass" >&2
    return 1
  fi
}
swift_test "$cowchat_root/apps/CowchatKit" SocialWireContractTests/testServerContractFixturesDecode
swift_test "$cowchat_root/apps/CowchatMac" SocialTests/testServerCallbackContractFixtureAccepted
