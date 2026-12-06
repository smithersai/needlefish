import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const promptCheck = CiJob.make("gardening-prompt", {
  steps: [
    {
      name: "verify-prompt",
      run: "test -s .smithers/prompts/gardening.md && head -n 5 .smithers/prompts/gardening.md",
    },
  ],
})

const repoChecks = CiJob.make("repo-and-manifest-checks", {
  steps: [
    {
      name: "packages-check",
      run: "python3 -I etc/scripts/packages.py check",
    },
    {
      name: "ci-shards-check",
      run: "python3 -I etc/scripts/ci-shards.py check",
    },
    {
      name: "factory-and-home-json",
      run: "python3 -I -c 'import json; f=json.load(open(\".smithers/factory.json\")); h=json.load(open(\".smithers/home.json\")); assert f.get(\"apiVersion\")==1 and isinstance(f.get(\"on\"), list) and \"github\" in f and isinstance(h, dict)'",
    },
  ],
})

const zigFmtAndBatcher = CiJob.make("zig-fmt-and-batcher", {
  steps: [
    {
      name: "zig-fmt-check",
      run: "ZIG=$(command -v zig || ls \"$HOME/.zvm/0.17.1/zig\" 2>/dev/null || true); if [ -n \"$ZIG\" ]; then \"$ZIG\" fmt --check build.zig build.zig.zon packages.zon src bin; else echo 'zig 0.17.1 not installed in container; skipped zig fmt'; fi",
      timeoutSeconds: 120,
    },
    {
      name: "batcher-service-tests",
      run: "ZIG=$(command -v zig || ls \"$HOME/.zvm/0.17.1/zig\" 2>/dev/null || true); if [ -n \"$ZIG\" ]; then \"$ZIG\" build test:batcher/service; else echo 'zig 0.17.1 not installed in container; skipped batcher tests'; fi",
      timeoutSeconds: 600,
    },
  ],
})

export default Flow.make("gardening", {
  description: "Daily smithersai/needlefish gardening: prompt verification, packages/ci-shards checks, manifest sanity, Zig fmt, and batcher tests.",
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
    promptCheck: CiJob.Result,
    repoChecks: CiJob.Result,
    zigFmtAndBatcher: CiJob.Result,
  }),
  body: (run) =>
    Node.all({
      promptCheck: promptCheck.call(run),
      repoChecks: repoChecks.call(run),
      zigFmtAndBatcher: zigFmtAndBatcher.call(run),
    }),
})
