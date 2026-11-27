# Changelog

All notable changes to `@meddleware/access-gate-sui` are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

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
