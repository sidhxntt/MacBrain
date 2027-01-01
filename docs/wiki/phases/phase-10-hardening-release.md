# Phase 10: hardening and release

## Problem

A green unit suite does not prove the native app is safe and usable on a clean Mac with real permissions, displays, local models, and personal source sizes.

## Treatment

The project keeps manual acceptance separate from deterministic tests. The release checklist in `docs/MVP/10-hardening-release.md` names the work: clean-machine install through complete data removal, Ollama and model failures, TCC denial and recovery, multiple displays, source deletion, citation opening, performance targets, signing, and notarization. The acceptance card in `Tests/StressTests/acceptance_tests.md` (A01–A29) covers phases 1–9 and leaves phase 10 out. Documentation labels those boundaries rather than promoting plans into guarantees.

Status: every step and release gate in that checklist is still unchecked. `make build` produces the app bundle and signs it with a local identity, or ad hoc when none exists. `make release` builds a versioned app with the hardened runtime and the entitlements in `script/MacBrain.entitlements`, and signs and notarizes it when a Developer ID is set up; so far only its dry run has been used, and no build has been notarized. The app is not sandboxed. What only a person can check is in `docs/release-checklist.md`.

## Later changes

The answer-accuracy work and the close-out added the measurement this phase lacked:

- Real-data evals. `make eval` asks single questions and `make eval-conversations` holds whole conversations, both with the production pipeline over a private copy of the index. At fcfe901: 52/55 questions and 127/143 turns, and 85/135 turns (63%; 92 after a check by hand) in unseen conversations. The questions and expected answers were written by Claude from the user's own data, and the user has not reviewed them.
- Deterministic barrages: `ProductionPromptBarrageTests`, `PublicQuestionLeakBarrageTests`, and the connector adversarial matrix (11 connectors × 6 dimensions, 198 prompts).
- Held-out sets by an independent author, run by hand from a gitignored harness. On v4, 13 of 150 general questions cite only unrelated records (target at most 7). See [Answer quality](../answer-quality.md#questions-it-was-never-tuned-on).
- The guards these runs measure: hybrid retrieval, the relevance gate with its intent check, the citation support check, and typed read-only connector operations. See [Architecture, Layer 3](../architecture.md#layer-3-knowledge-rag).
- The response cache is keyed on a pipeline version (now 19), bumped by hand when answer text changes.

The release gate is `make gate`, with an opt-in pre-push hook; there is no CI. Also added: a [runbook](../../runbook.md), [operating rules](../../operating-rules.md), hidden secrets, records treated as data, and tests with hostile records. Still open is everything that needs the owner: a Developer ID, notarisation, a clean Mac, real permission prompts, and several displays. See [Layer 7](../architecture.md#layer-7-guardrails), [Layer 9](../architecture.md#layer-9-observability-and-evals), and the [Roadmap](../roadmap.md).

## Verification and boundary

Use `make test` for the local regression suite (it wraps `swift test --disable-sandbox`). At fcfe901 it has 664 XCTest functions and 1,091 Swift Testing `@Test` declarations, and the full run passed. The barrages assert the routes of the production planner. `make verify` builds, launches, and checks the process. `MACBRAIN_LIVE_OLLAMA=1 swift test --filter OllamaLiveIntegrationTests` runs the opt-in local-model tests.

Then perform the scenario-based acceptance in `Tests/StressTests/` and the MVP documents. Packaging, distribution signing, notarization, and broad hardware/performance qualification remain release-engineering work outside a unit-test result. See [Development and verification](../development.md).
