# Development and verification

## Build and test

NotchBrain is a Swift Package targeting macOS 14+. Run:

```bash
make test   # swift test --disable-sandbox with local module caches
```

The suite covers panel geometry/activation, stores, migrations and SQLite transactions, chunking/indexing, BM25F ranking, embedding jobs and vector storage, connector lifecycle/health/query scope and the sync watchdog, Mail `.emlx` and Messages `attributedBody` parsing, browser profiles and Safari history, calendar slicing, folder size rules, hybrid evidence and fusion, the relevance gate and intent labels (scripted classifier), typed queries and date phrases, response-cache policy, citations, Ollama client/provider/setup, streaming, memory/context safeguards, live-Mac routing, graph extraction, and stress/real-backend acceptance paths. Some timing-sensitive tests can fail on a heavily loaded machine; re-run them alone before treating a failure as real.

Opt-in suites, off by default:

| Variable | Runs |
|---|---|
| `NOTCHBRAIN_LIVE_OLLAMA=1` | Live local-Ollama integration tests. |
| `NOTCHBRAIN_LIVE_INTENT=1` | The intent check against the real local chat model on synthetic questions. |
| `NOTCHBRAIN_REAL_BACKEND_QUESTIONS=1` | The user-approved local-data acceptance check (`NOTCHBRAIN_REAL_BACKEND_QUESTION_LIMIT` caps it). |
| `NOTCHBRAIN_VECTOR_BENCH_ROWS`, `NOTCHBRAIN_VECTOR_BENCH_DIMENSION` | Size of the vector-search micro-benchmark (default 50,000 × 768). |

## Real-data eval

`make eval` scores the real answer pipeline against your own questions over a private copy of your index; `make eval-prepared` first re-chunks and re-embeds that copy so an older snapshot is measured in the current index format. The questions file `eval/questions.local.json` and everything under `eval/results/` and `eval/snapshots/` are gitignored. Quit NotchBrain and have Ollama running first. Variables (`NOTCHBRAIN_EVAL_DATA_DIR`, `NOTCHBRAIN_EVAL_PREPARE`, `NOTCHBRAIN_EVAL_INTENT=off`, and others) and every result column are described in `eval/README.md`.

`scripts/index-diagnostics.sh` prints read-only aggregate counts for the live database (chunks against embeddings per index identifier, jobs by state) without any content.

## Evidence hierarchy

1. **Unit/integration tests** use temporary databases, fixtures, controlled clocks/screens, and mock inference for deterministic contracts.
2. **Stress and acceptance corpus** exercises adversarial connectors and grounded-answer behavior. See `Tests/StressTests/`.
3. **Manual macOS acceptance** is required for clean-machine setup, TCC prompts, real Ollama/model setup, multi-monitor/Spaces behavior, real streaming cancellation, opening sources, and target-hardware performance.

A passing test suite is strong evidence for the code paths it executes; it is not proof that every external macOS/runtime condition is satisfied.

## Documentation and Wiki publishing

`docs/wiki/` is the reviewed source of truth. Run:

```bash
node scripts/render-github-wiki.mjs ../notchbrain.wiki
```

against a clone of `https://github.com/sidhxntt/NotchBrain.wiki.git`. Inspect the generated Wiki diff, commit that separate Wiki repository, and push it. The renderer writes only managed NotchBrain pages and does not delete hand-maintained content.

When behavior changes, update its product behavior, state owner, consent/failure boundary, implementation-guide evidence, and delivery label in the same change.
