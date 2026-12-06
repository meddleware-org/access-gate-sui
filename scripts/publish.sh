#!/usr/bin/env bash
# =============================================================================
# access_gate — publish + (optional) gate bootstrap
# =============================================================================
# Publishes the generic access-gate Move package and, optionally, creates a first
# Gate in the same run. All IDs are written to `.env.<network>` for downstream use
# (gateway config, frontend config).
#
# Usage:
#   ./scripts/publish.sh localnet [--create-gate] [--make-immutable]
#   ./scripts/publish.sh testnet  [--create-gate] [--make-immutable]
#   ./scripts/publish.sh mainnet  [--create-gate] [--make-immutable]
#
# Flags (order-independent after the network argument):
#   --create-gate      After publishing, call access_gate::create_gate with the defaults below.
#   --replace-published  Fresh republish over an existing Published.toml entry for <network> (the old
#                      entry is backed up and removed; every ID changes).
#   --make-immutable   After publishing (and gate creation, if requested), burn the UpgradeCap
#                      permanently via 0x2::package::make_immutable. IRREVERSIBLE. Prompts for
#                      a "BURN <id prefix>" confirmation. Only for packages that are never meant
#                      to be upgraded (e.g. a throwaway test publish): a full release keeps the cap
#                      and follows CUSTODY.md (transfer, verify, then scripts/make-immutable.sh).
#                      Skipped on localnet (rehearse there with scripts/make-immutable.sh).
#
# Env for --create-gate (all optional; sensible defaults shown):
#   GATE_PRICE_MIST        default 0        (free: pays the PlatformConfig free-gate fee from gas;
#                                            a paid price must be >= the platform minimum)
#   GATE_PAYMENT_RECIPIENT default = active address (mainnet: REQUIRED, and never the deploy key)
#   GATE_DEFAULT_USES      default 0        (0 = unlimited pass; N = single-use)
#   GATE_SOULBOUND         default true
#   GATE_AUTO_BURN         default false
#   GATE_NFT_NAME          default "Access Pass"
#   GATE_NFT_IMAGE_URL     default ""       (set after uploading artwork to Walrus)
#   GATE_NFT_DESCRIPTION   default ""
#   GATE_FREEZE_REQUIRES_UNPAUSED / GATE_LOCK_COMMISSION_ON_FREEZE /
#   GATE_PAUSE_BLOCKS_DECRYPTION / GATE_PAUSE_BLOCKS_ACCESS
#                          default false    (immutable GatePolicy flags; mainnet requires GATE_PAUSE_BLOCKS_ACCESS to be set
#                                            explicitly: the relay gate is created with true)
#   GAS_BUDGET             default 3000000000 (a ceiling, not the cost: the publish used about 1 SUI of storage on Sui 1.85 and 0.2 and 1 SUI both ran out)
#
# Safety (preflight, before anything is signed):
#   - the ACTIVE `sui client` env must already be <network> (the script never switches it —
#     run `sui client switch --env <network>` yourself);
#   - testnet/mainnet: the chain identifier must match the network;
#   - the `sui` CLI major.minor must match Published.toml `toolchain-version` (patch drift warns;
#     ALLOW_TOOLCHAIN_CHANGE=1 permits a deliberate move to a new toolchain, which the fresh
#     publish then records);
#   - EXPECTED_SIGNER (0x… address), when set, must equal the active address; mainnet requires it,
#     so a wrong active key cannot publish and become the UpgradeCap owner;
#   - the active address must hold at least GAS_BUDGET MIST (a gas coin or the address balance);
#   - mainnet additionally requires MAINNET_CONFIRM=1.
# An existing .env.<network> is kept as .env.<network>.<timestamp>.bak, never overwritten.
# -----------------------------------------------------------------------------
set -euo pipefail

# log <message...>: a UTC-timestamped line on stderr, so stdout stays free for machine-readable output.
log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*" >&2; }
# Name the failing line; with `set -e` any unchecked failure ends the run here.
trap 'log "ERROR: publish.sh failed at line $LINENO (exit $?)."' ERR

# The package root (the parent of scripts/), whatever directory the script is run from.
PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Require explicit network argument.
if [ -z "${1:-}" ]; then
    log "ERROR: network argument required."
    log "Usage: ./scripts/publish.sh <localnet|testnet|mainnet> [--create-gate] [--make-immutable] [--replace-published]"
    exit 1
fi
NETWORK="$1"
case "$NETWORK" in
    localnet|testnet|mainnet) ;;
    *) log "ERROR: unknown network '${NETWORK}' (expected localnet|testnet|mainnet)."; exit 1 ;;
esac
# Flags default to empty (off); an unknown flag is an error below, never ignored.
CREATE_GATE=""
MAKE_IMMUTABLE=""
REPLACE_PUBLISHED=""
for _arg in "${@:2}"; do
    case "$_arg" in
        --create-gate)    CREATE_GATE="--create-gate" ;;
        --make-immutable) MAKE_IMMUTABLE="--make-immutable" ;;
        --replace-published) REPLACE_PUBLISHED="1" ;;
        *) log "ERROR: unknown flag '${_arg}' (a typo must not silently skip --make-immutable)."; exit 1 ;;
    esac
done
unset _arg
# Gas budget in MIST (0.2 SUI by default) and the git-ignored record of this run's ids.
GAS_BUDGET="${GAS_BUDGET:-3000000000}"
ENV_FILE="$PKG_DIR/.env.${NETWORK}"

command -v jq >/dev/null || { log "ERROR: jq is required"; exit 1; }

# ── Preflight (hard failures; nothing is signed before these pass) ────────────────────────────
# Chain identifiers of the public networks (`sui client chain-identifier`, hex form).
expected_chain_id() { case "$1" in testnet) echo 4c78adac ;; mainnet) echo 35834a8a ;; *) echo "" ;; esac; }
# Published.toml `toolchain-version` for a network (falls back to the testnet record).
toolchain_version() {
    local v
    v=$(awk -v s="[published.$1]" '$0==s{f=1;next} /^\[/{f=0} f && /^toolchain-version/{gsub(/.*= *"|".*/,"");print;exit}' "$PKG_DIR/Published.toml" 2>/dev/null)
    [ -n "$v" ] || v=$(awk '$0=="[published.testnet]"{f=1;next} /^\[/{f=0} f && /^toolchain-version/{gsub(/.*= *"|".*/,"");print;exit}' "$PKG_DIR/Published.toml" 2>/dev/null)
    echo "$v"
}

ACTIVE_ENV=$(sui client active-env 2>/dev/null || true)
[ "$ACTIVE_ENV" = "$NETWORK" ] || {
    log "ERROR: the active Sui env is '${ACTIVE_ENV:-<none>}', not '${NETWORK}'. This script never switches it."
    log "       Run: sui client switch --env ${NETWORK}   (add it first with: sui client new-env --alias ${NETWORK} --rpc <rpc-url>)"
    exit 1
}
WANT_CHAIN=$(expected_chain_id "$NETWORK")
if [ -n "$WANT_CHAIN" ]; then
    # Note: `sui client chain-identifier` caches the id in client.yaml (harmless).
    CHAIN=$(sui client chain-identifier 2>/dev/null | awk '/^Hex:/{print $2; exit} !/:/{print $1; exit}')
    [ "$CHAIN" = "$WANT_CHAIN" ] || { log "ERROR: chain identifier is '${CHAIN:-<unreachable>}', expected ${WANT_CHAIN} for ${NETWORK}."; exit 1; }
fi
WANT_TOOL=$(toolchain_version "$NETWORK")
CLI_VER=$(sui --version | awk '{print $2}' | cut -d- -f1)
if [ -n "$WANT_TOOL" ]; then
    if [ "${CLI_VER%.*}" != "${WANT_TOOL%.*}" ] && [ "${ALLOW_TOOLCHAIN_CHANGE:-}" = "1" ]; then
        log "WARNING: publishing with sui CLI ${CLI_VER} instead of the recorded ${WANT_TOOL} (ALLOW_TOOLCHAIN_CHANGE=1)."
        log "         This is a fresh publish: Published.toml records the new toolchain-version."
    elif [ "${CLI_VER%.*}" != "${WANT_TOOL%.*}" ]; then
        log "ERROR: sui CLI ${CLI_VER} does not match Published.toml toolchain-version ${WANT_TOOL} (major.minor)."
        log "       Install it with: suiup install sui@testnet-v${WANT_TOOL} && suiup switch sui@testnet-v${WANT_TOOL}"
        log "       or, for a deliberate move to a new toolchain, re-run with ALLOW_TOOLCHAIN_CHANGE=1."
        exit 1
    elif [ "$CLI_VER" != "$WANT_TOOL" ]; then
        log "WARNING: sui CLI ${CLI_VER} differs from toolchain-version ${WANT_TOOL} at patch level."
    fi
fi
if [ "$NETWORK" = "mainnet" ] && [ "${MAINNET_CONFIRM:-}" != "1" ]; then
    log "SKIPPED: mainnet publishes real assets; re-run with MAINNET_CONFIRM=1 to proceed."
    exit 78
fi
SIGNER="$(sui client active-address)"
# norm_addr <0x...>: the address lower-cased and zero-padded to 64 hex digits, so two spellings of one address compare equal.
norm_addr() { local h="${1#0x}"; printf '0x%064s' "${h,,}" | tr ' ' 0; }
if [ -n "${EXPECTED_SIGNER:-}" ]; then
    [[ "$EXPECTED_SIGNER" =~ ^0x[0-9a-fA-F]{1,64}$ ]] || { log "ERROR: EXPECTED_SIGNER must be a 0x-prefixed address."; exit 1; }
    [ "$(norm_addr "$EXPECTED_SIGNER")" = "$(norm_addr "$SIGNER")" ] \
        || { log "ERROR: the active address ${SIGNER} is not EXPECTED_SIGNER ${EXPECTED_SIGNER}."; exit 1; }
elif [ "$NETWORK" = "mainnet" ]; then
    log "ERROR: mainnet requires EXPECTED_SIGNER (the address that must hold the deploy key)."; exit 1
fi
# The first mainnet gate is the relay gate (audit F45, decided 2026-10-22): nothing about it may be defaulted. The recipient receives
# every operator share, so it must be named (the entity multisig, never the deploy key), and whether a pause blocks access must be said.
if [ "$NETWORK" = "mainnet" ] && [ -n "$CREATE_GATE" ]; then
    [ -n "${GATE_PAYMENT_RECIPIENT:-}" ] \
        || { log "ERROR: mainnet --create-gate requires GATE_PAYMENT_RECIPIENT (the entity multisig); it never defaults to the deploy key."; exit 1; }
    [[ "$GATE_PAYMENT_RECIPIENT" =~ ^0x[0-9a-fA-F]{1,64}$ ]] \
        || { log "ERROR: GATE_PAYMENT_RECIPIENT must be a 0x-prefixed address."; exit 1; }
    [ "$(norm_addr "$GATE_PAYMENT_RECIPIENT")" != "$(norm_addr "$SIGNER")" ] \
        || { log "ERROR: GATE_PAYMENT_RECIPIENT is the deploy key; the operator share must go to the entity multisig."; exit 1; }
    [ "$(norm_addr "$GATE_PAYMENT_RECIPIENT")" != "$(norm_addr 0x0)" ] \
        || { log "ERROR: GATE_PAYMENT_RECIPIENT must not be 0x0."; exit 1; }
    case "${GATE_PAUSE_BLOCKS_ACCESS:-}" in
        true|false) ;;
        *) log "ERROR: mainnet --create-gate requires GATE_PAUSE_BLOCKS_ACCESS=true|false explicitly (the relay gate is created with true, audit F45)."; exit 1 ;;
    esac
fi
# Enough gas for the budget, before anything is signed.
BALANCE=$(sui client gas --json 2>/dev/null | jq -r '([.gasCoins[]?.mistBalance] | add // 0) + (.addressMistBalance // 0)')
[[ "$BALANCE" =~ ^[0-9]+$ ]] || { log "ERROR: could not read the gas balance of ${SIGNER}."; exit 1; }
[ "$BALANCE" -ge "$GAS_BUDGET" ] || { log "ERROR: ${SIGNER} holds ${BALANCE} MIST, less than GAS_BUDGET=${GAS_BUDGET}."; exit 1; }
log "Preflight OK: env=${NETWORK} chain=${CHAIN:-n/a} cli=${CLI_VER} signer=${SIGNER} balance=${BALANCE} MIST"

# Print active RPC endpoint for confirmation.
ACTIVE_RPC=$(sui client envs --json 2>/dev/null \
    | jq -r ".[0][] | select(.alias==\"${NETWORK}\") | .rpc" 2>/dev/null || echo "unknown")
log "RPC endpoint: ${ACTIVE_RPC}"

# A network with a Published.toml entry is already published; `sui client publish` refuses until the
# entry is removed. --replace-published makes a deliberate fresh republish: the old entry is kept in a
# gitignored Published.toml.<timestamp>.bak and removed (git history also keeps it).
if [ "$NETWORK" != "localnet" ] && grep -qx "\[published.${NETWORK}\]" "$PKG_DIR/Published.toml" 2>/dev/null; then
    if [ "$REPLACE_PUBLISHED" != "1" ]; then
        log "ERROR: Published.toml already records a ${NETWORK} publication. Upgrade it, or re-run with"
        log "       --replace-published for a deliberate fresh publish (new package and object IDs)."
        exit 1
    fi
    cp "$PKG_DIR/Published.toml" "$PKG_DIR/Published.toml.$(date -u +%Y%m%dT%H%M%SZ).bak"
    awk -v s="[published.${NETWORK}]" '$0==s{skip=1;next} /^\[/{skip=0} !skip' "$PKG_DIR/Published.toml" > "$PKG_DIR/Published.toml.tmp"
    mv "$PKG_DIR/Published.toml.tmp" "$PKG_DIR/Published.toml"
    log "Removed the previous ${NETWORK} entry from Published.toml (backup kept)."
fi
log "Publishing access_gate to ${NETWORK} ..."

# Use test-publish for localnet (Move.toml doesn't define localnet env).
if [ "$NETWORK" = "localnet" ]; then
    # Use a timestamped pubfile for localnet to avoid chain-id conflicts after localnet restarts
    PUBFILE="/tmp/pub-localnet-$RANDOM.toml"
    PUBLISH_JSON=$(sui client test-publish "$PKG_DIR" --json --build-env localnet --pubfile-path "$PUBFILE" --gas-budget "$GAS_BUDGET" 2>&1) || {
        log "ERROR: test-publish failed"
        log "$PUBLISH_JSON"
        exit 1
    }
else
    PUBLISH_JSON=$(sui client publish "$PKG_DIR" --json --gas-budget "$GAS_BUDGET" 2>&1) || {
        log "ERROR: publish failed"
        log "$PUBLISH_JSON"
        exit 1
    }
fi

# Extract JSON from output (skip build logs like "INCLUDING DEPENDENCY" etc)
# Find the line that starts with '{' and take everything from there
PUBLISH_JSON_CLEAN=$(echo "$PUBLISH_JSON" | awk '/^{/,0')

# Both `publish` and `test-publish` return typed `objectChanges`. Extract every authority object
# by its EXACT type (no positional heuristics) so downstream custody tooling moves the right IDs.
echo "$PUBLISH_JSON_CLEAN" | jq -e '.objectChanges' > /dev/null 2>&1 \
    || { log "ERROR: publish output has no objectChanges; refusing to guess object IDs."; exit 1; }
PACKAGE_ID=$(echo "$PUBLISH_JSON_CLEAN" | jq -r '.objectChanges[] | select(.type=="published") | .packageId')
if [ -z "$PACKAGE_ID" ] || [ "$PACKAGE_ID" = "null" ]; then log "ERROR: could not parse packageId"; exit 1; fi

# created_id <exact objectType> — the single created object of that type (empty if none).
created_id() {
    echo "$PUBLISH_JSON_CLEAN" | jq -r --arg t "$1" \
        '[.objectChanges[] | select(.type=="created" and .objectType==$t) | .objectId] | if length==1 then .[0] else "" end'
}
UPGRADE_CAP_ID=$(created_id "0x2::package::UpgradeCap")
PUBLISHER_ID=$(created_id "0x2::package::Publisher")
PLATFORM_ADMIN_CAP_ID=$(created_id "${PACKAGE_ID}::access_gate::PlatformAdminCap")
PLATFORM_CONFIG_ID=$(created_id "${PACKAGE_ID}::access_gate::PlatformConfig")
# No Display is created by the publish: Sui 1.85 retired Display V1 and V2 needs the registry, so scripts/create-displays.sh makes both right after (below).
for _v in UPGRADE_CAP_ID PUBLISHER_ID PLATFORM_ADMIN_CAP_ID PLATFORM_CONFIG_ID; do
    [ -n "${!_v}" ] || { log "ERROR: could not find exactly one created object for ${_v}"; exit 1; }
done
unset _v

ACCESS_NFT_TYPE="${PACKAGE_ID}::access_gate::AccessNFT"
SOULBOUND_NFT_TYPE="${PACKAGE_ID}::access_gate::SoulboundAccessNFT"

# Never overwrite a previous deployment record.
if [ -f "$ENV_FILE" ]; then
    BACKUP="${ENV_FILE}.$(date -u +%Y%m%dT%H%M%SZ).bak"
    mv "$ENV_FILE" "$BACKUP"
    log "Kept the previous record as $BACKUP"
fi
{
  echo "ACCESS_GATE_PACKAGE_ID=$PACKAGE_ID"
  echo "ACCESS_GATE_UPGRADE_CAP_ID=$UPGRADE_CAP_ID"
  echo "ACCESS_GATE_PUBLISHER_ID=$PUBLISHER_ID"
  echo "ACCESS_GATE_PLATFORM_ADMIN_CAP_ID=$PLATFORM_ADMIN_CAP_ID"
  echo "ACCESS_GATE_PLATFORM_CONFIG_ID=$PLATFORM_CONFIG_ID"
  echo "ACCESS_NFT_TYPE=$ACCESS_NFT_TYPE"
  echo "SOULBOUND_NFT_TYPE=$SOULBOUND_NFT_TYPE"
} > "$ENV_FILE"
log "Published. packageId=$PACKAGE_ID"
log "Wrote $ENV_FILE"
# Committed record of the shared objects consumers need (Published.toml holds the package IDs);
# @meddleware/access-gate-client generates its `deployments` export from both files.
if [ "$NETWORK" != "localnet" ]; then
    DEPLOYMENTS="$PKG_DIR/deployments.json"
    [ -f "$DEPLOYMENTS" ] || echo '{}' > "$DEPLOYMENTS"
    # A fresh publish resets the custody record (CUSTODY.md): the deploy key holds the new UpgradeCap
    # and no burn is planned yet. A multisig chosen earlier is kept as the intended recipient.
    # The authority object ids are public; recording them here (not only in the git-ignored .env) means a lost
    # workstation does not turn the custody handoff into object discovery by type.
    jq --arg n "$NETWORK" --arg id "$PLATFORM_CONFIG_ID" --arg owner "$(sui client active-address)" \
        --arg pac "$PLATFORM_ADMIN_CAP_ID" --arg pub "$PUBLISHER_ID" --arg uc "$UPGRADE_CAP_ID" \
        '.[$n].platformConfigId = $id
         | .[$n].authorityObjects = { platformAdminCap: $pac, publisher: $pub, upgradeCap: $uc }
         | .[$n].custody = { multisigAddress: (.[$n].custody.multisigAddress // null),
                             upgradeCapOwner: $owner, plannedBurnDate: null, burnedAt: null }' \
        "$DEPLOYMENTS" > "$DEPLOYMENTS.tmp"
    mv "$DEPLOYMENTS.tmp" "$DEPLOYMENTS"
    log "Recorded platformConfigId and custody in $DEPLOYMENTS — commit it with Published.toml."
fi
# The two Display V2 objects (and their DisplayCaps) are made in their own transaction; if it fails, the publish above stands: re-run
# scripts/create-displays.sh $NETWORK (it refuses to run twice).
bash "$PKG_DIR/scripts/create-displays.sh" "$NETWORK" || { log "ERROR: the package is published but its Display objects are not; run: bash scripts/create-displays.sh $NETWORK"; exit 1; }
log "Recovery: every ID above is in $ENV_FILE; if a later step fails, re-run only that step (e.g. the gate"
log "          PTB below) against ACCESS_GATE_PACKAGE_ID / ACCESS_GATE_PLATFORM_CONFIG_ID — never re-publish."

if [ "$CREATE_GATE" == "--create-gate" ]; then
  PRICE="${GATE_PRICE_MIST:-0}"
  RECIPIENT="${GATE_PAYMENT_RECIPIENT:-$(sui client active-address)}"
  USES="${GATE_DEFAULT_USES:-0}"
  SOULBOUND="${GATE_SOULBOUND:-true}"
  AUTO_BURN="${GATE_AUTO_BURN:-false}"
  NFT_NAME="${GATE_NFT_NAME:-Access Pass}"
  NFT_IMAGE_URL="${GATE_NFT_IMAGE_URL:-}"
  NFT_DESCRIPTION="${GATE_NFT_DESCRIPTION:-}"

  POLICY_ARGS=("${GATE_FREEZE_REQUIRES_UNPAUSED:-false}" "${GATE_LOCK_COMMISSION_ON_FREEZE:-false}" \
               "${GATE_PAUSE_BLOCKS_DECRYPTION:-false}" "${GATE_PAUSE_BLOCKS_ACCESS:-false}")
  # PTB string literals must be quoted inside the argument.
  q() { printf '"%s"' "$1"; }

  log "Creating gate (price=$PRICE recipient=$RECIPIENT uses=$USES soulbound=$SOULBOUND auto_burn=$AUTO_BURN policy=${POLICY_ARGS[*]} name='$NFT_NAME') ..."
  if [ "$PRICE" = "0" ]; then
    FEE=$(sui client object "$PLATFORM_CONFIG_ID" --json | jq -r '.content.free_gate_fee_mist // .content.fields.free_gate_fee_mist')
    [[ "$FEE" =~ ^[0-9]+$ ]] || { log "ERROR: could not read free_gate_fee_mist from $PLATFORM_CONFIG_ID"; exit 1; }
    log "Free gate: paying the free-gate fee of $FEE MIST."
    GATE_JSON=$(sui client ptb --gas-budget "$GAS_BUDGET" \
      --split-coins gas "[$FEE]" --assign fee \
      --move-call "${PACKAGE_ID}::access_gate::new_gate_policy" "${POLICY_ARGS[@]}" --assign policy \
      --move-call "${PACKAGE_ID}::access_gate::create_free_gate" "@$PLATFORM_CONFIG_ID" fee.0 "@$RECIPIENT" \
        "$USES" "$SOULBOUND" "$AUTO_BURN" "$(q "$NFT_NAME")" "$(q "$NFT_IMAGE_URL")" "$(q "$NFT_DESCRIPTION")" policy \
      --json)
  else
    GATE_JSON=$(sui client ptb --gas-budget "$GAS_BUDGET" \
      --move-call "${PACKAGE_ID}::access_gate::new_gate_policy" "${POLICY_ARGS[@]}" --assign policy \
      --move-call "${PACKAGE_ID}::access_gate::create_gate" "@$PLATFORM_CONFIG_ID" "$PRICE" "@$RECIPIENT" \
        "$USES" "$SOULBOUND" "$AUTO_BURN" "$(q "$NFT_NAME")" "$(q "$NFT_IMAGE_URL")" "$(q "$NFT_DESCRIPTION")" policy \
      --json)
  fi
  # Machine output: the single created object of each exact type (as for the publish above).
  # `--json` must come AFTER the other `ptb` options: placed right after `ptb` it is ignored and a
  # table is printed (CLI 1.80, verified on localnet 2026-09-30).
  gate_created_id() {
    echo "$GATE_JSON" | awk '/^{/,0' | jq -r --arg t "${PACKAGE_ID}::access_gate::$1" \
      '[.objectChanges[] | select(.type=="created" and .objectType==$t) | .objectId] | if length==1 then .[0] else "" end'
  }
  GATE_ID=$(gate_created_id Gate)
  ADMIN_CAP_ID=$(gate_created_id AdminCap)
  if [ -z "$GATE_ID" ] || [ -z "$ADMIN_CAP_ID" ]; then
    log "ERROR: gate transaction output had no Gate/AdminCap:"; log "$GATE_JSON"; exit 1
  fi

  {
    echo "ACCESS_GATE_GATE_ID=$GATE_ID"
    echo "ACCESS_GATE_ADMIN_CAP_ID=$ADMIN_CAP_ID"
  } >> "$ENV_FILE"
  log "Gate created. gateId=$GATE_ID adminCapId=$ADMIN_CAP_ID"
fi

if [ "$MAKE_IMMUTABLE" = "--make-immutable" ]; then
    if [ "$NETWORK" = "localnet" ]; then
        log "NOTE: --make-immutable is skipped on localnet; rehearse a burn with scripts/make-immutable.sh."
    else
        log "WARNING: About to burn UpgradeCap $UPGRADE_CAP_ID for package $PACKAGE_ID."
        log "         This is PERMANENTLY IRREVERSIBLE. The package can never be upgraded."
        # A separate, specific confirmation: the earlier steps' consent does not cover this one.
        read -r -p "         Type BURN ${UPGRADE_CAP_ID:0:10} to confirm: " CONFIRM
        [ "$CONFIRM" = "BURN ${UPGRADE_CAP_ID:0:10}" ] || { log "Aborted (UpgradeCap kept; burn later with 0x2::package::make_immutable)."; exit 1; }
        sui client call --json --gas-budget "$GAS_BUDGET" \
            --package 0x2 --module package --function make_immutable \
            --args "$UPGRADE_CAP_ID"
        # Verify the burn before recording it: the UpgradeCap must be gone (consumed), not just "the call returned".
        if sui client object "$UPGRADE_CAP_ID" --json >/dev/null 2>&1; then
            log "ERROR: UpgradeCap $UPGRADE_CAP_ID still exists after make_immutable; not recording a burn."; exit 1
        fi
        sed -i '/^ACCESS_GATE_UPGRADE_CAP_ID=/d' "$ENV_FILE"
        jq --arg n "$NETWORK" --arg d "$(date -u +%Y-%m-%d)" \
            '.[$n].custody.upgradeCapOwner = null | .[$n].custody.burnedAt = $d | .[$n].authorityObjects.upgradeCap = null' \
            "$DEPLOYMENTS" > "$DEPLOYMENTS.tmp"
        mv "$DEPLOYMENTS.tmp" "$DEPLOYMENTS"
        log "Package $PACKAGE_ID is now permanently immutable. UpgradeCap removed from $ENV_FILE; burn recorded in $DEPLOYMENTS."
    fi
fi

log "Done. Configure the gateway/frontend with:"
log "  nft_type = $ACCESS_NFT_TYPE (or $SOULBOUND_NFT_TYPE for soulbound gates)"
log "  gate_id  = (see $ENV_FILE)"
