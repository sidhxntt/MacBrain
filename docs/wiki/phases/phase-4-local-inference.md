# Phase 4: local inference

## Problem

A local-first app needs model discovery, setup, streamed answers, cancellation, and useful recovery behavior without silently sending personal data to a hosted fallback.

## Treatment

`InferenceProvider` abstracts the provider surface: status, streamed chat, embeddings, model pull, and unload. `OllamaProvider` is the only implementation. It wraps `OllamaClient`, which speaks the Ollama HTTP protocol on `127.0.0.1:11434`. There is no hosted model and no hosted fallback.

- **Setup.** `InferenceStore` and `OllamaSetupView` show four states: checking, Ollama not reachable (with a link to download Ollama), Ollama reachable but failing (with its error), and ready. "Not reachable" covers both "not installed" and "not running"; the app cannot tell them apart. When ready, setup lists missing recommended models (`qwen3:8b` for chat, `nomic-embed-text` for embeddings) with a Download button and progress. Download can be cancelled.
- **Model roles.** Chat and embedding pickers are split by model name. A saved choice that is missing, or a chat choice that is really an embedding model, is replaced with the recommended model or the first one installed. Choices are kept in UserDefaults. Models over 12 GB get a memory warning. An "Unload idle chat model" button releases the chat model.
- **Requests.** Chat runs at temperature 0.2 with reasoning off (`think: false`) and keeps the model loaded for 30 minutes. Interactive requests time out after 30 s and the first token after 60 s. Transient failures retry twice, 250 ms apart. Indexing embeds do not retry inside the client; the indexing jobs own that policy.
- **Prompt bounds.** `PromptBudgetPolicy` fits each prompt to an 8,192-token window with 1,024 tokens for the answer. Ollama is told not to truncate or shift the prompt, so an over-long prompt fails with HTTP 400 instead of silently losing its start. The responder then retries once with a smaller prompt.
- **Streaming and cancellation.** Tokens stream from Ollama to the responder. Stopping a question (`ChatStore.cancelSending`) cancels the running task and the stream.
- **When the model is unavailable.** `StreamingChatResponder` checks provider status (8 s limit) before answering. If the model is not ready, it says so and names the closest sources keyword search found. With no evidence, it gives a scoped "not found" reply or asks the user to check Ollama in Settings.

## Later changes

- The answer-accuracy work changed how answers reach the screen. Only answers with no local evidence still stream token by token. A grounded answer is held back until `CitationSupportCheck` confirms each cited sentence. A failing or uncited answer gets one corrective request; then its supported lines are kept, or one sentence and the closest sources are shown instead. See [Answer with citations](../architecture.md#answer-with-citations).
- Embeddings now feed hybrid retrieval (keywords plus vectors). A vector search that times out falls back to keywords. See [Retrieve, rerank, and the relevance gate](../architecture.md#retrieve-rerank-and-the-relevance-gate).
- Greetings, thanks and "who are you?" are answered without the model.
- The intent check (PERSONAL or GENERAL) asks the same chat model through `OllamaClient.chatOnce`, with a 1.5 s limit. It does not go through `InferenceProvider`, so a second backend would not cover it.
- Models are chosen by Ollama tag. A changed digest shows a notice, and for the embedding model re-embeds the index. The PRD's bundled backend (MLX or `llama.cpp`) is not built. See [Layer 1: Model and gateway](../architecture.md#layer-1-model-and-gateway) and [Layer 5: Context engineering and orchestration](../architecture.md#layer-5-context-engineering-and-orchestration) for timeouts and fallbacks.

## Verification and boundary

Six test classes cover this layer, 90 tests in all, of which 6 run only with a local Ollama:

- `OllamaClientTests` (20): tag decoding, token order, first-token deadline, no thinking text, no prompt truncation, how an answer ended, context overflow, retries, timeouts, embedding bounds.
- `InferenceStoreTests` (4): runtime missing, required models ready, wrong-role chat model replaced, download progress.
- `OllamaSetupViewTests` (1): only checks the view builds for the missing-runtime state.
- `PromptBudgetPolicyTests` (29) and `StreamingChatResponderTests` (30): prompt fitting, held-back grounded answers, fallbacks, and cancelling a grounded answer.
- `OllamaLiveIntegrationTests` (6): skipped unless `MACBRAIN_LIVE_OLLAMA=1` and a local Ollama is running. They were not run for this page.

`ChatStoreTests` also checks that cancelling keeps the partial text. Installing Ollama and models, memory pressure, and model quality remain real-machine acceptance work. Answer quality is measured by `make eval` and `make eval-conversations`; see [Layer 9: Observability and evals](../architecture.md#layer-9-observability-and-evals) and [Development and verification](../development.md).
