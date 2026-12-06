#!/usr/bin/env bash
# Create the wallet Display objects of the two NFT types (Display V2, `0x2::display_registry`) right after `publish.sh` published the package.
#
#   bash scripts/create-displays.sh <localnet|testnet|mainnet>
#
# Why a separate transaction: Sui's framework aborts `0x2::display::new` since protocol 1.85 ("Display V1 can no longer be created"), and
# Display V2 is created against the system `DisplayRegistry` (object 0xd), which a package's `init` cannot take. The `Publisher` that `init`
# handed to the deploy key proves the package owns the types.
#
# What it does, per type (AccessNFT, SoulboundAccessNFT), in ONE transaction each: `display_registry::new_with_publisher` -> three `set`
# calls (name, description, image_url read the NFT's own fields) -> `share` the Display -> keep the `DisplayCap` with the sender (it moves
# to the multisig with the other authority objects: scripts/transfer-platform-authority.sh).
#
# Reads:   .env.<network> (ACCESS_GATE_PACKAGE_ID, ACCESS_GATE_PUBLISHER_ID) written by publish.sh. Active sui address must own the Publisher.
# Writes:  .env.<network> (ACCESS_GATE_DISPLAY_ACCESS_NFT_ID, ACCESS_GATE_DISPLAY_SOULBOUND_NFT_ID = the shared Display objects;
#          ACCESS_GATE_DISPLAY_CAP_ACCESS_NFT_ID, ACCESS_GATE_DISPLAY_CAP_SOULBOUND_NFT_ID = the caps) and, on a public network,
#          deployments.json authorityObjects (displayAccessNft, displaySoulboundNft, displayCapAccessNft, displayCapSoulboundNft).
# Refuses to run twice for one package (the registry allows one Display per type; a second attempt would abort and cost gas).
# Exit codes: 0 done; 1 any refusal or failure.
set -euo pipefail
# log <message...>: a timestamped line on stdout.
log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }
NETWORK="${1:-}"
case "$NETWORK" in localnet|testnet|mainnet) ;; *) echo "usage: $0 <localnet|testnet|mainnet>" >&2; exit 1 ;; esac
PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="$PKG_DIR/.env.${NETWORK}"
[ -f "$ENV_FILE" ] || { log "ERROR: $ENV_FILE not found: run publish.sh first."; exit 1; }
command -v jq >/dev/null || { log "ERROR: jq is required"; exit 1; }
# shellcheck source=/dev/null
source "$ENV_FILE"
PKG="${ACCESS_GATE_PACKAGE_ID:?ACCESS_GATE_PACKAGE_ID missing from $ENV_FILE}"
PUBLISHER="${ACCESS_GATE_PUBLISHER_ID:?ACCESS_GATE_PUBLISHER_ID missing from $ENV_FILE}"
[ -z "${ACCESS_GATE_DISPLAY_ACCESS_NFT_ID:-}" ] || { log "ERROR: $ENV_FILE already records a Display for this package; nothing to do."; exit 1; }
GAS_BUDGET="${GAS_BUDGET:-200000000}"
SENDER="$(sui client active-address)"
# The registry is a system shared object at a fixed address.
REGISTRY="0x000000000000000000000000000000000000000000000000000000000000000d"

# make_display <type name> <env prefix>: one transaction that creates, fills and shares the Display of <type name> and keeps its cap.
make_display() {
  local T="$1" PFX="$2" TYPE="${PKG}::access_gate::$1" OUT DISPLAY CAP
  log "Creating the Display of ${T} ..."
  OUT=$(sui client ptb \
      --move-call "0x2::display_registry::new_with_publisher<${TYPE}>" "@${REGISTRY}" "@${PUBLISHER}" \
      --assign made \
      --move-call "0x2::display_registry::set<${TYPE}>" made.0 made.1 '"name"' '"{name}"' \
      --move-call "0x2::display_registry::set<${TYPE}>" made.0 made.1 '"description"' '"{description}"' \
      --move-call "0x2::display_registry::set<${TYPE}>" made.0 made.1 '"image_url"' '"{image_url}"' \
      --move-call "0x2::display_registry::share<${TYPE}>" made.0 \
      --transfer-objects "[made.1]" "@${SENDER}" \
      --gas-budget "$GAS_BUDGET" --json 2>&1) || { log "ERROR: creating the Display of ${T} failed:"; echo "$OUT" >&2; exit 1; }
  OUT=$(echo "$OUT" | awk '/^{/,0')
  DISPLAY=$(echo "$OUT" | jq -r --arg t "0x2::display_registry::Display<${TYPE}>" '[.objectChanges[] | select(.type=="created" and .objectType==$t) | .objectId] | if length==1 then .[0] else "" end')
  CAP=$(echo "$OUT" | jq -r --arg t "0x2::display_registry::DisplayCap<${TYPE}>" '[.objectChanges[] | select(.type=="created" and .objectType==$t) | .objectId] | if length==1 then .[0] else "" end')
  [ -n "$DISPLAY" ] && [ -n "$CAP" ] || { log "ERROR: the transaction ran but created no single Display and DisplayCap of ${T}:"; echo "$OUT" | jq -c '.objectChanges' >&2; exit 1; }
  printf '%s=%s\n' "ACCESS_GATE_DISPLAY_${PFX}_ID" "$DISPLAY" >> "$ENV_FILE"
  printf '%s=%s\n' "ACCESS_GATE_DISPLAY_CAP_${PFX}_ID" "$CAP" >> "$ENV_FILE"
  log "Display of ${T}: ${DISPLAY} (cap ${CAP})"
  case "$T" in
    AccessNFT) D_ACCESS="$DISPLAY"; C_ACCESS="$CAP" ;;
    *) D_SOUL="$DISPLAY"; C_SOUL="$CAP" ;;
  esac
}
make_display AccessNFT ACCESS_NFT
make_display SoulboundAccessNFT SOULBOUND_NFT

# Record the ids where custody tooling reads them (public networks only; localnet has no committed record).
if [ "$NETWORK" != "localnet" ]; then
  DEPLOYMENTS="$PKG_DIR/deployments.json"
  jq --arg n "$NETWORK" --arg dA "$D_ACCESS" --arg dS "$D_SOUL" --arg cA "$C_ACCESS" --arg cS "$C_SOUL" \
     '.[$n].authorityObjects += { displayAccessNft: $dA, displaySoulboundNft: $dS, displayCapAccessNft: $cA, displayCapSoulboundNft: $cS }' \
     "$DEPLOYMENTS" > "$DEPLOYMENTS.tmp" && mv "$DEPLOYMENTS.tmp" "$DEPLOYMENTS"
  log "Recorded the Display objects in $DEPLOYMENTS: commit it with Published.toml."
fi
