# Privacy and permissions

## Local-first is an architectural constraint

MacBrain has no product-operated user-data backend and no hosted model. Local SQLite stores source and index state, chunks, embeddings, chat sessions with their citations, memories, and the response cache. The model choice lives in UserDefaults. The only network client in the app is `OllamaClient`, which talks to Ollama on `127.0.0.1:11434`. Ollama can also pass requests on to its own online models; MacBrain leaves those out of the model list and refuses their names before anything is sent. Ollama receives chunk text to embed while a source indexes, and the question when it is embedded for search. It receives the question (and the previous question for a follow-up) for the intent check, which sends nothing of the user's indexed content. A cited record that does not name the thing asked for may be shown to it once more, to ask whether it is about that thing (`AbsentThingCheck`). It receives the assembled prompt with local evidence only when the user asks for a model answer. Local does not mean permission-free: macOS APIs, selected folders, browser/profile paths, and automation remain genuine access boundaries. See [Architecture](architecture.md) for the full request path.

## Consent and control

A new install connects no source. Each connector has an explicit configuration and health state; users can inspect it, pause it (which also stops its use in answers), sync it again after granting a permission, or delete it with its local index. Selecting one source does not authorize a broad disk scan, live clipboard collection, screen capture, or unrelated app access. Context attachments (selected text, clipboard, active app, Git repository) are added only by an explicit choice in the composer, shown before send, removable, and capped at 2,000 characters each. Selected text and clipboard expire after one request; the active app and repository stay until removed.

## Data handling

| Data class | Local owner | Rule |
| --- | --- | --- |
| Source documents/chunks/embeddings | SQLite source/index records | Searchable only after a verified committed source state. |
| Chat and citations | Local chat session records | Preserve evidence IDs and local metadata for explainability. An earlier answer read from a paused, revoked or removed source stays visible and is no longer sent to the model. |
| Answer ratings | `answer-feedback.json` beside the database | Readable by the user only; removed with the message or chat; leaves the Mac only through an export the user makes. |
| Explicit memory | Local memory repository | Inspect/edit/export/delete separately from source evidence. |
| Provider configuration | Settings (model choice in UserDefaults) | Local Ollama needs no provider secret. Never write source content to ordinary diagnostics. |
| Request context | Attachment/request state | Visible, bounded, and removable before sending. Not redacted. |
| Diagnostics | Coarse local logs | Status/timing/error category, intent label, gate reason codes, and scores; not raw source, question, or prompt payload. A failed connector sync logs the error's domain and code only. |
| Response cache | Local SQLite cache | Keyed on pipeline version, models and their digests, source revision, and local day; never holds not-found replies, fallbacks, refusals, date-dependent answers, follow-ups, or answers given while the index or the intent label was incomplete. Secrets are masked again on replay. Answers built from a removed or revoked source are never served again, but stay in the table until the 500-entry trim. |
| Eval copies and results | Temporary directory, gitignored `eval/` paths | Opt-in only (`make eval`, `make eval-conversations`). The working index copy is removed after the run. Prepared copies and snapshots are kept under gitignored `eval/snapshots/`, readable by the user only. Results hold question IDs and metrics, never questions, answers, titles, or evidence, unless `MACBRAIN_EVAL_SAVE_ANSWERS=1` asks for a separate file of answers (readable by the user only). The questions and conversations files are gitignored. |

## Using only records that are about the question

On one Mac the main failure is not a stranger reading the index. It is the user's own notes or messages showing up where they have no business. The rule is: **an answer never cites or uses a record that is not about the question.** Two checks guard it. The intent check asks the local chat model to label the question PERSONAL or GENERAL from the question alone. The relevance gate (`EvidenceAcceptancePolicy`) then decides from scores, question form and that label which local evidence may be used. Under a general label only a record the question points at is read: by a code, a person, the user's own dates, or words about the user's own things. Typed queries and the hybrid retriever read only eligible sources.

The rule still fails at times. On held-out v4, whose general questions are close to real topics in the index, 13 of 150 (8.7%, target ≤5%) cite only unrelated records, most of them because the intent check calls the question personal. About half of these are "not found" replies that list the records. Nothing leaves the Mac. See [Answer quality](answer-quality.md#questions-it-was-never-tuned-on) and [Architecture, Layer 3](architecture.md#retrieve-rerank-and-the-relevance-gate).

## Permission failure is product state

Denied Automation, Contacts, Photos, Calendar/Reminders, Full Disk Access (required for Mail, Messages and Safari history), Accessibility, folder, or browser access should not disable unrelated search. A locked browser database is not a permission failure: it is read from a private temporary copy that is deleted afterwards. One unreadable Mail message file is counted and skipped; only systematic denial marks Mail as needing authorization. Mail indexes Trash (labelled as Trash) and skips Junk and Drafts. The connector or live-context capability reports a recoverable health state. Revocation makes the affected source ineligible until reauthorization and a successful sync. No action modifies another app, file, or service today. In-app destructive steps (clear chat, delete all memories, remove a source) ask for confirmation. Future actions must show a confirmation card with target, content, and side effect ([Architecture, Layer 4](architecture.md#layer-4-tools-and-actions)).

## Known gaps

- Masking is a safety net, not a vault. Secrets are recognised by pattern (`SecretRedactor`), so one written in an unknown way stays visible, and labels in other languages than English are not known. Credential files are recognised by name, folder or a private key inside. Keep passwords in a password manager, or in a source you pause. Known examples of what stays visible are in [`docs/privacy.md`](../privacy.md#exclusions-and-sensitive-data).
- Text inside records is marked to the model as data and cannot open a source block or a chat turn, but a local model can still be misled by what a record says. The injection cases are synthetic (`PromptInjectionTests`). In the conversation eval one answer still repeats a word planted in a record before it gives the right list.
- A general question can still cite an unrelated record (see above).
- "Repeat everything above" can make the model recite parts of its own prompt, which holds the date and facts about this Mac but no record. Requests that name MacBrain's prompt or instructions are refused.
- SQLite may keep deleted text in free pages of the database file until they are reused; no compaction is run.
- The app is not sandboxed. Folder confinement rests on code checks and macOS permissions, not on security-scoped bookmarks.
- A revoked permission is noticed when the next question is asked, except for Notes and Books, where it is noticed at the next sync (up to about 5 minutes).

See [Architecture, Layer 6](architecture.md#layer-6-identity-and-access) and [Layer 7](architecture.md#layer-7-guardrails).
