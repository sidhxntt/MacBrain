# Notch Brain — Project Requirements Document

## 1. Product summary

Notch Brain is a native macOS application that provides a Claude Code-style AI sidebar available system-wide beside any application.

Product promise:

> Your Mac remembers. Ask from the sidebar.

The app is not primarily a generic chatbot or a notch utility. It is a local-first AI memory and work assistant that can retrieve information from the user's Mac, understand the user's current context, answer with evidence, and help perform follow-up actions.

The original notch concept has been replaced by a persistent, edge-attached sidebar inspired by the Claude Code panel inside VS Code.

## 2. Target users

- Developers working across multiple repositories, terminals, and documentation sources.
- Knowledge workers who need to recall decisions, emails, notes, and documents.
- Privacy-conscious users who want local AI and do not want their personal/work data sent to the cloud.

The first release should prioritize developers and knowledge workers rather than attempting to support every macOS user.

## 3. Core user experience

1. The user opens the sidebar using a global keyboard shortcut or an edge gesture.
2. A narrow panel slides in from the right or left edge of the screen.
3. The user asks a question by typing or dictation.
4. The app searches the local knowledge index and relevant live context.
5. Ollama or another local inference backend generates a concise answer.
6. The answer streams into the sidebar.
7. The answer includes clickable source citations.
8. The user can ask follow-up questions, open sources, copy the answer, save a memory, or perform an action.

The panel should remain compact for quick questions and expand into a larger workspace for long answers, source inspection, or multi-step tasks.

## 4. Core capabilities

### 4.1 System-wide sidebar

- Native macOS sidebar attached to a screen edge.
- Available above other applications.
- Global keyboard shortcut.
- Optional edge-hover or edge-gesture activation.
- Resizable width.
- Compact and expanded modes.
- Support for multiple displays and display changes.
- Correct focus, keyboard navigation, and dismissal behavior.
- Optional persistence while the user works.

### 4.2 Chat and conversation

- Streaming responses.
- Follow-up questions with conversation context.
- Conversation history stored locally.
- Copy, retry, stop generation, and clear conversation actions.
- Short answers by default with an option to expand.
- Explicit uncertainty when evidence is weak.
- Search-only mode that shows matching sources without generating an answer.

### 4.3 Local knowledge retrieval

The app should support a full local index of:

- Markdown and plain-text files.
- Obsidian vaults.
- PDFs and documents.
- Apple Notes.
- Git repositories.
- Git commit history.
- Selected local folders.
- Clipboard history, where enabled.
- Screenshots and OCR text, where enabled.
- Email, preferably in a later phase.
- Calendar and reminders, preferably as later action/context integrations.

The user must be able to choose which sources and folders are indexed.

Answer-accuracy requirements for the retrieval path:

- Keyword and meaning-based search run together for every evidence search, and an exact name, identifier, or title still ranks first.
- A general question ("What is Kubernetes?") is answered without the user's local content, even when a local note shares its topic.
- A personal question phrased without "my" ("When is the dentist?") still searches the user's data; when nothing is found it says so instead of answering from general knowledge.
- Date, person, and status questions ("meetings next week", "emails from Sam", "overdue reminders", "newest note") are answered from the connectors' stored fields, not by keyword luck.
- Follow-ups search afresh for the earlier question plus the new one; a model's earlier answer is never used as evidence.
- The prompt carries the local date, so "tomorrow" and "last Friday" resolve to the right days.
- Index-format upgrades (chunking, embeddings) re-index by themselves after an update; the user never deletes files.
- Accuracy is measured on the user's own data with an opt-in harness whose questions and results never leave the Mac (see `eval/README.md`).

### 4.4 Citations and evidence

Every knowledge-backed answer should show source chips or cards containing, where available:

- Source name.
- Source type.
- File path, note title, email sender, or repository.
- Date.
- Relevant excerpt.
- Match or confidence information.
- Action to open the original source in its native application.

Example:

> The client approved the annual plan on March 14.

Sources:

- Email — Sarah Chen — Mar 14
- Project brief — `Projects/Acme/plan.md`

The assistant should not present unsupported claims as fact.

Each cited sentence is checked against the source blocks it cites: its web addresses, email addresses, dates, identifiers, numbers, and capitalized names must appear there, and every ID it cites must be a block's. A cited answer that fails is regenerated once with the unsupported claims named, and otherwise replaced by the evidence excerpts. When a question about the user's own data finds no accepted evidence, the reply is a fixed "couldn't find" sentence, without a model call, that names the sources when the question was limited to them.

### 4.5 Current-context awareness

The app should progressively support:

- Currently selected text.
- Clipboard content.
- Active application.
- Current window title.
- Current Git repository and branch.
- Current file in supported editors.
- Terminal output copied by the user.
- Screenshot or visible-screen context, subject to explicit permission.

Example behaviors:

- In a browser: summarize the page or compare it with local notes.
- In Xcode or VS Code: explain the current file using repository context.
- In Mail: summarize a thread and find related decisions.
- In Terminal: diagnose copied error output.
- In Finder: explain or organize selected files.

### 4.6 Memory controls

The user should be able to explicitly manage durable memories:

- “Remember that the client prefers weekly updates.”
- “Save this as a project decision.”
- “Forget what you stored about this.”
- “Show me everything you remember about Project Atlas.”

Required controls:

- Inspect memories.
- Edit memories.
- Delete individual memories.
- Delete all memories.
- Export memories.
- Clearly distinguish indexed source content from assistant-created memories.

### 4.7 Actions

Later versions may support:

- Create a reminder.
- Add a calendar event.
- Save a note.
- Draft an email.
- Create a GitHub issue.
- Open a source file.
- Generate a meeting brief.
- Turn an answer into a task list.
- Run a coding-agent task.

Actions that modify external data must use a confirmation card. Read-only actions can be immediate.

## 5. Example queries

- “What did we decide about the launch date?”
- “Find the email where the client mentioned the budget.”
- “Summarize all open issues in this repository.”
- “What was the conclusion from yesterday’s meeting?”
- “Have I discussed this person before?”
- “Which document contains the API requirements?”
- “Compare the latest proposal with the previous one.”
- “What tasks did I promise to finish this week?”
- “Explain this code using the project documentation.”
- “Draft a response based on the previous conversation.”

## 6. Recommended MVP scope

The MVP should include:

- Native edge-attached sidebar.
- Global shortcut.
- Streaming local chat.
- Ollama integration.
- Markdown, plain-text, PDF, and selected-folder indexing.
- Git repository indexing and basic repository detection.
- SQLite metadata storage.
- Full-text search and vector search.
- Hybrid retrieval.
- Source citations and source opening.
- Clipboard and selected-text context.
- Local conversation history.
- Basic memory save and forget commands.
- Local-only privacy defaults.

Defer email, screenshots, calendar actions, reminders, and autonomous coding actions until the core retrieval experience is reliable.

## 7. Non-goals for the first release

- Building a general-purpose operating-system agent.
- Supporting every email provider initially.
- Automatically indexing the entire Mac without user consent.
- Sending personal data to a hosted model by default.
- Building a large suite of generic notch widgets.
- Replacing a full IDE or terminal.
- Fine-tuning custom language models.

## 8. Hardware assumptions

Primary development machine:

- MacBook Pro.
- Apple M5 Pro chip.
- 24 GB unified memory.
- 1 TB SSD.

Unified memory must be treated as a first-class constraint. macOS, the GPU, CPU, neural engine, Xcode, browser, the sidebar, the model, and the model context all share the same 24 GB pool.

Recommended local model strategy:

- Default chat model: quantized 7B–8B model.
- Optional advanced model: 14B, usable when memory pressure is low.
- Avoid requiring 32B+ models initially.
- Embedding model: `bge-m3` or `nomic-embed-text`.

Approximate profiles:

| Profile | Model | Purpose |
|---|---|---|
| Light | 3B–4B | Intent detection and simple commands |
| Balanced | 7B–8B | Default RAG questions and summaries |
| Deep | 14B | Complex cross-document synthesis |

The application should:

- Detect available memory.
- Recommend compatible models.
- Monitor memory pressure.
- Unload idle models where possible.
- Limit retrieved context size.
- Warn users when a model may be slow.
- Keep embedding and chat models separately configurable.

## 9. Ollama and inference strategy

### Initial approach

The MVP may require Ollama. The app should detect whether Ollama is installed and provide guided setup:

1. Detect missing Ollama.
2. Explain why it is needed.
3. Guide or automate installation where appropriate.
4. Offer one-click download of a recommended chat model.
5. Offer one-click download of an embedding model.
6. Test the local connection.

### Long-term approach

Support both:

- Bundled local inference using MLX, MLX-LM, or `llama.cpp` for a zero-dependency experience.
- Optional Ollama backend for power users and flexible model selection.

The inference interface must be abstracted so replacing Ollama does not require rewriting the sidebar or retrieval layers.

## 10. Recommended technology stack

### macOS application

- Swift.
- SwiftUI for the UI.
- AppKit for system-level window and panel behavior.
- `NSPanel` or borderless `NSWindow` for the sidebar.
- `NSWorkspace` for active-application detection.
- macOS Accessibility APIs for selected text and application context.
- `NSEvent` for global shortcuts.
- Keychain for secrets and provider settings.
- FSEvents or filesystem watchers for incremental indexing.
- PDFKit for PDFs.
- Vision framework for OCR in a later phase.

SwiftUI should own the visual interface, while AppKit should handle edge attachment, always-on-top behavior, focus, resizing, multiple displays, and window lifecycle.

### Local AI

- Ollama initially.
- Local HTTP API with streaming responses.
- User-selectable chat models.
- User-selectable embedding models.
- Optional MLX or `llama.cpp` backend later.

### Storage and retrieval

- SQLite for metadata, conversations, memories, documents, chunks, and indexing state.
- SQLite FTS5 for keyword search.
- Vector similarity without a third-party extension: normalized Float32 vectors in SQLite, searched from an in-memory 16-bit matrix with Accelerate (`nomic-embed-text` truncated to 256 of 768 dimensions).
- Hybrid retrieval using keyword (field-weighted BM25) and vector results, fused by reciprocal rank fusion.
- A local intent check and relevance gate before any local evidence reaches the model.
- Optional reranking for difficult queries (not yet built).
- Incremental indexing with file hashes and modification timestamps.
- Stale-source pruning when files are deleted or moved.

### Source connectors

- Native Swift file and Markdown connector.
- PDFKit connector.
- Git CLI or Swift Git library.
- Apple Notes through AppleScript/JXA or available macOS automation APIs.
- Apple Mail through its local store (Envelope Index plus full `.emlx` bodies; Full Disk Access). IMAP is not planned.
- Clipboard via `NSPasteboard`.
- Screenshot/OCR through Screen Capture and Vision APIs in a later phase.

## 11. Suggested architecture

```text
Swift macOS application
├── SidebarPanel
├── ChatView
├── SourceCitationView
├── AppContextManager
├── PermissionManager
├── GlobalShortcutManager
└── LocalServiceClient

Local service
├── IndexCoordinator
├── SourceConnectors
│   ├── Files
│   ├── Markdown
│   ├── PDFs
│   ├── Git
│   ├── Apple Notes
│   └── Email
├── Chunker
├── EmbeddingProvider
├── HybridSearch
├── MemoryStore
├── ContextAssembler
└── OllamaClient

Local data
├── SQLite metadata database
├── FTS5 keyword index
├── Vector index
├── Conversation history
└── User-managed memory store
```

The sidebar UI must be decoupled from the RAG engine. The RAG engine should be replaceable or reusable through a local API, CLI, or MCP interface.

## 12. Potential reuse

Evaluate reusing or integrating [local-rag](https://github.com/sebastianhutter/local-rag) as the indexing and retrieval foundation. It already supports local Ollama embeddings, SQLite, hybrid search, Obsidian, email, code repositories, documents, and MCP tools.

If reused, Notch Brain should provide the system-level sidebar, conversation orchestration, live context, citations, memory controls, and product-quality macOS experience on top.

Do not tightly couple the UI to local-rag internals; use a stable local interface.

## 13. Privacy and security requirements

- Local-only operation by default.
- No user-data backend required.
- No cloud model calls unless explicitly enabled.
- Explicit source and folder permissions.
- User-configurable exclusions for secrets, credentials, build folders, and private directories.
- Keychain storage for tokens and provider settings.
- Clear explanation of every macOS permission requested.
- Search and memory deletion controls.
- Export controls.
- No silent indexing of the entire home directory.
- Confirmation before any action that modifies user data or external services.

## 14. Performance requirements

- Sidebar should open quickly and feel immediate even when the model is cold.
- Search should return initial sources before full answer generation where possible.
- Answers should stream progressively.
- Indexing must run in the background without freezing the UI.
- Indexing should be incremental rather than repeatedly processing entire sources.
- Model and memory pressure should be visible but unobtrusive.
- The app should degrade gracefully when Ollama is unavailable or a model cannot fit in memory.
- The intent check in front of the relevance gate should add at most 0.5 s at the median; it times out after 1.5 s and the rule gate decides alone.
- A connector sync fails only when it stops making progress (120 s without a heartbeat), not because a large source takes long.

## 15. Error handling

The app must handle:

- Ollama not installed.
- Ollama running but unavailable.
- Missing chat or embedding model.
- Insufficient memory.
- Permission denied for a source.
- Corrupt or unsupported document.
- Deleted or moved source.
- Empty or low-confidence search results.
- Model timeout or generation failure.
- Index corruption or migration failure.

Errors should be actionable and explain how the user can recover.

## 16. Estimated complexity

Complexity ratings:

- Sidebar UI and system window behavior: 5/10.
- Ollama integration: 4/10.
- Basic local RAG: 6/10.
- High-quality retrieval and citations: 8/10.
- Notes, email, and repository connectors: 8/10.
- Active-app and screen context: 9/10.
- macOS permissions, privacy, packaging, and multi-monitor behavior: 8/10.
- Production reliability and performance: 9/10.

Overall:

- Prototype: 5/10.
- Useful MVP: 7/10.
- Polished reliable product: 8/10.
- Full “understands everything on my Mac and can act” vision: 9/10.

Estimated effort:

- Prototype: 1–2 weeks.
- MVP: 4–8 weeks.
- Strong beta: 3–5 months.
- Polished product: 6–12 months.

## 17. Product positioning

Primary positioning:

> A private AI sidebar for everything you know and everything you’re doing.

Alternative descriptions:

- “Ask your Mac what you already know.”
- “The fastest way to retrieve and act on everything your Mac has seen.”
- “Your local work memory, always beside you.”

The durable differentiator is the combination of local memory, high-quality citations, current-screen context, Ollama-powered synthesis, and a system-level sidebar—not the sidebar alone.

## 18. Existing-product context

Products found during research include:

- [Nomi](https://github.com/rishabhcli/nomi): closest conceptual match; notch-native local knowledge assistant using Supermemory Local and Ollama, but very early-stage.
- [Notchi](https://github.com/cyrus-cai/notchi): polished notch AI utility that supports Ollama endpoints, notes, reminders, clipboard, screenshots, and coding agents, but does not appear to provide the complete cross-source RAG memory product described here.
- [Ultramemory](https://mac-ultramemory.com/): local memory across email, Slack, files, and screenshots with citations, but not primarily a sidebar product.
- [SecondBrain](https://openintelligence-labs.github.io/secondbrain-docs/): local memory daemon with vector search, BM25, knowledge graph, and MCP, but infrastructure rather than a polished sidebar.
- [Omodo](https://omodo.app/): local/private assistant across email, files, notes, and calendar, but not centered on the proposed sidebar UX.

The opportunity remains to combine these capabilities into a mature, native, sidebar-first product.

## 19. Definition of success

The MVP is successful if a user can:

1. Open the sidebar from any Mac application.
2. Ask a question about their local knowledge.
3. Receive a useful answer within a reasonable time.
4. See exactly which sources support the answer.
5. Open those sources directly.
6. Ask a follow-up question.
7. Add or remove a durable memory.
8. Use the product without sending data to the cloud.

Answer accuracy is tracked on the user's own questions with `make eval` (hit@6, hit@16, MRR, evidence hit, answer correctness, and leak failures for general questions), and the relevance gate on a held-out question set the implementation was never tuned against (general-question leak rate at most 5%, personal-question recall at least 0.75).

Measured on 55 real-data questions (silver ground truth written by Claude from the user's own data with the user's authorisation, revised by Claude on 2026-12-28; the user has not reviewed it), qwen3:8b with nomic-embed-text. **At full scale**, on the relaunched real index (`relaunch2-20261223`: 15 sources, 207,651 chunks, all embedded), the final head answers **47/55 (85%)** correctly in two runs (`SCALEfix5-53f708c` and `SCALEfix5-r2-53f708c`, the same 8 wrong in both; 47/55 by the model alone, 2 and 3 excerpt fallbacks). Counting only citations of the expected item it is 43/55 (78%) in both. Retrieval: hit@6 32/35, hit@16 32/35, MRR 0.76, evidence hit 34/37. Citations supported are 34/34 and 33/34, and there were 0 leak failures. This is the figure to expect in production. The eval also credits an answer that cites another item holding every expected fact (for example the same fact in a mail rather than in the expected Messages day); 4 of the 47 are credited that way. The round-4 head scored 46/55 (42/55 by the expected-item rule) in six runs on the earlier eval file (`SCALEfix4-38508c2`, `VER-H1`, `VER-H2`). Against it, round 5 gained 4 and lost 3: 2 gains come from product changes (a short leading note or Messages day shown whole; "which contact" scoped to Contacts) and 2 from the eval-file edits, and the 3 losses (two follow-ups that now fall back, one Notes lookup) are product-side. Earlier full-scale heads: 33/55 (`SCALEderive-ff9a8d6`, round 1), 36/55 (`SCALEfix2-63e5c92`, round 2), 42/55 (`SCALEfix3-d6a9a4b`, round 3). In interleaved A/B runs the round-4 code had a median latency of 3.6–4.1 s against 4.4–4.7 s for the round-2 code, at the same Ollama throughput; the earlier recorded rises were the run environment. The old code on the pre-relaunch production index scored 26/55 (47%, `BASELINEscale-7eab9bb`, keyword search only because that index held almost no vectors). On the small pre-relaunch snapshot (4,232 chunks), answer correct went from 28/55 (51%) at the baseline (`BASELINE-7eab9bb`) to 43/55 (78%) at `FINALsnap-f56698e` (hit@6 25/32 → 32/35, MRR 0.75 → 0.90, 0 leak failures in both); the final head gives 39/55 there, mostly because the eval's Messages targets now point at the full index's day documents. An earlier relaunch run (`FINALrelaunch-f56698e`, 21/55) was invalid because the Code folder source indexed the eval files themselves; the folder connector now skips files Git ignores. See `docs/plans/2026-12-20-answer-accuracy-report.md`, section "Final verification and round 5".

Held-out v3 (`heldout-v3-final`: 300 synthetic questions, never fed back, measured once at f56698e with real nomic-embed-text vectors): general-question leaks 5/130 (3.8%), generic-"I" leaks 1/20, personal recall 103/120 (0.86). Both targets are met. The earlier v2 set (measured 3 times, aggregate feedback only) gave 4/130 leaks and 100/120 recall at 8c6a441, the Task 8 merge. Held-out v1 and v2 at the final head (53f708c) match the round-4 head row for row: v1 2/130 leaks, 5/20 generic-"I", recall 101/120; v2 4/130, 1/20, 98/120. **The unseen v4 set fails its leak targets.** v4 (round 5, run once per commit) asks 150 general and 120 personal questions over 184 real documents from the live index, most general questions sharing a topic with one of them. At 53f708c general-question leaks are 19/130 (14.6%, target ≤5%) and generic-"I" 8/20, with personal recall 101/120 (0.84); f56698e leaks on exactly the same rows, so this is a property of the intent check since Task 8, not of the scale rounds. Most leaks are general questions the intent check labels personal (Hinglish, fragments and generic-"I" phrasings most often).

The decisive product test is:

> The user asks, “What did we decide about the onboarding flow?”, and receives a concise, accurate answer with links to the exact note, email, and code discussion.

