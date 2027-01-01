# Development and verification

## Build and test

MacBrain is a Swift Package targeting macOS 14+. Run:

```bash
make test   # swift test --disable-sandbox with local module caches
```

`make start` builds and launches the app, `make build` builds the `.app` bundle only, `make verify` builds, launches and checks the process, and `make stop` quits it. `make stop PERMISSION_RESET=1` (or `make permission-reset`) also resets the app's macOS consent decisions. `make help` lists every target.

At fcfe901 the suite has 664 XCTest functions and 1,091 Swift Testing `@Test` declarations in `Tests/MacBrainTests`, and the full run passed (10 XCTest cases are opt-in and skipped).

The suite covers panel geometry/activation, stores, migrations and SQLite transactions, chunking/indexing, BM25F ranking, embedding jobs and vector storage, connector lifecycle/health/query scope and the sync watchdog, Mail `.emlx` and Messages `attributedBody` parsing, browser profiles and Safari history, calendar slicing, folder size rules and Git-ignore skipping, hybrid evidence and fusion, the relevance gate and intent labels (scripted classifier), typed queries, structured operations and dated counts, date phrases, follow-ups, response-cache policy, citations and the citation support check, the content-free reply check, Ollama client/provider/setup, streaming, memory/context safeguards, whole-conversation history, secret masking and credential files, prompt injection, paused and revoked sources, answer rendering, live-Mac routing, graph extraction, the eval harness's own scoring, and stress/real-backend acceptance paths. Deterministic barrages (`ProductionPromptBarrageTests`, `PublicQuestionLeakBarrageTests`, `ConnectorAdversarialE2ETests`) run in the same suite.

Tests must not race the machine. Code that gives up after a while takes a `SyncClock`, so a test moves a `ManualSyncClock` by hand; a fake provider keeps a request open with `HeldRequest`; `eventually` waits for a state; and `.hangGuard` only ends a test that hangs. The tests that used to fail on a busy Mac were converted to this.

Opt-in suites, off by default:

| Variable | Runs |
|---|---|
| `MACBRAIN_LIVE_OLLAMA=1` | Live local-Ollama integration tests (`MACBRAIN_LIVE_CONNECTOR_CASE` picks one connector case). |
| `MACBRAIN_LIVE_INTENT=1` | The intent check against the real local chat model on synthetic questions. |
| `MACBRAIN_LIVE_INJECTION=1` | Hostile synthetic records against the real local chat model. |
| `MACBRAIN_UI_RENDER_DIR=<dir>` | `ChatRenderingTests` keeps the pictures of the chat it draws there. |
| `MACBRAIN_REAL_BACKEND_QUESTIONS=1` | The user-approved local-data acceptance check (`MACBRAIN_REAL_BACKEND_QUESTION_LIMIT` caps it). |

Live tests and the eval use `MACBRAIN_LIVE_CHAT_MODEL` (default `qwen3:8b`) and `MACBRAIN_LIVE_EMBEDDING_MODEL` (default `nomic-embed-text`).

Two vector benchmarks always run in `make test`. These variables only change their size:

| Variable | Resizes |
|---|---|
| `MACBRAIN_VECTOR_BENCH_ROWS`, `MACBRAIN_VECTOR_BENCH_DIMENSION` | The in-memory top-k benchmark (default 50,000 × 768). |
| `MACBRAIN_VECTOR_SCALE`, `MACBRAIN_VECTOR_DIMENSION` | The SQLite-backed search benchmark (default 2,000 vectors × 256). |

## Real-data eval

`make eval` scores the real answer pipeline against your own questions over a private copy of your index; `make eval-prepared` first re-chunks and re-embeds that copy so an older snapshot is measured in the current index format. The questions file `eval/questions.local.json` and everything under `eval/results/` and `eval/snapshots/` are gitignored. Quit MacBrain and have Ollama running first. Variables (`MACBRAIN_EVAL_DATA_DIR`, `MACBRAIN_EVAL_PREPARE`, `MACBRAIN_EVAL_INTENT=off`, and others) and every result column are described in `eval/README.md`.

`make eval-conversations` types whole conversations from `eval/conversations.local.json` into the app's own chat store; `eval/conversations.example.json` shows the format with invented data. It finds what single questions cannot: an earlier topic answered again, a follow-up that loses its record, raw evidence, a secret, recited instructions. `make eval-mixed` draws random conversations from the questions file.

Both evals run the app's own answer path: hybrid retrieval (BM25F plus vectors, fused by reciprocal rank fusion), the intent check and relevance gate, typed connector queries, the token-budgeted prompt, and the citation checks. It scores retrieval (hit@6, hit@16, MRR, evidence hit) and answers separately. Results hold question IDs and metrics only. `MACBRAIN_EVAL_SAVE_ANSWERS=1` also writes the answers to a file only you can read; delete it when you have read it.

At fcfe901 on the full index: 52/55 single questions (49/55 counting only citations of the expected item), 0 leaks, and 127/143 conversation turns; 85/135 (63%; 92 after a check by hand) on conversations nobody had worked with. One conversation run differs from the next by about 3 turns, so do not read a smaller difference as better or worse. The questions and expected answers were written by Claude from the user's own data, and the user has not reviewed them. See [Answer quality](answer-quality.md).

The relevance gate is also measured on held-out sets by an independent author. Their harnesses live under `.superpowers/sdd/` (gitignored) and are run by hand; the last results are on [Answer quality](answer-quality.md#questions-it-was-never-tuned-on). Targets are in `docs/beta-metrics.md`.

`make gate` is the release gate: build, full suite, barrages, and the latest eval result against `eval/thresholds.json`. `make install-hooks` runs its fast part before each push. There is no CI; the evals and the held-out sets are run by hand, and the gate has no threshold for conversations yet. `make release` builds the distributable app; see the [release checklist](../release-checklist.md). See [Architecture, Layer 9](architecture.md#layer-9-observability-and-evals).

`make logs` streams the app process's log lines and `make telemetry` streams only the app's own OSLog subsystem (`com.macbrain.app`), whose lines carry no content. `scripts/index-diagnostics.sh` prints read-only aggregate counts for the live database (chunks against embeddings per index identifier, jobs by state) without any content.

## Evidence hierarchy

1. **Unit/integration tests** use temporary databases, fixtures, controlled clocks/screens, and mock inference for deterministic contracts.
2. **Stress and acceptance corpus.** `Tests/StressTests/` holds the connector cards, the adversarial matrix, the prompt corpus and earlier test reports (dated before the answer-accuracy work). Their deterministic parts run in `make test`.
3. **Real-data evals and held-out sets** measure answers, conversations and unrelated records on real and synthetic questions, as above.
4. **Manual macOS acceptance** is required for clean-machine setup, TCC prompts, real Ollama/model setup, multi-monitor/Spaces behavior, real streaming cancellation, opening sources, and target-hardware performance.

A passing test suite is strong evidence for the code paths it executes; it is not proof that every external macOS/runtime condition is satisfied.

## Documentation and Wiki publishing

`docs/wiki/` is the reviewed source of truth. Run:

```bash
node scripts/render-github-wiki.mjs ../macbrain.wiki
```

against a clone of `https://github.com/sidhxntt/MacBrain.wiki.git`. Inspect the generated Wiki diff, commit that separate Wiki repository, and push it. The renderer writes only managed MacBrain pages and does not delete hand-maintained content. See `docs/wiki-publishing.md`.

When behavior changes, update its product behavior, state owner, consent/failure boundary, implementation-guide evidence, and delivery label in the same change. When a change alters answer text for the same evidence, bump `ResponseCacheKey.pipelineVersion` (now 19) by hand so cached answers are not replayed.
