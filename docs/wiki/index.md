# MacBrain documentation

MacBrain is a native, local-first macOS knowledge assistant. It puts an edge-attached sidebar beside the work already on a Mac and searches only sources a user has explicitly connected. Questions about those sources get cited answers from local evidence. General questions get a short plain answer from the same local model. An answer never uses a record that is not about the question; that is the rule, and [Answer quality](answer-quality.md) says how often it still fails. The model runs in Ollama on the same Mac; there is no hosted model. Today MacBrain answers questions. It does not take actions in other apps.

This documentation is candid about delivery state:

- **Implemented** means the repository contains the relevant application code.
- **Verified** means focused automated tests or a recorded acceptance artifact exercise the behavior. It is not a blanket claim that every macOS permission or model/runtime combination has been manually exercised.
- **Planned** means a design or product direction exists but is not a current product guarantee.

The [architecture page](architecture.md) uses its own per-layer status words (Done, Partial, Open, Planned).

## Current state

- The answer-accuracy work of December 2026 gave MacBrain hybrid keyword and vector retrieval, a local intent check in front of the relevance gate, typed queries for dates, people and status, a citation support check, and an eval on real data. See [Roadmap: answer-accuracy work](roadmap.md#answer-accuracy-work-december-2026).
- The close-out at the turn of the year fixed whole conversations: earlier topics no longer come back, an answer that cannot be supported names sources instead of printing them, credentials are hidden, records are treated as data, and the chat shows answers the way a person would write them. See [Roadmap: close-out](roadmap.md#close-out-january-2027).
- At fcfe901, **52/55** single questions and **127/143** turns of 30 conversations are right on the full real index. The conversation figure moves by about 3 turns between runs. In 25 conversations nobody had worked with, **85/135** turns passed (63%; 92, or 68%, after a check by hand). The questions and expected answers were written by Claude from the user's own data, and the user has not reviewed them.
- Still open: new conversations go wrong in about 1 of 3 turns, mostly in short follow-ups; some wrong facts still carry a citation; and on held-out v4 about 1 in 12 general questions close to the user's own topics cite only unrelated records. See [Answer quality](answer-quality.md#where-answers-still-go-wrong).
- Not built: a reranker, CI (the release gate is local), and anything that acts in other apps. No build has been signed with a Developer ID or notarised. The [architecture checklist](architecture.md#checklist) lists every layer's status.

## Start here

1. [Overview](overview.md) — problem, users, product boundary, and vocabulary.
2. [Architecture](architecture.md) — the request path, Step 0 and the nine agent layers (model, prompt, knowledge, tools, context, access, guardrails, cost, evals), each with its status and gaps, plus a release checklist.
3. [Features](features.md) — what a user can do today and what each capability deliberately does not do.
4. [Engineering challenges](engineering-challenges.md) — the hard problems, treatments, evidence, and remaining limits.
5. [Engineering implementation guide](implementation-guide.md) — source-level ownership and verification for every feature group.
6. [Technology stack](technology-stack.md) — technology choices and trade-offs.
7. [Connectors and indexing](connectors-and-indexing.md) and [retrieval, citations, and memory](retrieval-citations-memory.md) — the local knowledge pipeline.
8. [Privacy and permissions](privacy-and-permissions.md) — consent boundaries, recovery behavior, and known gaps.
9. [Answer quality](answer-quality.md) — what is measured, the latest figures, and where answers still go wrong.
10. [Development and verification](development.md) — build, test, the evals, and evidence levels.
11. [Roadmap and delivery status](roadmap.md) — what is delivered, what is hardening work, and what is only planned.
12. [Conclusion](conclusion.md) — the product’s core architectural commitments and current evidence boundary.

## How MacBrain was built

The build sequence separates native-shell risk, local-data correctness, and model behavior so a polished chat surface never hides an unsafe knowledge pipeline. The phase pages are history. They describe each phase as it was built.

| Phase | Question it answers | Detail |
| --- | --- | --- |
| 1 | Can a native panel behave predictably across displays and apps? | [App shell](phases/phase-1-app-shell.md) |
| 2 | Can activation and macOS access remain explicit and recoverable? | [Activation and permissions](phases/phase-2-activation-permissions.md) |
| 3 | Can local data survive crashes without half-written search results? | [Storage](phases/phase-3-storage.md) |
| 4 | Can a local model stream and fail safely? | [Local inference](phases/phase-4-local-inference.md) |
| 5 | Can selected sources be refreshed without silently broadening access? | [Connectors and indexing](phases/phase-5-indexing.md) |
| 6–9 | Can evidence, conversations, memory, and live context remain bounded? | [Knowledge workflow](phases/phase-6-9-knowledge-workflow.md) |
| 10 | Can the product be hardened and released without overstating proof? | [Hardening and release](phases/phase-10-hardening-release.md) |
| Later | Are answers right on a full real index, and can that be measured? | [Answer-accuracy work](roadmap.md#answer-accuracy-work-december-2026) |
| Close-out | Does a whole conversation stay right, and is it safe to ask about anything? | [Close-out](roadmap.md#close-out-january-2027) |

The answer-accuracy work changed parts of phases 5 and 6–9: the chunker, keyword ranking, vectors, fusion, the relevance gate, typed queries, and citation checks. Phase 10's release work is still open: the release gate and a release build exist, but no build has been signed with a Developer ID or notarized yet. For current behavior, read [Architecture](architecture.md) rather than the phase pages.

## Finding a topic

| If you want to understand… | Read… |
| --- | --- |
| Why a cited answer is different from a fluent answer | [Retrieval, citations, and memory](retrieval-citations-memory.md) and [Challenge 4](engineering-challenges.md#4-keeping-a-fluent-answer-tied-to-real-evidence) |
| How a question is labelled personal or general, and why some labels are wrong | [Intent check and relevance gate](retrieval-citations-memory.md#intent-check-and-relevance-gate) |
| How date, person, and count questions are answered | [Typed connector queries](retrieval-citations-memory.md#typed-connector-queries) |
| Why indexing never exposes a partial replacement | [Connectors and indexing](connectors-and-indexing.md) and [Challenge 2](engineering-challenges.md#2-refreshing-personal-data-without-half-built-search) |
| How permissions and personal data are bounded | [Privacy and permissions](privacy-and-permissions.md) |
| Which class or actor owns a capability | [Engineering implementation guide](implementation-guide.md) |
| How to build, test, or publish the Wiki | [Development and verification](development.md) and [Wiki publishing](../wiki-publishing.md) |
| How answer accuracy is measured, and the figures | [Answer quality](answer-quality.md), [Real-data eval](development.md#real-data-eval) and [the close-out report](../plans/2026-12-31-closeout-report.md) |
| What to do when something breaks | [Runbook](../runbook.md) |
| What MacBrain must never do | [Operating rules](../operating-rules.md) |
| What is not yet a release promise | [Roadmap and delivery status](roadmap.md) |
| Which agent layers are done, partial, or open | [Architecture checklist](architecture.md#checklist) |

## Documentation maintenance rule

When behavior changes, update the relevant implementation-guide row, the feature/challenge narrative, and the layer's status line in [Architecture](architecture.md) in the same change. Do not promote a planned connector, permission, model backend, or action into present tense merely because a design exists. Keep implemented, tested, and manual-runtime evidence separate. Quote eval figures with their commit, and keep the current ones on [Answer quality](answer-quality.md) instead of repeating them.
