# CLAUDE.md — access_gate

Technical, deployment and integration guidance for the `access_gate` Move package. User overview is in
[README.md](README.md).

## What this is

A generic NFT access-gate primitive. One module, `access_gate::access_gate`. It is
deliberately **consumer-agnostic** — do not add Walrus/relay/website-specific logic here.
Consumers (a gateway, a frontend, a contract) compose on top.

## Object model

- **`Gate` (shared)** — the access class. Config: `price_mist`, `payment_recipient`,
  `default_uses` (0 ⇒ unlimited pass, N ⇒ single-use with N), `soulbound`,
  `auto_burn_at_zero`, `paused`, immutable `policy`, `locked_commission`, `free_fee_paid`.
  `admin_cap_id` records the authorised cap (auth is by
  `cap.gate_id == object::id(gate)`, checked in `assert_admin`).
- **`AccessNFT has key, store`** vs **`SoulboundAccessNFT has key`** — the presence/absence
  of `store` is the *entire* soulbound mechanism: without `store`, `public_transfer` cannot
  move it, so only this module's `consume`/`burn` can destroy it. Both wrap a shared
  **`AccessData`** (`gate_id`, `variant`, `minted_epoch`) so consume/view logic is written
  once (`consume_data`, `data_uses_remaining`).
- **`AccessVariant`** enum — `UnlimitedPass | SingleUse { uses_remaining }`.

## Invariants (do not break)

1. **Purchase is atomic and permissionless** — price routed to `payment_recipient`, NFT
   minted to sender, overpayment refunded, in one call. No operator co-sign.
2. **Single-use is spent on-chain by the owner.** `consume` requires the NFT by value,
   asserts a ≥ 8-byte `nonce`, `SingleUse` + `uses_remaining > 0`, decrements, and emits
   `AccessConsumedEvent { nonce, consumer }`. A verifier binds a grant to the consume transaction's
   **digest** (+ the exact event type, `consumer` = signer, `gate_id`) and redeems each digest once itself
   — never trust a bare
   address. Off-chain systems cannot decrement an NFT.
3. **`E_WRONG_GATE` guards cross-gate use** — `consume`/admin setters assert the NFT/cap
   belongs to the supplied gate.
4. **Exhaustion policy is the gate's choice** — `auto_burn_at_zero` true ⇒ `object::delete`
   at zero; false ⇒ return the zero-use NFT as a receipt. Never force-burn unconditionally.
5. **Emit before delete** — capture `object::id` before unpacking; `AccessBurnedEvent` is
   emitted with the id, then `id.delete()`.
6. **Commission arithmetic never overflows** — `commission_for` multiplies in u128 and rounds
   down; `commission_bps` ≤ 1000; the platform treasury is never `@0x0`.
7. **`GatePolicy` is immutable per gate** — set by `create_gate`/`create_free_gate`, no setter. A policy whose pause
   blocks decryption or access must set `freeze_requires_unpaused` (`E_POLICY_COMBINATION`). The pass kind is
   fixed too: no `soulbound` setter, and `set_default_uses` cannot cross zero (`E_USES_KIND_IMMUTABLE`).
   Mints use `effective_commission_terms` (freeze snapshot if locked, else live terms).
   `pause_blocks_access` is enforced here (`consume` aborts) and by gateways;
   `pause_blocks_decryption` only by dependants (`sealed_storage::nft_gate`).
8. **The platform is always paid** — commission = `max(bps share, min_commission)` capped at 10%;
   paid price ≥ `min_paid_price_mist`; price 0 only after the free-gate fee; airdrops pay the
   commission.
9. **Version gating** — `PlatformConfig.version` names the only package version allowed to act. Every
   function that changes shared state, mints or consumes takes `&PlatformConfig` and calls
   `check_version` (`E_WRONG_VERSION`); views and holder `burn`s do not. An upgrade bumps `VERSION`,
   then the `PlatformAdminCap` holder calls `migrate` (forward only, `E_NOT_UPGRADE`), which retires
   every older version at once. New gated functions must take `&PlatformConfig` and call
   `check_version` first.

## Error codes

`E_PAUSED=1`, `E_INSUFFICIENT_PAYMENT=2`, `E_NOT_SINGLE_USE=3`, `E_NO_USES_REMAINING=4`,
`E_WRONG_GATE=5`, `E_GATE_FROZEN=6`, `E_COMMISSION_TOO_HIGH=7`, `E_INVALID_NONCE=8`,
`E_ZERO_ADDRESS=9`, `E_FREEZE_WHILE_PAUSED=10`, `E_PRICE_TOO_LOW=11`, `E_FREE_FEE_UNPAID=12`,
`E_WRONG_VERSION=13`, `E_NOT_UPGRADE=14`, `E_POLICY_COMBINATION=15`, `E_USES_KIND_IMMUTABLE=16`, `E_FEE_TOO_HIGH=17`.
Tests reference these by literal in `#[expected_failure(abort_code = …)]` because
module-private constants are not cross-module referenceable in that attribute — keep the
literal and the constant in sync if you renumber.

## Package, deploy and verify

- Package `access_gate`, module `access_gate::access_gate`, edition 2024, 0BSD.
- NFT type strings after publish: `<PACKAGE_ID>::access_gate::AccessNFT` and
  `<PACKAGE_ID>::access_gate::SoulboundAccessNFT`. A verifier filters owned objects by the type matching
  the gate's `soulbound` flag.
- Deploy: `sui move test --build-env testnet`, then `./scripts/publish.sh <localnet|testnet|mainnet> [--create-gate]`.
  It writes `.env.<network>` with `ACCESS_GATE_PACKAGE_ID`, `ACCESS_GATE_UPGRADE_CAP_ID`, `ACCESS_NFT_TYPE`,
  `SOULBOUND_NFT_TYPE` and (with `--create-gate`) `ACCESS_GATE_GATE_ID` / `ACCESS_GATE_ADMIN_CAP_ID`; consumers read
  these. Only public ids and addresses go into it; no secrets in scripts.
- **Per-network isolation:** publish and create a distinct gate per network. The NFT type embeds the package id, so a
  testnet NFT can never satisfy a mainnet gate check; never share a gate id or NFT type across networks.
- **UpgradeCap:** custody follows [CUSTODY.md](CUSTODY.md): transfer to the multisig
  (`transfer-platform-authority.sh --include-upgrade-cap`), verify, then burn on the planned date (`make-immutable.sh`).
  An upgrade in the window bumps `VERSION` and calls `migrate`.
- Verify: `sui client object <GATE_ID> --json | jq '.data.content.fields'` (price, paused, flags) and
  `sui client object <PACKAGE_ID> --json | jq -r '.data.owner'` (`Immutable` once frozen).

## Testing

`sui move test --build-env testnet` — 97 tests (`tests/access_gate_tests.move`): `init` defaults,
gate creation, purchase (exact/overpay/free/underpay/paused, commission split, u64::MAX price at
the 10% cap, dust rounding), single-use decrement + receipt vs auto-burn, every abort code on both
the transferable and soulbound paths, foreign-cap and frozen-gate guards, platform setters, voluntary
burns, gate policies, the commission floor/cap, minimum price, free-gate fee paths, airdrop
commission, and version gating (every gated function aborts with `E_WRONG_VERSION` against another
version; `migrate` moves forward only). Every abort code has an `expected_failure` test — keep it that way for new
entries/branches.

## Commands

```bash
sui move build --build-env testnet --lint --warnings-are-errors   # what CI builds
sui move test --build-env testnet --coverage && sui move coverage summary   # 97 tests; every module must report 100 %
bash tests/scripts/make_immutable_test.sh && bash tests/scripts/publish_guard_test.sh && bash tests/scripts/transfer_test.sh   # the script tests
```

Release: bump `package.json`, push, tag `v<version>`; `npm-publish.yml` re-runs the Move CI on the tagged commit and publishes `Published.toml`, `deployments.json`, the sources and the docs with npm trusted publishing.
Commit messages: one short line, no body, no trailer.

## Gotchas

- **The two version numbers differ.** `package.json` (the npm release, currently 0.0.13) and `Move.toml` (`version = "0.0.9"`, the Move package) are separate; only the on-chain `VERSION` constant in the module gates anything.
- **The testnet package was upgraded in place** (version 2, 2026-10-24): types and events keep the original id `0xd7ddaa94…`, calls go to the latest `published-at` in `Published.toml`. A fresh publish (`--replace-published`) changes every id.
- **Comments are free; code is not.** A documentation pass must leave the compiled bytecode identical: `sui move build` and compare `build/access_gate/bytecode_modules/*.mv` before and after.
- **`build/`, `traces/`, `Pub.*.toml` and `Published.toml.*.bak` are local files** (ignored); `Published.toml` itself is committed and written by Sui.
- **The scripts never switch the active Sui env.** They refuse unless it already is the target network, and mainnet needs `MAINNET_CONFIRM=1` and `EXPECTED_SIGNER`.
- **There is no `mw-audit-gate`**: the package has no npm dependencies; CI is the Move CI.

## Documentation rules (workspace documentation standard, D144)

Every module, struct, function, constant and error code has a `///` doc comment, and line comments say why. `node scripts/check-docs.mjs --report access-gate-sui` (in the workspace repository) is the gate. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Related

- The audit: [`docs/audit/access-gate-sui-audit.md`](docs/audit/access-gate-sui-audit.md); custody lifecycle: [`CUSTODY.md`](CUSTODY.md); how to propose a change: [`CONTRIBUTING.md`](CONTRIBUTING.md).
- Consumers: `access-gate-client` (generates its `deployments` from `Published.toml` and `deployments.json`), `sealed-storage-sui` (a git dependency pinned to a commit), the access-gate gateways (they mirror the ABI), and the `docs-site` and `dev-site` (which read `docs/onchain/`).

## Working rules

- Keep it dependency-free (only Sui framework). Generality is the point.
- New config → add a field to `Gate` + an `AdminCap`-gated setter + a `GateCreatedEvent`
  field + a view + tests.
- Generate tests with every behaviour change.
- If you touch the ABI (entry signatures, event fields, abort codes), update the TS client
  (`@meddleware/access-gate-client`: builders, BCS event layouts, `ACCESS_GATE_ABORTS`) and both
  access-gate gateways — they mirror this.

---

## Deferred documentation — NOT for the `docs.` website (planned here per Part 0.4)

> Captured for the future **`meddleware.dev`** subdomain and white-label offering; excluded
> from the user-facing `docs.` site (which explains gates for operators and buyers in plain terms).

### `dev.` — developer/integrator reference (to write later)

- **Curated contract reference** (Move has no clean autodoc — author from source): entry-function
  signatures (`create_gate`, `purchase`, `consume`, `airdrop`, `burn`, admin setters), object shapes
  (`Gate`, `AccessNFT`/`SoulboundAccessNFT`, `AdminCap`, `AccessData`/`AccessVariant`), event schemas
  (`GateCreated`/`AccessMinted`/`AccessConsumed`{`nonce`}/`AccessBurned`), and the error-code table.
  These same tables feed the docs-site Access Gate *reference* page and the `dev.` deep-dive.
- **Composition guide:** how a gateway/frontend/contract composes on the consumer-agnostic primitive;
  the digest-first binding that verifiers must use (the `nonce` is optional) (never trust a bare address).

### White-label (to write later)

- Operators deploying their **own gate set** under the shared platform (commission enforced by
  `PlatformConfig`); which knobs are gate-owner-controlled (`price_mist`, `default_uses` count, `auto_burn_at_zero`, `paused`, display fields; `soulbound` is fixed at creation) vs platform-only (`set_platform_treasury`, `set_commission_bps`).
