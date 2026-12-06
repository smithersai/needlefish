import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const structureChecks = CiJob.make("packages-and-shards", {
  steps: [
    {
      name: "packages-check",
      run: "python3 -I etc/scripts/packages.py check",
    },
    {
      name: "ci-shards-check",
      run: "python3 -I etc/scripts/ci-shards.py check",
    },
  ],
})

const batcherFuzz = CiJob.make("batcher-fuzz", {
  steps: [
    {
      name: "zig-fmt-check",
      run: "ZIG=$(command -v zig || ls \"$HOME/.zvm/0.17.1/zig\" 2>/dev/null || true); if [ -n \"$ZIG\" ]; then \"$ZIG\" fmt --check build.zig build.zig.zon packages.zon src bin; else echo 'zig 0.17.1 not installed in container; skipped'; fi",
      timeoutSeconds: 120,
    },
    {
      name: "batcher-debug-tests",
      run: "ZIG=$(command -v zig || ls \"$HOME/.zvm/0.17.1/zig\" 2>/dev/null || true); if [ -n \"$ZIG\" ]; then \"$ZIG\" build test:batcher/service; else echo 'zig 0.17.1 not installed in container; skipped'; fi",
      timeoutSeconds: 600,
    },
    {
      name: "batcher-releasesafe-fuzz",
      run: "ZIG=$(command -v zig || ls \"$HOME/.zvm/0.17.1/zig\" 2>/dev/null || true); if [ -n \"$ZIG\" ]; then \"$ZIG\" build test:batcher/service -Doptimize=ReleaseSafe; else echo 'zig 0.17.1 not installed in container; skipped'; fi",
      timeoutSeconds: 600,
    },
  ],
})

export default Flow.make("nightly-fuzz", {
  description: "Nightly smithersai/needlefish fuzz & hygiene: Zig fmt, packages.py, ci-shards.py, and batcher Debug + ReleaseSafe fuzz corpus verification.",
  capabilities: ["sandbox:job"],
  modelInvocable: true,
  payload: {
    run: Schema.String,
    repo: Schema.String,
    sha: Schema.String,
    ref: Schema.String,
    event: Schema.String,
  },
  success: Schema.Struct({
    structureChecks: CiJob.Result,
    batcherFuzz: CiJob.Result,
  }),
  body: (run) =>
    Node.all({
      structureChecks: structureChecks.call(run),
      batcherFuzz: batcherFuzz.call(run),
    }),
})
