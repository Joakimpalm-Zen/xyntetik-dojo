# Review an offline comparison

Compare one change at a time with the same model on the same held-out tasks. Set acceptance criteria before running. Count failures in wall time and token totals. Check unrelated tasks and prefix cache reuse. Keep raw captures, plans and verifier answers private. If the result is inconclusive, stop here.

For a supported result, save one local JSON file under `.dojo/lessons/<name>.json` in the trusted project. Use a short lower-case skill name with single hyphens between words. This illustrative record uses synthetic totals.

```json
{
  "model": "fixture",
  "confidence": "supported",
  "trigger": "When checking a failed build",
  "procedure": ["Find the final diagnostic.", "Verify the affected target."],
  "misses": "One partial build emitted no diagnostic.",
  "baseline": {"label":"unchanged", "trials":6, "passes":5, "retained":2, "loops":0, "seconds":100, "uncached":5000},
  "variant": {"label":"candidate", "trials":6, "passes":5, "retained":4, "loops":0, "seconds":105, "uncached":4000}
}
```

Use the exact served model ID. Count successful tasks with a retained edit under `retained`, loop interventions under `loops`, and uncached prompt tokens under `uncached`. Reserve `replicated` for independently confirmed results. The reader checks the shape and direction of the comparison. The reviewer must verify the experiment and the evidence.

Run `/learn --lesson <name>` in an interactive session. Compare the minus and plus lines and inspect the complete proposed new file. Deshi reads the record locally. Only a typed `yes` creates `.dojo/skills/<name>/SKILL.md`. A pre-existing file is never replaced. The catalogue exposes the trigger and skill path. The procedure can be read on demand. Check both for private information before approving them.

To roll back, remove that new SKILL.md and restart Deshi. Delete the local comparison separately when finished. Comparison records stay outside the catalogue, memory and system prompt.
