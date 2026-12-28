# Development and verification

## Build and test

NotchBrain is a Swift Package targeting macOS 14+. Run:

```bash
make test   # swift test --disable-sandbox with local module caches
```

`make start` builds and launches the app, `make build` builds the `.app` bundle only, `make verify` builds, launches and checks the process, and `make stop` quits it. `make stop PERMISSION_RESET=1` (or `make permission-reset`) also resets the app's macOS consent decisions. `make help` lists every target.

At 53f708c the suite has 594 XCTest functions and 769 Swift Testing `@Test` declarations in `Tests/NotchBrainTests`. The last full run there had 0 XCTest failures (8 skipped) and 1 Swift Testing issue, the known load-sensitive FreshInstall "Semantic timeout" case, which passes alone.

The suite covers panel geometry/activation, stores, migrations and SQLite transactions, chunking/indexing, BM25F ranking, embedding jobs and vector storage, connector lifecycle/health/query scope and the sync watchdog, Mail `.emlx` and Messages `attributedBody` parsing, browser profiles and Safari history, calendar slicing, folder size rules and Git-ignore skipping, hybrid evidence and fusion, the relevance gate and intent labels (scripted classifier), typed queries, structured operations and dated counts, date phrases, follow-ups, response-cache policy, citations and the citation support check, the content-free reply check, Ollama client/provider/setup, streaming, memory/context safeguards, live-Mac routing, graph extraction, the eval harness's own scoring, and stress/real-backend acceptance paths. Deterministic barrages (`ProductionPromptBarrageTests`, `PublicQuestionLeakBarrageTests`, `ConnectorAdversarialE2ETests`) run in the same suite.

Some timing-sensitive tests can fail on a heavily loaded machine (FreshInstall "Semantic timeout", `EmbeddingVectorIndexTests`, `ConnectorAdversarialE2ETests`). Re-run them alone before treating a failure as real.

Opt-in suites, off by default:

| Variable | Runs |
|---|---|
| `NOTCHBRAIN_LIVE_OLLAMA=1` | Live local-Ollama integration tests (`NOTCHBRAIN_LIVE_CONNECTOR_CASE` picks one connector case). |
| `NOTCHBRAIN_LIVE_INTENT=1` | The intent check against the real local chat model on synthetic questions. |
| `NOTCHBRAIN_REAL_BACKEND_QUESTIONS=1` | The user-approved local-data acceptance check (`NOTCHBRAIN_REAL_BACKEND_QUESTION_LIMIT` caps it). |

Live tests and the eval use `NOTCHBRAIN_LIVE_CHAT_MODEL` (default `qwen3:8b`) and `NOTCHBRAIN_LIVE_EMBEDDING_MODEL` (default `nomic-embed-text`).

Two vector benchmarks always run in `make test`. These variables only change their size:

| Variable | Resizes |
|---|---|
| `NOTCHBRAIN_VECTOR_BENCH_ROWS`, `NOTCHBRAIN_VECTOR_BENCH_DIMENSION` | The in-memory top-k benchmark (default 50,000 × 768). |
| `NOTCHBRAIN_VECTOR_SCALE`, `NOTCHBRAIN_VECTOR_DIMENSION` | The SQLite-backed search benchmark (default 2,000 vectors × 256). |

## Real-data eval

`make eval` scores the real answer pipeline against your own questions over a private copy of your index; `make eval-prepared` first re-chunks and re-embeds that copy so an older snapshot is measured in the current index format. The questions file `eval/questions.local.json` and everything under `eval/results/` and `eval/snapshots/` are gitignored. Quit NotchBrain and have Ollama running first. Variables (`NOTCHBRAIN_EVAL_DATA_DIR`, `NOTCHBRAIN_EVAL_PREPARE`, `NOTCHBRAIN_EVAL_INTENT=off`, and others) and every result column are described in `eval/README.md`.

The eval runs the app's own answer path: hybrid retrieval (BM25F plus vectors, fused by reciprocal rank fusion), the intent check and relevance gate, typed connector queries, the token-budgeted prompt, and the citation checks. It scores retrieval (hit@6, hit@16, MRR, evidence hit) and answers separately. Results hold question IDs and metrics only.

Latest result, at 53f708c on the full index: 47/55 answers correct in two runs (43/55 counting only citations of the expected item), 0 leaks, citations supported 34/34 and 33/34. The 55 questions are silver ground truth written by Claude, not reviewed by the user. See the [answer-accuracy report](../plans/2026-12-20-answer-accuracy-report.md#final-verification-and-round-5).

The relevance gate is also measured on held-out gate sets by an independent author. Their harnesses live under `.superpowers/sdd/` (gitignored) and are run by hand. Held-out v1 and v2 are unchanged at 53f708c. The unseen v4 set fails: general-question leaks 19/130 (14.6%, target ≤5%), generic-"I" 8/20 (target ≤2/20), personal recall 0.84 (passes). Targets are in `docs/beta-metrics.md`.

There is no CI and no release gate: `make test`, `make eval` and the held-out sets are run by hand. See [Architecture, Layer 9](architecture.md#layer-9-observability-and-evals).

`make logs` streams the app process's log lines and `make telemetry` streams only the app's own OSLog subsystem (`com.macbrain.app`), whose lines carry no content. `scripts/index-diagnostics.sh` prints read-only aggregate counts for the live database (chunks against embeddings per index identifier, jobs by state) without any content.

## Evidence hierarchy

1. **Unit/integration tests** use temporary databases, fixtures, controlled clocks/screens, and mock inference for deterministic contracts.
2. **Stress and acceptance corpus.** `Tests/StressTests/` holds the connector cards, the adversarial matrix, the prompt corpus and earlier test reports (dated before the answer-accuracy work). Their deterministic parts run in `make test`.
3. **Real-data eval and held-out gate sets** measure answer accuracy and leaks on real and synthetic questions, as above.
4. **Manual macOS acceptance** is required for clean-machine setup, TCC prompts, real Ollama/model setup, multi-monitor/Spaces behavior, real streaming cancellation, opening sources, and target-hardware performance.

A passing test suite is strong evidence for the code paths it executes; it is not proof that every external macOS/runtime condition is satisfied.

## Documentation and Wiki publishing

`docs/wiki/` is the reviewed source of truth. Run:

```bash
node scripts/render-github-wiki.mjs ../notchbrain.wiki
```

against a clone of `https://github.com/sidhxntt/NotchBrain.wiki.git`. Inspect the generated Wiki diff, commit that separate Wiki repository, and push it. The renderer writes only managed NotchBrain pages and does not delete hand-maintained content. See `docs/wiki-publishing.md`.

When behavior changes, update its product behavior, state owner, consent/failure boundary, implementation-guide evidence, and delivery label in the same change. When a change alters answer text for the same evidence, bump `ResponseCachingResponder.pipelineVersion` (now 11) by hand so cached answers are not replayed.
