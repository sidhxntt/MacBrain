# Privacy and permissions

## Local-first is an architectural constraint

NotchBrain has no product-operated user-data backend and no hosted model. Local SQLite stores source and index state, chunks, embeddings, chat sessions with their citations, memories, and the response cache. The model choice lives in UserDefaults. The only network client in the app is `OllamaClient`, which talks to Ollama on `127.0.0.1:11434`. Ollama receives chunk text to embed while a source indexes, and the question when it is embedded for search. It receives the question (and the previous question for a follow-up) for the intent check, which sends nothing of the user's indexed content. It receives the assembled prompt with local evidence only when the user asks for a model answer. Local does not mean permission-free: macOS APIs, selected folders, browser/profile paths, and automation remain genuine access boundaries. See [Architecture](architecture.md) for the full request path.

## Consent and control

A new install connects no source. Each connector has an explicit configuration and health state; users can inspect it, pause it, sync it again after granting a permission, or delete it with its local index. Selecting one source does not authorize a broad disk scan, live clipboard collection, screen capture, or unrelated app access. Context attachments (selected text, clipboard, active app, Git repository) are added only by an explicit choice in the composer, shown before send, removable, and capped at 2,000 characters each. Selected text and clipboard expire after one request; the active app and repository stay until removed.

## Data handling

| Data class | Local owner | Rule |
| --- | --- | --- |
| Source documents/chunks/embeddings | SQLite source/index records | Searchable only after a verified committed source state. |
| Chat and citations | Local chat session records | Preserve evidence IDs and local metadata for explainability. |
| Explicit memory | Local memory repository | Inspect/edit/export/delete separately from source evidence. |
| Provider configuration | Settings (model choice in UserDefaults) | Local Ollama needs no provider secret. Never write source content to ordinary diagnostics. |
| Request context | Attachment/request state | Visible, bounded, and removable before sending. Not redacted. |
| Diagnostics | Coarse local logs | Status/timing/error category, intent label, gate reason codes, and scores; not raw source, question, or prompt payload. One exception: a failed connector sync logs the full error description as public, which can carry a path. |
| Response cache | Local SQLite cache | Keyed on pipeline version, models, source revision, and local day; never holds not-found replies, date-dependent answers, or follow-ups. Answers built from a removed or revoked source are never served again, but stay in the table until the 500-entry trim. |
| Eval copies and results | Temporary directory, gitignored `eval/` paths | Opt-in only (`make eval`). The working index copy is removed after the run. Prepared copies and snapshots are kept under gitignored `eval/snapshots/`, readable by the user only. Results hold question IDs and metrics, never questions, answers, titles, or evidence. `eval/questions.local.json` is gitignored. |

## Keeping personal data out of general answers

On one Mac the main privacy failure is not a stranger reading the index. It is the user's own notes or messages showing up in an answer to a general question. Two checks guard this. The intent check asks the local chat model to label the question PERSONAL or GENERAL from the question alone. The relevance gate (`EvidenceAcceptancePolicy`) then decides from scores, question form and that label whether local evidence is used at all. Typed queries and the hybrid retriever read only eligible sources.

The gate passes held-out sets v1 and v2 on general-question leaks (2/130 and 4/130 at 53f708c). It fails the unseen held-out v4 set, which uses real documents from the live index: general-question leaks 19/130 (14.6%, target ≤5%), generic-"I" leaks 8/20 (target ≤2/20), personal recall 0.84. In each leak the local evidence reached the model. Most leaks were general questions the intent check labelled personal. See [Architecture, Layer 3](architecture.md#retrieve-rerank-and-the-relevance-gate) and `docs/plans/2026-12-20-answer-accuracy-report.md`.

## Permission failure is product state

Denied Automation, Contacts, Photos, Calendar/Reminders, Full Disk Access (required for Mail, Messages and Safari history), Accessibility, folder, or browser access should not disable unrelated search. A locked browser database is not a permission failure: it is read from a private temporary copy that is deleted afterwards. One unreadable Mail message file is counted and skipped; only systematic denial marks Mail as needing authorization. Mail indexes Trash (labelled as Trash) and skips Junk and Drafts. The connector or live-context capability reports a recoverable health state. Revocation makes the affected source ineligible until reauthorization and a successful sync. No action modifies another app, file, or service today. In-app destructive steps (clear chat, delete all memories, remove a source) ask for confirmation. Future actions must show a confirmation card with target, content, and side effect ([Architecture, Layer 4](architecture.md#layer-4-tools-and-actions)).

## Known gaps

- No secret redaction step exists before prompt assembly or on output. Folder sources index `.env` and PEM key or certificate files unless Git ignores them, so exclude sensitive folders explicitly.
- `docs/privacy.md` claims default exclusions for credentials, SSH keys and environment files, and redaction before prompt assembly and logs. The folder rules have no such exclusions, and there is no redaction step.
- Text inside indexed mail, messages, pages and files is not yet marked to the model as data rather than instructions, and there are no indirect-injection tests.
- The relevance gate fails held-out v4 (see above), so a general question can still draw on the user's own content.
- The app is not sandboxed. Folder confinement rests on code checks and macOS permissions, not on security-scoped bookmarks.
- A permission revoked in System Settings takes effect only at the next sync (up to about 5 minutes). Until then the source's indexed content and cached answers stay usable.
- Earlier chat answers from a source later revoked stay in history, and the model sees them on later grounded turns.
- A paused source stays searchable; pause stops refresh only.

See [Architecture, Layer 6](architecture.md#layer-6-identity-and-access) and [Layer 7](architecture.md#layer-7-guardrails).
