# MacBrain Model Support

## MVP backend

Ollama is the required MVP inference backend. The app detects whether its local service is reachable, guides installation when absent, offers a recommended chat model and embedding model, tests both, streams generation, and supports cancellation. No cloud inference is used by default.

The rest of the app depends on a provider-neutral interface:

- list/check model availability;
- embed batches with cancellation;
- stream chat deltas with usage/error metadata;
- stop generation;
- report model capabilities and approximate resource needs.

## Model roles and profiles

| Profile | Chat role | Intended use |
|---|---|---|
| Light | 3B–4B quantized | commands and simple questions |
| Balanced | 7B–8B quantized | default RAG answers and summaries |
| Deep | 14B quantized | complex cross-document synthesis |

The embedding role is configured independently; `bge-m3` or `nomic-embed-text` are recommended starting points. Exact model tags remain configurable because availability changes.

The chat model has a second, small job: the **intent check**. Before local evidence is used, MacBrain asks the selected chat model whether the question is PERSONAL (depends on the user's own records) or GENERAL (general knowledge, how-to, news, advice). The request holds a fixed instruction, the question, and for a follow-up the previous question; never a note, title, or excerpt. It uses temperature 0, `num_predict` 4, and the chat's own context size and keep-alive, so Ollama does not reload the model between the check and the answer. It times out after 1.5 s; a cold, busy, or missing model gives no label and the rule-based relevance gate decides alone. The intent check runs beside meaning-based search, so a warm model adds little to the answer time. Measured intent-check latency on qwen3:8b, warm: median 137 ms, p90 161 ms, max 165 ms, no timeouts over 297 held-out asks (`heldout-v3-final`, f56698e); median 172 ms on the real-data eval (`T8final-8c6a441`). A cold model takes about 5 s to load, so the first question after a cold start falls back to the rule gate.

## Embedding models

`EmbeddingModelConfiguration` holds what each embedding model needs:

- **Task prefixes.** `nomic-embed-text` (v1 and v1.5) requires `search_document: ` before indexed passages and `search_query: ` before questions; Ollama sends input unchanged, so MacBrain adds them. Other models get none unless configured.
- **Stored dimensions.** For `nomic-embed-text`, `nomic-embed-text:v1.5`, and `nomic-embed-text:137m-v1.5-fp16`, MacBrain keeps the first 256 of the 768 output dimensions (Matryoshka representation learning) and re-normalizes them: a third of the memory for a small loss in retrieval quality. Other models keep their native size. A model that returns an unexpected size is stored whole under its own identifier.
- **Header.** Each chunk is embedded as prefix + one header line (title, date, source kind) + text.
- **Index identifier.** Model, prefix scheme, dimension scheme, header scheme, and storage format (`f32le-unit-v1`) form the identifier stored with every vector. Vector search only compares vectors under the query's identifier, and changing any part re-embeds the index in the background. Embedding coverage per source is shown in the source list.

Embedding requests go in batches of 32 chunks; failures retry with exponential backoff (2 s doubling to 60 s, 5 attempts, fewer on timeouts), a batch that keeps failing is split to set aside only the chunk the model cannot embed, and a set-aside chunk is retried after an hour, doubling to a day. Folder sources share a budget of 150,000 embedded chunks in priority order; the rest stay searchable by keyword. Measured: before the fix the live index had 1.4% of live chunks embedded (58/4,230; first reading 190/4,367 = 4.4%, Mail, Contacts, Messages and Photos at 0%). After it, the backfill embedded 4,232/4,232 chunks of a copy in 163 s with 0 set aside (`INTEG2prep-1ee1f71`), and the real relaunch reached 100% on every source, 214,588/214,588 chunks (`relaunch-20261223`); after the re-sync that skips Git-ignored files, 204,352/204,352 (`relaunch2-20261223`); after the Messages window re-chunk (chunker version 201, Messages only), 207,913/207,913 on the live index, in under a minute and with no other vector rewritten.

Vector search holds 16-bit vectors in memory under a 512 MB cap (raise or lower it with `defaults write com.macbrain.app MacBrain.VectorIndex.memoryLimitMB <MB>`). At 256 dimensions one vector costs 536 bytes. Measured (Task 6 benchmarks, synthetic vectors, warm): top-16 median 8.1 ms at 50,000×768, 13.0 ms at 100,000×256, 46.8 ms at 560,000×256 (282 MB); query embedding 13–15 ms warm. A cold load from SQLite takes about 116 ms at 100,000 vectors and 2.3–4.7 s at 500,000, during which a question gets keyword results only. The `make test` benchmark asserts 150 ms.

## Model digests

A model name can start to mean other weights after an `ollama pull`. MacBrain reads the digests of the installed models from Ollama's local model list when it starts, before it answers from or stores into the response cache, and at the start of every indexing pass.

- The first digest seen for a model is only recorded.
- When the digest of the selected chat or embedding model changes, a notice says so until it is dismissed.
- Cached answers are keyed on both digests, so an answer of another version is not replayed.
- The digest of the embedding model is stored in the database beside the vectors. When it changes, the vectors are deleted and the whole index is embedded again, once. An index without a recorded digest (built before digests were recorded) keeps its vectors.
- When Ollama does not answer, the last known digests stay in use and nothing changes.

## Hardware policy

The primary target is an Apple-silicon Mac with 24 GB unified memory. The app considers macOS, GPU, CPU, neural engine, Xcode, other apps, model weights, KV cache, embeddings, and context as one shared budget. It should recommend the balanced profile by default, warn before selecting a potentially oversized model, cap evidence and conversation context, and unload idle models where supported.

Memory pressure or slow generation must produce a clear recommendation: reduce model size, shorten context, stop another generation, or close competing workloads. Search-only mode remains available when generation cannot start.

## Prompt and streaming contract

Prompts contain system instructions, the local date (ISO and human-readable), weekday and time, the user query, bounded conversation history, authorized live context labelled as user-provided, and evidence with stable citation IDs. The answerer must distinguish evidence from inference and state when evidence is missing or conflicting; when the excerpts do not contain the answer it replies `NOT_IN_SOURCES`, which MacBrain turns into a fixed not-found sentence with the closest matches. UI state handles partial output, cancellation, timeout, provider failure, and retry without duplicating messages.

`PromptBudgetPolicy` fixes the budget: `num_ctx` 8,192 tokens, `num_predict` 1,024 for the answer, 512 tokens of headroom for the estimate's error, at most 6 evidence items and 8 history messages. Token counts are estimated from text density (digits, non-Latin scripts, and identifiers count more per character). Requests set `truncate: false` and `shift: false`, so an overflowing prompt fails visibly instead of Ollama silently dropping its start. The streaming watchdog is progress-based: a long answer that keeps producing tokens is not cut off. An answer that stops at the length limit carries a note and is not cached.

A grounded answer is held back until it is checked. Each cited sentence is checked against the blocks it cites (web addresses, email addresses, dates, identifiers, numbers, capitalized names, and that each cited ID is a block's). An answer that fails, or cites nothing, gets one corrective request naming the unsupported claims and unknown IDs; if that fails too, or the corrective request does not fit the context window, its supported lines are kept, or one sentence and the closest sources are shown instead. Earlier assistant answers reach the model without their citation markers. The check logs counts and claim kinds only, never answer or excerpt text.

## Setup and recovery

Missing Ollama, missing models, incompatible model responses, connection refusal, timeout, cancellation, and memory pressure are separate actionable states. Setup must never block browsing existing indexed sources. A provider failure cannot corrupt conversations or indexing state.

## Future backends

Bundled MLX, MLX-LM, or `llama.cpp` may later implement the same provider contract for a zero-dependency experience. Model download, licensing, packaging, signing, hardware compatibility, and upgrade behavior must be solved before promotion from roadmap to MVP scope.
