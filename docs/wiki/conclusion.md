# Conclusion: the through-line from panel to evidence

MacBrain starts with a narrow promise: a user should be able to ask about selected local knowledge from beside their work, without turning their Mac into an unbounded data source or their model into the authority on what is true.

The build order is the architecture. The native panel comes first because system-level UX must be predictable. Explicit permissions and transactional local storage come next because retrieval cannot be trustworthy if a source is invisible, partial, or stale. Local inference comes after evidence can be bounded, and memories remain separate so continuity does not become fabricated provenance. Live context and broader connectors grow only through the same consent, scope, and failure rules.

The answer-accuracy work in December 2026 came after those phases. It added hybrid keyword and vector search, a relevance gate with an intent check, a citation support check, typed read-only queries, and a real-data eval. The close-out that followed made whole conversations hold together, hid secrets, and gave answers their present form. The full layer-by-layer state is in [Architecture](architecture.md).

## Core conclusions

- **The local database is the record of searchable knowledge.** Connectors feed it through complete committed states; search does not read a connector’s partial in-flight scan. A change of embedding model or chunker re-embeds or re-chunks only what is affected.
- **Evidence is different from model prose.** The grounded prompt answers only from cited source blocks, or replies with a fixed not-found token. `CitationSupportCheck` checks that each cited sentence's numbers, dates and names appear in its blocks. A failing or uncited answer gets one retry; then its supported lines are kept, or one sentence and the closest sources are shown instead.
- **Using local evidence at all is its own decision.** The intent check labels a question personal or general, and `EvidenceAcceptancePolicy` decides which local evidence may be used. An answer never uses a record that is not about the question: that is the rule, and it is measured, because it still fails at times.
- **Structured questions use typed operations.** Date, person, status and folder questions run read-only functions on the local store. The model never writes SQL.
- **Consent is part of the data model.** A connector, a temporary attachment, and a macOS permission are not interchangeable grants. Eligibility is checked in code on every read.
- **Graceful degradation is a product behavior.** A failed connector, vector path, or local model must narrow available behavior rather than make unrelated knowledge disappear.
- **Honest evidence boundaries matter.** Unit tests demonstrate deterministic contracts. The real-data evals give 52/55 single questions and 127/143 conversation turns, and 85/135 turns (63%; 68% after a check by hand) in conversations nobody had worked with, but their expected answers are silver ground truth that the user did not review. Real macOS permissions, local model setup, and window behavior still need manual acceptance.

## What is still open

- In new conversations about 1 turn in 3 goes wrong, mostly short follow-ups that take another record.
- 13 of 150 general questions of held-out v4, all close to real topics, cite only unrelated records (8.7%, target 5%), and a few wrong facts still carry a citation. See [Answer quality](answer-quality.md#where-answers-still-go-wrong).
- Records are marked as data and hostile ones are tested, but a local model can still be misled by what a record says. Masking knows only common forms of secrets.
- There is a local release gate (`make gate`) but no CI, and the evals are run by hand.
- There is no reranker.
- No build has been signed with a Developer ID, notarised or tried on a clean Mac. Only the owner can do that; see the [release checklist](../release-checklist.md).
- Actions are designed in `docs/todos/agentic-action-layer.md` but not built. Today MacBrain only answers.

See the [architecture checklist](architecture.md#checklist) and the [Roadmap](roadmap.md).

## Suggested reading paths

New contributors should read [Overview](overview.md), [Architecture](architecture.md), and [Engineering challenges](engineering-challenges.md). Engineers changing a feature should start at the [implementation guide](implementation-guide.md), then read its relevant [phase narrative](index.md#how-macbrain-was-built) and tests. Engineers changing retrieval or answers should also read [Answer quality](answer-quality.md) and the [close-out report](../plans/2026-12-31-closeout-report.md), so as not to rebuild a rule that was removed, and re-run both evals. Release work should use [Development and verification](development.md), the stress/acceptance artifacts, and [Roadmap](roadmap.md) rather than treating a test run as the complete operational story.

MacBrain is therefore best understood as an explicit local-knowledge architecture: source access, committed storage, scoped retrieval, evidence, inference, and user-visible control remain separate on purpose. That separation is what allows richer connectors and future actions to be added without erasing the product’s privacy and provenance contract.
