# Privacy and permissions

## Local-first is an architectural constraint

NotchBrain has no product-operated user-data backend and no hosted model default. Local SQLite stores connected source state, chunks, embeddings, sessions, citations, settings, and memories. Ollama, on `127.0.0.1` only, receives an assembled local request only when the user invokes a model answer. The intent check that runs before retrieval results are used sends the question (and the previous question for a follow-up) and nothing of the user's indexed content. Local does not mean permission-free: macOS APIs, selected folders, browser/profile paths, and automation remain genuine access boundaries.

## Consent and control

A new install connects no source. Each connector has an explicit configuration and health state; users can inspect it, pause it, reauthorize it, or delete its local index. Selecting one source does not authorize a broad disk scan, live clipboard collection, screen capture, or unrelated app access. Context attachments are visible before send, bounded, removable, and next-request scoped by default.

## Data handling

| Data class | Local owner | Rule |
| --- | --- | --- |
| Source documents/chunks/embeddings | SQLite source/index records | Searchable only after a verified committed source state. |
| Chat and citations | Local chat session records | Preserve evidence IDs and local metadata for explainability. |
| Explicit memory | Local memory repository | Inspect/edit/export/delete separately from source evidence. |
| Provider configuration/secrets | Settings/secure-storage boundary | Never write secrets or source content to ordinary diagnostics. |
| Request context | Attachment/request state | Visible, bounded, redacted, and removable before sending. |
| Diagnostics | Coarse local logs | Status/timing/error category, intent label, gate reason codes, and scores; not raw source, question, or prompt payload. |
| Response cache | Local SQLite cache | Keyed on pipeline version, models, source revision, and local day; never holds not-found replies, date-dependent answers, or follow-ups. |
| Eval copies and results | Temporary directory, gitignored `eval/` paths | Opt-in only. The index copy is readable by the user only and removed after the run; results hold question IDs and metrics, never questions, answers, titles, or evidence. `eval/questions.local.json` is gitignored. |

## Permission failure is product state

Denied Automation, Contacts, Photos, Calendar/Reminders, Full Disk Access (required for Mail and Messages), Accessibility, folder, or browser access should not disable unrelated search. A locked browser database is not a permission failure: it is read from a private temporary copy that is deleted afterwards. One unreadable Mail message file is counted and skipped; only systematic denial marks Mail as needing authorization. Mail indexes Trash (labelled as Trash) and skips Junk and Drafts. The connector or live-context capability reports a recoverable health state. Revocation makes the affected source ineligible until reauthorization and a successful sync. Future actions that modify another app, file, or service must show a confirmation card with target, content, and side effect.
