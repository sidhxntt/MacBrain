# Phase 10: hardening and release

## Problem

A green unit suite does not prove the native app is safe and usable on a clean Mac with real permissions, displays, local models, and personal source sizes.

## Treatment

The project keeps manual acceptance separate from deterministic tests. The release checklist in `docs/MVP/10-hardening-release.md` names the work: clean-machine install through complete data removal, Ollama and model failures, TCC denial and recovery, multiple displays, source deletion, citation opening, performance targets, signing, and notarization. The acceptance card in `Tests/StressTests/acceptance_tests.md` (A01–A29) covers phases 1–9 and leaves phase 10 out. Documentation labels those boundaries rather than promoting plans into guarantees.

Status: every step and release gate in that checklist is still unchecked. `make build` produces the app bundle and signs it with a local identity, or ad hoc when none exists. There is no entitlements file, so the app is not sandboxed. There is no notarization and no distributable package.

## Later changes

The answer-accuracy work added the measurement this phase lacked:

- A real-data eval. `make eval` (or `make eval-prepared` for an older index copy) runs the production pipeline over a private copy of the index and writes metrics only. At 53f708c it scored 47/55 in two runs (43/55 counting only the expected item), 0 leaks, and citations supported 34/34 and 33/34. The ground truth is silver: Claude wrote it and revised it on 2026-12-28, and the user has not reviewed it.
- Deterministic barrages: `ProductionPromptBarrageTests`, `PublicQuestionLeakBarrageTests`, and the connector adversarial matrix (11 connectors × 6 dimensions, 198 prompts).
- Held-out gate sets v1–v4 by an independent author, run by hand from a gitignored harness. v1 and v2 are unchanged at 53f708c, but v1 still has 5/20 generic-"I" leaks against a ≤2/20 target. The unseen v4 set fails: general-question leaks 19/130 (14.6%, target ≤5%) and generic-"I" 8/20, with personal recall 0.84 (passes).
- The guards these runs measure: hybrid retrieval, the relevance gate with its intent check, the citation support check, and typed read-only connector operations. See [Architecture, Layer 3](../architecture.md#layer-3-knowledge-rag).
- The response cache is keyed on a pipeline version (11 at 53f708c), bumped by hand when answer text changes.

Still open: there is no release gate (no CI, no git hooks, no script that blocks on a score), no defence or tests for instructions hidden in indexed content, and no identity test. See [Layer 7](../architecture.md#layer-7-guardrails), [Layer 9](../architecture.md#layer-9-observability-and-evals), and the [Roadmap](../roadmap.md).

## Verification and boundary

Use `make test` for the local regression suite (it wraps `swift test --disable-sandbox`). At 53f708c it has 594 XCTest functions and 769 Swift Testing `@Test` declarations. The last full run had 0 XCTest failures and 1 Swift Testing issue, the known load-sensitive FreshInstall "Semantic timeout" case, which passes alone. The barrage's routing asserts check `ChatQueryIntentRouter`, which the app does not use. `make verify` builds, launches, and checks the process. `NOTCHBRAIN_LIVE_OLLAMA=1 swift test --filter OllamaLiveIntegrationTests` runs the opt-in local-model tests.

Then perform the scenario-based acceptance in `Tests/StressTests/` and the MVP documents. Packaging, distribution signing, notarization, and broad hardware/performance qualification remain release-engineering work outside a unit-test result. See [Development and verification](../development.md).
