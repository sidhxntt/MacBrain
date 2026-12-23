# Retrieval, citations, and memory

## Evidence pipeline

`HybridEvidenceRetriever` accepts an authorized query scope and gathers lexical (BM25F) and semantic (vector) candidates together for every evidence search, scoped or not, with eligibility applied to both lists. It fuses them by reciprocal rank fusion (`k` = 60) and keeps raw BM25 and cosine scores on each candidate. It can fall back to lexical search, drops vector matches below cosine 0.45, removes near-duplicate passages (such as quoted mail threads), keeps at most 2 whole chunks per document, and passes candidates to the relevance gate. Candidate generation is federated by connector kind when more than one kind is in scope: each kind also gets its own top-16 vector list from the same vector pass, and each kind holding at most 10% of the scope (at most 25% together) its own top-16 keyword list; a kind's list is fused only when it adds a chunk the global lists missed, so mail, code-folder and browser chunks cannot crowd a small source out of the candidates. Meaning search starts first and scores beside the keyword lists. In the hybrid evidence each document takes one slot before any second chunk and leads with its strongest chunk; bulk kinds (mail, folder, Git, browser) keep at most 3 of 6 slots while competitive chunks of other kinds wait, unless a bulk chunk is the only confident one; and bulk mails that share a title and sender (a recurring digest) hold at most 2 slots. For a question with a date and a topic, records dated in the range are moved ahead only when they match the topic, at most 2 per kind and 3 in all ahead of the fused top 3; a question that is only a date keeps the earlier dated ordering. The federated lists and the documents-first order apply to the hybrid search only; the keyword stage that the relevance gate reads keeps its global lists. Graph expansion is off by default. `ContextAttachment` and eligible conversation turns are added only within the prompt budget; attached context never takes part in search.

## Intent check and relevance gate

A local chat-model request labels each evidence-search question PERSONAL or GENERAL (`OllamaQuestionIntentClassifier`: question and previous question only, temperature 0, one word, 1.5 s timeout). The label steers `EvidenceAcceptancePolicy`:

| Label | What may reach the model |
|---|---|
| Personal | Evidence passing the personal keyword rules, a meaning match at cosine ≥ 0.60 (with a person filter when people are named), or a candidate tied to the user's record. Nothing passes → fixed not-found reply. |
| General | Only evidence tied to the user's own record: an identifier, the record's title, a named person, the user's own dates. A shared topic or closeness in meaning is not enough. |
| None (timeout, error, named source, follow-up to a cited answer, typed-route fallback) | The rule gate alone: strong keyword matches, meaning for personal or scoped questions, and a strict tier (cosine ≥ 0.70 plus a distinctive word) for definite-noun lookups. |

While meaning-based search is still being prepared for some items, a personal question with nothing accepted says so instead of "not found". The retrieval trace records the label, its latency, and whether the classifier, the fallback, or the rules decided.

Held-out v3 (`heldout-v3-final`: 300 synthetic questions, never fed back, measured once at f56698e with real nomic-embed-text vectors): general-question leaks 5/130 (3.8%), generic-"I" leaks 1/20, personal recall 103/120 (0.86). Both targets are met. The earlier v2 set (measured 3 times, aggregate feedback only) gave 4/130 leaks and 100/120 recall at 8c6a441, the Task 8 merge. Held-out v1 at the final head (63e5c92): 2/130 leaks and 5/20 generic-"I" leaks with the same IDs as its 8c6a441 reference, personal recall 101/120 against 102/120 (two date-relative rows lost and one gained after the round-2 fusion and dated-record changes).

## Typed connector queries

Date, person, and status questions are routed by `StructuredQueryRouter` to typed operations with named arguments over stored connector fields: `events(in:attendee:)`, `mail(from:to:in:)`, `messages(from:in:)`, `reminders(status:dueIn:)`, `notes(modifiedIn:folder:)`, each listing, counting, or ordering (newest, oldest, next). `DatePhraseResolver` turns "today", "next week", "last Friday", month names, "since June", "between X and Y" into a range using an injected clock, calendar, and time zone. Nouns alone pick the connector ("meetings" → Calendar, "texted" → Messages, "todo" → Reminders). Results render with their items as sources; an empty result falls back to evidence search; eligibility and scope apply as on every other path.

## Follow-ups

A follow-up always runs fresh retrieval for the earlier question plus the new one; its own new words are searched as a separately weighted list. At most 2 chunks the previous answer cited may be carried over, after the fresh ones. Model output is never evidence, and a self-contained question in a conversation is not treated as a follow-up.

Every `RetrievalEvidence` carries a stable citation identifier plus title, source type, location, date, excerpt, score, and available offset/page metadata. `CitationValidator` requires a rendered reference to resolve to accepted evidence. Search-only stops at this point: a user can inspect local evidence without asking a model to summarize it.

`CitationSupportCheck` goes further: in each sentence or bullet that carries a citation, web addresses and file names, email addresses, dates with a day number (normalized across formats), identifiers (words mixing letters and digits, `#` numbers, joined digit groups), numbers, and capitalized names must appear, normalized, in the cited block or blocks as the prompt showed them; a sentence's first word, words after a colon, dash, bracket or quote, and common words are not names. Citing an ID no block has (`[Q3]`, `[S#]` beyond the evidence count) also fails the sentence. A cited answer that fails is asked for once more with an instruction naming the unsupported claims and unknown IDs, then replaced by the evidence fallback; an uncited answer goes straight to the fallback. Every earlier assistant answer is sent as history with its citation markers removed, so an old ID cannot be copied into a new answer. When a question about the user's own data has no accepted evidence, the reply is deterministic, with no model call: limited to named or selected sources, it names them (up to three); otherwise it says nothing was found in the connected sources. It is never cached. Typed connector queries keep their own "nothing found" texts.

## Grounded generation

`StreamingChatResponder` gives the local provider structured instructions, today's local date, weekday and time, a question, bounded evidence, and authorized context—not a database dump. The budget is `num_ctx` 8,192 with 1,024 answer tokens and 512 of headroom; history is cut by estimated tokens, and Ollama is told not to truncate. It streams deltas under a progress-based watchdog, supports cancellation/retry, and keeps a generation failure distinct from a completed response. The prompt asks the model to mark missing/conflicting support as uncertainty and to reply `NOT_IN_SOURCES` when the excerpts lack the answer, which becomes a fixed not-found sentence with the closest matches. The UI displays citation cards beside the answer.

## Response cache

`ResponseCacheKey` includes `pipelineVersion` (bumped with every retrieval, prompt, or chat-option change), the chat model, the embedding index identifier, the source revision, the local day, and the time zone. `ResponseCachePolicy` never caches date-dependent questions, follow-ups, questions with attached context, live or file routes, not-found replies, evidence fallbacks, or answers cut at the length limit, nor an answer the rule gate decided only because the intent check gave no label.

This is evidence-aware generation, not proof that every generated sentence is correct. Source cards and opening the original material remain the final audit path.

## Memories are not evidence

`LocalMemoryRepository` and `MemoryStore` represent explicit, durable user-managed information. Users can inspect, edit, export, delete, or forget it. Memory records and indexed source records use different models and UI semantics: a memory may provide helpful continuity, but it cannot masquerade as a cited document. Removing a source removes its evidence eligibility; forgetting a memory removes it from memory use.
