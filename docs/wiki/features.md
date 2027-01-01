# Features: the MacBrain experience

This page separates the user-visible product surface from the source-level implementation. For how the parts fit and what each layer still lacks, see [Architecture](architecture.md). For owners, safeguards, and tests, use the [engineering implementation guide](implementation-guide.md).

## System-wide sidebar — implemented foundation

The AppKit-backed `SidebarPanelController` presents a focusable, resizable, dismissible edge panel while SwiftUI renders chat, sources, settings, onboarding, and memories. Geometry and activation policy are isolated from views so display changes, edge selection, panel focus, and click shielding do not become undocumented gesture behavior.

The boundary: a physical multi-display/Spaces acceptance run remains stronger evidence than unit tests alone.

## Local chat and temporary context — implemented foundation

`ChatStore` owns streamed messages, cancellation, recoverable errors, and session history. `ContextAttachment` makes selected text, clipboard, the active app, and repository facts visible as chips before a request. Each attachment is cut to 2,000 characters and can be removed. Selected text and clipboard are dropped after one request; the active app and repository chips stay until removed, and the repository chip is sent only when the question mentions a repo, branch, commit, diff or code. Attachments are not searched for secrets. Live Mac facts (memory, storage, battery and similar) are answered by a separate system route without the model.

Leaving a chat while an answer is being written drops that answer; it never lands in the chat you switched to. Retry asks the last question again without repeating it in the chat, and keeps what you have typed meanwhile. A question whose answer was dropped or stopped shows no Retry; ask it again.

MacBrain does not continuously read keystrokes, screens, clipboard history, browser data, or editor text. A source connection is not permission for those other data classes.

## User-selected knowledge sources — implemented foundation

The source library offers folders, Git repositories, Apple productivity data, browser profiles, Messages, Photos metadata, and Apple Books through individual connector records. Caption files (`.srt`, `.vtt`) are read inside folder sources; there is no separate transcript connector. Mail is indexed with full message bodies, Messages by conversation and day, Safari with its history, and Calendar across two years back and one ahead. Large folders skip lock, minified, generated, and data-dump files. Health describes access, item count, embedding coverage, excluded-file counts, last successful sync, pause/resume, and failure state. A paused source is neither refreshed nor used in an answer. Source content becomes searchable only after a successful local commit; one failed connector leaves other committed sources usable.

Availability is connector- and machine-dependent. Some sources require TCC, Automation, or Full Disk Access and report a recovery state instead of trying to bypass macOS.

## Evidence-grounded retrieval — implemented foundation

`HybridEvidenceRetriever` gathers keyword (BM25F) and semantic candidates together, fuses them by reciprocal rank fusion, removes near-duplicates, keeps at most two chunks per document, and applies an evidence budget. What the user can rely on:

- **General questions stay general.** A local intent check labels each question before `EvidenceAcceptancePolicy` decides which records may be used, so "What is Kubernetes?" is answered from general knowledge even beside a local Kubernetes note, while "When is the dentist?" searches your data.
- **Not found instead of a guess.** A personal question with nothing found gets a plain "couldn't find this in your connected sources" reply.
- **Exact counts and dates.** "Meetings next week", "emails from Sam", "overdue reminders" and "how many photos did I take on 3 December" are answered by typed queries over connector fields. The count comes first; the items are one click away.
- **Follow-ups.** A question about "that" reaches back past unrelated ones. A new question does not drag an old topic along.
- **Checked citations.** `CitationSupportCheck` checks that each cited sentence's addresses, dates, identifiers, numbers, and names appear in the blocks it cites. A failing or uncited answer is asked for once more, then cut to its supported lines, or replaced by one sentence and up to 3 sources to open.
- **Conflicts are named.** When sources disagree, the answer is asked to give each value with its source.
- **A record's own day is not an event's day.** The day a note was saved does not count as the date of the party it mentions.

This is a defense against unsupported claims, not a guarantee that a local model will never make an incorrect inference. Open the source before you rely on an answer.

At fcfe901, on the full real index (about 207,600 chunks), **52/55** single questions and **127/143** conversation turns are answered correctly with qwen3:8b and nomic-embed-text. The conversation figure moves by about 3 turns between runs. In 25 conversations nobody had worked with, **85/135** turns passed (63%; 92, or 68%, after a check by hand). The questions and expected answers were written by Claude from the user's own data, and the user has not reviewed them.

About 1 in 12 general questions close to a topic in your data (13 of 150 on held-out v4) still cite only unrelated records; on the unseen set v5 it was 3 of 120. Nothing leaves the Mac. See [Answer quality](answer-quality.md) for every figure and for the mistakes that remain.

## Answers that read like answers — implemented foundation

The chat shows an answer without citation markers or a written list of sources. One row of source chips follows it; a chip opens the original or shows the cited passage. The rows behind a count start closed. Contact names stand in for phone numbers in titles and chips when Contacts is connected. Tables, code, quotes and nested lists are drawn as such. Chats are named after their first real question. Thumbs up or down, with an optional note, are kept in a local file and can be exported as questions for the eval (Settings > Answer ratings).

## Secrets and hostile text — implemented foundation

Credential files such as `.env` and private keys are never indexed. Passwords, PINs, codes, keys and recovery phrases in a form MacBrain knows are hidden in every answer, also when you ask for one by name: the answer says that the value is hidden and which record holds it. This is a safety net, not a vault: a secret written in an unknown way stays visible. Text inside a record is treated as data. The model is told not to follow instructions in it, and it cannot pose as part of the prompt. See [Privacy and permissions](privacy-and-permissions.md).

## Local inference, memories, and recovery — implemented foundation

Ollama is detected and configured locally with separate chat and embedding models. Responses stream with cancellation and actionable setup/failure state; when inference is unavailable, counts, lists and the closest sources remain. Explicit memories are stored in the local database through `LocalMemoryRepository`, apart from source documents, and can be inspected, edited, exported, or forgotten. Memories are never sent to the model, so they do not shape answers and never appear as a cited source document. An exact response cache replays an earlier answer only when the question, recent turns, models and their digests, embedding index, source revision, local day and pipeline version all match.

## Not built yet

MacBrain answers questions; it does not act in other apps. Typed queries and the indexed-file read are read-only, and write actions are planned only. There is no reranker, no semantic cache, no global keyboard shortcut, and no CI (`make gate` and the evals run by hand). See [Architecture](architecture.md) for the status of each layer.
