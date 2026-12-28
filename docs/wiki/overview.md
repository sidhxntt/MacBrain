# NotchBrain: a beginner’s guide

NotchBrain is a local-first macOS memory and work assistant. It opens from a system-level sidebar, searches a user-approved local knowledge library, and uses a local model to answer with citations. Its promise is simple: **your Mac remembers; ask from the sidebar.**

## The problem it addresses

Useful work context lives across repositories, files, PDFs, Apple data, browser profiles, and fragments such as copied terminal output. Finding an answer often means remembering which application owns the fact, locating it with the right words, and then judging whether the result is current.

NotchBrain makes that retrieval path explicit:

1. The user opens the sidebar and may attach temporary context: selected text, the clipboard, the active app, or a repository.
2. `LocalQueryPlanner` routes the question as a restricted request, a greeting or thanks, a live Mac question, a question about what NotchBrain can access, a typed source query (dates, people, status, counts), or a knowledge question. Restricted, live Mac, access and typed answers need no model.
3. A knowledge question searches only connected, locally committed sources. Keyword (BM25F) and meaning (vector) search run together and are fused.
4. An intent check labels the question personal or general, and a relevance gate decides which evidence may be used. A personal question with nothing found gets a fixed "not found" reply, not a guess.
5. Local Ollama streams an answer from a bounded evidence set. A citation support check tests each cited sentence; after one failed retry the app shows the excerpts instead. If the model is not running, the app shows the matching excerpts directly.
6. The conversation stores the question, the answer, and the cited source and chunk identifiers locally.

The product is not a whole-disk scanner, a hosted-chat account, or an autonomous computer-use agent. A future external write action must show a reviewable confirmation; the current product boundary is local read/retrieve and user-directed source opening.

## Who it is for

Developers can inspect a selected repository, recent commits, documentation, or copied error while staying in their current application. Knowledge workers can recall decisions, mail, notes, and documents without forwarding them to a product-owned service. Privacy-conscious users get a local model and no cloud copy. The first release prioritizes developers and knowledge workers over every macOS user.

## The architecture at a glance

```text
SwiftUI workspace + AppKit sidebar policy
                 │
       observable stores / typed services
                 │
 connectors → local source coordinator → SQLite + FTS5 (BM25F) + stored vectors
                 │                             │
 query planner → typed query or hybrid search ─┘
                 │
 intent check + relevance gate (+ attached context) → streaming local Ollama
                 │
 citation support check → cited answer, excerpts, or not-found reply
```

SwiftUI renders the experience; AppKit owns panel and display behavior. SQLite is the durable local record. Connector and retrieval services work off the main actor. Ollama on `127.0.0.1` is the only model provider; there is no cloud fallback. See [Architecture](architecture.md) for the request path and each agent layer with its status.

## Words used in this wiki

- **Source or connector**: one thing the user connected, such as a folder, a Git repository, Notes, Mail, Calendar, Reminders, Contacts, Messages, Photos metadata, Books, or a browser profile (11 connector kinds).
- **Chunk**: a piece of a source document, stored with its provenance and, once embedded, a vector.
- **Evidence**: the chunks the relevance gate accepted for one question.
- **Citation**: a marker in the answer that must resolve to accepted evidence and open the source.
- **Typed query**: a read-only operation over connector fields, such as "meetings next week" or "emails from a person".
- **Memory**: a note the user saved on purpose. It can be edited, forgotten, or exported, and it is stored apart from indexed sources.

## What is real now, and what is still a boundary?

The repository contains a substantial native shell, SQLite persistence, connector lifecycle, hybrid retrieval, an intent check and relevance gate, typed source queries, evidence and citation checks, local Ollama integration, chat streaming, memory controls, and tests. At 53f708c, `make test` ran 594 XCTest tests with 0 failures and 769 Swift Testing tests with one known load-sensitive issue.

Answer accuracy is measured on the user's own data with `make eval` (see [Development and verification](development.md)). On 55 silver questions at full scale, the final head (53f708c) answers 47/55 correctly in two runs (43/55 counting only the expected item), with 0 leaks and citations supported 34/34 and 33/34. Independent held-out sets test the relevance gate: v2 and v3 pass, and v1 misses only the generic-"I" target (5/20). The unseen v4 set fails: 19/130 general questions (14.6%) and 8/20 generic-"I" questions used local evidence, against targets of 5% and 2/20. See [the final report](../plans/2026-12-20-answer-accuracy-report.md#final-verification-and-round-5).

Known gaps, each with its status in [Architecture](architecture.md): no reranker, no defence or tests for instructions hidden in indexed content, greetings still load the model, and no CI or release gate (evals are run by hand). Actual macOS permissions, local model availability, browser storage formats, and multi-display behavior still need machine-specific acceptance evidence.

Email/calendar/reminder writes, any tool or action layer (designed in `docs/todos/agentic-action-layer.md`, not built), continuous screen or clipboard collection, bundled MLX/`llama.cpp` inference, and autonomous coding actions are planned directions, not current guarantees. The [roadmap](roadmap.md) and individual [phase narratives](index.md#how-notchbrain-was-built) make those distinctions explicit.
