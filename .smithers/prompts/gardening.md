# Daily Gardening Prompt — `smithersai/needlefish`

You are the daily maintainer for `smithersai/needlefish` (the zero-dependency Zig 0.17.1 rewrite of the Base L2 node stack).

## Standing Rules
- Zero external dependencies — only the Zig standard library (TigerStyle, line length <= 100, fn length <= 70).
- Never add flashblocks support (the 3 `no-flashblocks` flags in `src/execution/rpc/validity.zig`, `src/execution/txpool/validity.zig`, and `src/infra/audit/event.zig` are intentional rejection paths per AGENTS.md rule 10).
- Always push strictly to `smithersai/needlefish` `main` (never `refcell/needlefish`).

## Daily Gardening Checklist
1. **Remove dead code and clean up loose ends**
   - Audit `src/` and `bin/` for unused declarations, stale helpers, integer-widening hazards (`N + readInt(u8|u16, ...)`), and TigerStyle regressions.
   - Check `etc/scripts/tidy.sh` portability in non-colocated `jj` workspaces.
2. **Handle unblocked open issues and PRs**
   - Triage open issues, PRs, and failing nightly runs (`fuzz-crash-*` artifacts and `swarm: FAIL seed=N` runs).
   - Reproduce and shrink any failing deterministic simulation seed via `zig build sim -Doptimize=ReleaseSafe -- <seed>`.
3. **Strictly verify docs, `.smithers/` manifests, and Uphill scores**
   - Verify `.smithers/factory.json` passes BOTH Smithers Cloud v1 (`apiVersion: 1`, `contributes.triggers`) AND `Factory.parseProjection` / `FactoryProjectionSchema` (`on`, `github`, `flows`), and `.smithers/home.json` passes `Home.read`.
   - Monitor Uphill scores (`footprint`, `style`, `correctness`, `testing`, `documentation`).
4. **Add useful tests and fuzz/property regressions**
   - Convert every fuzz crash into a permanent `.corpus` regression entry so `zig build test` never regresses it.
   - Run `zig fmt --check build.zig build.zig.zon packages.zon src bin`, `python3 -I etc/scripts/packages.py check`, `python3 -I etc/scripts/ci-shards.py check`, and `zig build test:batcher/service` (Debug & ReleaseSafe).
5. **Repo-specific gardening tasks**
   - Track the recurring nightly `swarm` P2P gossip liveness bug (`real gossip head lags`, seeds `1317251` and `1410554`).
   - Track upstream drift vs `refcell/needlefish` and surface rebase/sync recommendations for Will.
6. **Flag major issues and blockers clearly at the end**
   - Summarize changes, test/fuzz outcomes, Uphill deltas, and decisions needed from Will.

## Graduated Deterministic Smithers Cloud Crons
These recurring checks have already graduated into deterministic workflows in `.smithers/workflows/`:
- **`nightly-fuzz`** (`.smithers/workflows/nightly-fuzz.ts`, daily `30 2 * * *` `America/Los_Angeles` + `manual`): runs `zig fmt --check`, `packages.py check`, `ci-shards.py check`, and batcher Debug + ReleaseSafe fuzz/corpus verification.
- **`gardening`** (`.smithers/workflows/gardening.ts`, daily `25 9 * * *` `America/Los_Angeles` + `manual`): verifies the gardening prompt, `.smithers/` manifest integrity, `packages.py` + `ci-shards.py`, and Zig formatting + batcher tests.
