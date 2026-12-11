# Changelog

All notable changes to `@meddleware/access-gate-sui` are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.0.17] - 2026-12-10

- The testnet publication is replaced by a fresh publish of v0.0.16 (the per-pass auto-burn layout): package `0xde8318d6…2b93`, new `PlatformConfig`, Displays (V2) and the relay gate; `Published.toml` and `deployments.json` record it (FU-0244). The previous testnet package keeps running but is no longer the recorded one. No source change.

### Fixed

- Spelling (D117, FU-0064): The package `author` and the on-chain guides say `Meddleware` (they said `MeddleWare`).
- Documentation: `SECURITY.md` said the platform fee setters have no on-chain ceilings; since 0.0.15 they do (`E_FEE_TOO_HIGH`, 0.1 SUI and 10 SUI). The audit's F42 and OQ20 are marked resolved.

## [0.0.16] - 2026-12-06

### Fixed

- **`init` aborted on Sui 1.85 (the mainnet protocol): it no longer creates the V1 `Display` objects.** `0x2::display::new` aborts since 1.85 ("Display V1 can no longer be created"). New `scripts/create-displays.sh` creates Display V2 (`0x2::display_registry`) and the `DisplayCap`s right after the publish (`publish.sh` calls it); `transfer-platform-authority.sh` moves the caps. `deployments.json` `authorityObjects` now has `displayCapAccessNft`, `displayCapSoulboundNft` (the shared `displayAccessNft`, `displaySoulboundNft` ids stay). The default publish gas budget is 3 SUI (the publish costs about 1 SUI).

### Changed

- CI and the documentation move to Sui CLI 1.85.2 (`config/toolchain.env` in the workspace is the one source), and CI also builds against the mainnet framework (`--build-env mainnet`). Sui 1.85 added lints: `prefer_mut_tx_context` on `burn`, `burn_soulbound` and `make_gate_immutable` (kept as `&TxContext`, since `&mut` would change a public signature) and `self_transfer` on `share_new_gate` (the new gate's `AdminCap` goes to its creator by design), each suppressed with its reason. No behaviour change: 103 tests, coverage 100%.

## [0.0.15] - 2026-12-06

### Changed

- **Breaking (struct layout; only possible before the first mainnet publish, FU-0024):** `AccessData` gains `auto_burn_at_zero: bool`, copied from the gate at mint. `consume` and `consume_soulbound` use the NFT's own value, so `set_auto_burn_at_zero` affects only passes minted afterwards (audit F18 resolved, OQ9 decided). New readers `auto_burn_at_zero` and `auto_burn_at_zero_soulbound`.
- Hard ceilings (FU-0023, OQ20): `set_min_commission_mist` aborts above 0.1 SUI and `set_free_gate_fee_mist` above 10 SUI with the new `E_FEE_TOO_HIGH` (17).
- 103 tests, 100% module coverage.

## [0.0.14] - 2026-11-27

### Changed

- Documentation: every file is annotated line by line and has a header (every declaration of the module and its tests has a doc comment); `CONTRIBUTING.md` added; README Development section; CLAUDE.md Commands, Gotchas and Related.
- The on-chain API reference and `SECURITY.md` say that `E_ZERO_ADDRESS` (9) also refuses a zero payment recipient at `create_gate`, `create_free_gate` and `set_payment_recipient` (the code did since the 2026-10-24 upgrade), name `PlatformMigratedEvent`, and give the original id and `published-at` of the testnet package. The README test count is 97.
- No behaviour change: the compiled bytecode of the module is identical.

## [0.0.13] - 2026-11-12

transfer-platform-authority.sh re-derives the multisig address from MULTISIG_PKS, MULTISIG_WEIGHTS and MULTISIG_THRESHOLD and refuses on a mismatch; offline tests for the transfer script and multisig-address.sh.

## [0.0.12] - 2026-11-07

### Changed

- The on-chain guides say "the platform (MeddleWare)" instead of "platform operator" (user-facing documentation).
