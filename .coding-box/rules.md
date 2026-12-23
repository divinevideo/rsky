# Coding-Box Rules for divinevideo/rsky

## Repository Layout & Deployment Boundary

`rsky` is a Rust workspace (`Cargo.toml`, 21 workspace crates) plus a standalone `rsky-pdsadmin/` crate (`rsky-pdsadmin/Cargo.toml`).

- **Production GKE workload:** Only `rsky-pds` (built via `.github/workflows/pds-image.yml` and `rsky-pds/Dockerfile`) is deployed in Divine production GKE. Other workspace crates (`rsky-relay`, `rsky-wintermute`, `rsky-feedgen`, `rsky-labeler`, `rsky-satnav`, etc.) are upstream crates not currently deployed in Divine GKE.
- Auxiliary non-Rust manifests (`rsky-relay/pyproject.toml`, `rsky-satnav/package.json`) are outside the Rust Coding-Box setup and checks.

## Toolchain and Offline Environment

- Rust toolchain is pinned to `1.86` via `rust-toolchain`.
- Phase-1 baseline seeding installs Rust `1.86` (`rustfmt`, `clippy`) and runs `cargo fetch --locked` for both the root workspace (`Cargo.lock`) and standalone `rsky-pdsadmin/Cargo.toml` (`rsky-pdsadmin/Cargo.lock`).
- Phase-2 coder turns and checks run offline (`CARGO_NET_OFFLINE=true`) against a read-only checkout under the unprivileged `checker` user.
- Pass `--offline` to `cargo check`, `cargo build`, `cargo clippy`, and `cargo test` (`cargo fmt` does not accept `--offline`).

## Verification and CI-Only Gates

Declared offline checks run in order:
1. `check-workspace`: `cargo check --workspace --offline` verifies all 21 workspace crates compile cleanly.
2. `check-pdsadmin`: `cargo check --offline --manifest-path rsky-pdsadmin/Cargo.toml` verifies the standalone admin crate compiles cleanly.
3. `test-pds`: `cargo test -p rsky-pds --offline --lib -- --skip lifecycle::tests::opens_a_bare_file_name` verifies 640 unit tests for the deployed `rsky-pds` service (`opens_a_bare_file_name` is skipped because it creates a SQLite file in the read-only checkout working directory).

CI-only gates not executed in the offline container:
- `.github/workflows/rust.yml` builds release binaries per changed workspace member, loads `rsky-wintermute/tests/schema/appview.sql` and `rsky-feedgen/migrations/2024-11-16-235919_020/up.sql` into Postgres for DB-backed integration tests, and passes `TEST_REDIS_URL` for `rsky-pds` Redis tests.
- `.github/workflows/pds-image.yml` builds and smoke-checks the `rsky-pds` container image.
- `.github/workflows/semantic_pr.yml` enforces Conventional Commit PR titles.

## Protected Files and Security Boundaries

- Never edit protected test, migration, or manifest files (`Cargo.toml`, `Cargo.lock`, `rust-toolchain`, `rsky-pdsadmin/Cargo.toml`, `rsky-pdsadmin/Cargo.lock`, `rsky-wintermute/tests/**`, `rsky-feedgen/migrations/**`) to weaken or silence a check; explain any necessary dependency or schema edit in the PR summary.
- Never log or expose PDS signing keys, DPoP secrets, PLC rotation keys, or admin passwords (`PDS_JWT_KEY_K256_PRIVATE_KEY_HEX`, `PDS_REPO_SIGNING_KEY_K256_PRIVATE_KEY_HEX`, `PDS_PLC_ROTATION_KEY_K256_PRIVATE_KEY_HEX`, `PDS_DPOP_SECRET`, `PDS_ADMIN_PASS`).
