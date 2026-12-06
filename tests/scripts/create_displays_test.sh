#!/usr/bin/env bash
# Offline proof of scripts/create-displays.sh (no chain, no network): a stub `sui` answers the one PTB per NFT type and the test checks what the
# script asked for (the registry object 0xd, the Publisher, the three display fields, share, the cap kept) and what it records afterwards.
#
#   tests/scripts/create_displays_test.sh
set -uo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }
WORK="$(mktemp -d)"
trap 'if [[ -n "$WORK" && "${WORK##*/}" == tmp.* ]]; then rm -rf -- "$WORK"; fi' EXIT
PASS=0; FAIL=0
# ok <message>: count and print a passing check.
ok()  { PASS=$((PASS + 1)); printf 'ok    %s\n' "$*"; }
# bad <message>: count and print a failing check (to standard error).
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$*" >&2; }
PKG="0x$(printf 'a%.0s' $(seq 64))"; PUBL="0x$(printf 'b%.0s' $(seq 64))"; ME="0x$(printf '1%.0s' $(seq 64))"
D="$WORK/repo"; mkdir -p "$D/scripts" "$D/bin"
cp "$SRC/scripts/create-displays.sh" "$D/scripts/"
echo '{"testnet":{"platformConfigId":"0x1","authorityObjects":{"platformAdminCap":"0x2","publisher":"0x3","upgradeCap":"0x4"}}}' > "$D/deployments.json"
# The stub CLI: `client active-address` prints ME; `client ptb ...` logs its arguments and prints a JSON result that creates a Display and a DisplayCap
# of the type named in the first move-call (STUB_MODE=nocap omits the cap, to test the refusal).
cat > "$D/bin/sui" <<'STUB'
#!/usr/bin/env bash
if [[ "$1 $2" == "client active-address" ]]; then echo "$STUB_ME"; exit 0; fi
if [[ "$1 $2" == "client ptb" ]]; then
  echo "$*" >> "$STUB_LOG"
  T="$(grep -o 'new_with_publisher<[^>]*>' <<<"$*" | head -1 | sed 's/new_with_publisher<//; s/>$//')"
  N=$(( $(wc -l < "$STUB_LOG") ))
  echo 'BUILDING noise'
  if [[ "${STUB_MODE:-}" == nocap ]]; then
    printf '{"objectChanges":[{"type":"created","objectType":"0x2::display_registry::Display<%s>","objectId":"0xd%d"}]}\n' "$T" "$N"
  else
    printf '{"objectChanges":[{"type":"created","objectType":"0x2::display_registry::Display<%s>","objectId":"0xd%d"},{"type":"created","objectType":"0x2::display_registry::DisplayCap<%s>","objectId":"0xc%d"}]}\n' "$T" "$N" "$T" "$N"
  fi
  exit 0
fi
exit 99
STUB
chmod +x "$D/bin/sui"
export PATH="$D/bin:$PATH" STUB_ME="$ME" STUB_LOG="$WORK/ptb.log"
# fresh_env: a clean .env.<network> from the publish and an empty PTB log.
fresh_env() { printf 'ACCESS_GATE_PACKAGE_ID=%s\nACCESS_GATE_PUBLISHER_ID=%s\n' "$PKG" "$PUBL" > "$D/.env.testnet"; : > "$STUB_LOG"; }
# run: the script on testnet; prints its exit status.
run() { bash "$D/scripts/create-displays.sh" testnet > "$WORK/out" 2>&1; echo $?; }

# expect <label> <want> <got>: pass when the two values are equal, else fail and show both.
expect() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }

# No network argument.
NOARG="$(bash "$D/scripts/create-displays.sh" > /dev/null 2>&1; echo $?)"
expect "no network argument is refused" 1 "$NOARG"
rm -f "$D/.env.testnet"
expect "a missing .env file is refused" 1 "$(run)"
fresh_env
expect "the happy path exits 0" 0 "$(run)"
expect "exactly one transaction per NFT type (two)" 2 "$(wc -l < "$STUB_LOG")"
for needle in "new_with_publisher<${PKG}::access_gate::AccessNFT>" "new_with_publisher<${PKG}::access_gate::SoulboundAccessNFT>" \
              "@0x000000000000000000000000000000000000000000000000000000000000000d" "@${PUBL}" '"{name}"' '"{description}"' '"{image_url}"' "display_registry::share" "transfer-objects [made.1] @${ME}"; do
  if grep -qF -- "$needle" "$STUB_LOG"; then ok "the PTB contains: $needle"; else bad "the PTB lacks: $needle"; fi
done
expect "three set calls per transaction (six in all)" 6 "$(grep -o 'display_registry::set<' "$STUB_LOG" | wc -l)"
for k in ACCESS_GATE_DISPLAY_ACCESS_NFT_ID ACCESS_GATE_DISPLAY_CAP_ACCESS_NFT_ID ACCESS_GATE_DISPLAY_SOULBOUND_NFT_ID ACCESS_GATE_DISPLAY_CAP_SOULBOUND_NFT_ID; do
  if grep -q "^$k=0x" "$D/.env.testnet"; then ok "$k recorded in .env"; else bad "$k not recorded"; fi
done
expect "deployments.json gained the four display ids and kept the others" true \
  "$(jq -r '.testnet.authorityObjects | has("displayCapAccessNft") and has("displayCapSoulboundNft") and has("displayAccessNft") and has("displaySoulboundNft") and has("upgradeCap") and has("publisher")' "$D/deployments.json")"
expect "a second run is refused (the registry allows one Display per type)" 1 "$(run)"
fresh_env
expect "a transaction that creates no cap is refused" 1 "$(STUB_MODE=nocap run)"
echo "create_displays_test.sh: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
