# Features: the MacBrain experience

This page separates the user-visible product surface from the source-level implementation. For how the parts fit and what each layer still lacks, see [Architecture](architecture.md). For owners, safeguards, and tests, use the [engineering implementation guide](implementation-guide.md).

## Compact window — implemented

MacBrain is one SwiftUI window. It is always 760 × 640: it cannot be resized, zoomed or made full screen (`FixedSizeWindow`). The chat list is hidden until its toolbar button is pressed; it holds the sources screen, the open and closed chats, and settings. The edge sidebar and its activation bar were removed on 2027-01-01.

The window is black with yellow and white in both system appearances, the same look as the website. Colours and fonts are in `Brand.swift`; the icon, the painted name and the font files are in `Resources/`.

## Setup — implemented

The first launch fills the window with four screens, each with one heading, one line and one main button:

1. **Yellow:** the name, "Give your Mac a brain", Get started.
2. **Red, "Set up the brain":** downloads `qwen3:8b` and `nomic-embed-text` (5.5 GB) from Ollama, also when another model is installed, because MacBrain is tuned to these two. The download goes on behind the next screens and the chat, which shows how far it is. Without Ollama the button opens its download page, and the screen notices when Ollama runs.
3. **White, "Connect your sources":** a tile per source. A click asks for its permission and starts its first sync. When macOS refuses, a guide says what to switch on, opens the right list in System Settings, and offers a relaunch where macOS needs one (Full Disk Access). macOS does not list MacBrain there by itself, so the guide has its icon to drag into the list, and the window moves beside System Settings. MacBrain looks every two seconds and connects by itself once access is allowed. It asks for Notes before it reads them and waits as long as the answer takes; a script sent without asking gave up after 30 seconds with the app frozen. Sources has the same guide.
4. **Night blue, "Ask anything":** questions about the sources connected a moment ago. A click asks one in the chat.

A strip above the chat, the sources and the settings shows what goes on in the background: the download, first syncs, indexing and missing permissions. Until both models are here, and until the first sources are read and indexed (`ReadinessStore`), the chat is locked and no question is sent: an answer before that would say that something is not there although it is. A source added later does not lock it again. The questions on an empty chat are about the connected sources only; without one it offers to connect one.

The locked chat names two steps: downloading the brain, and reading the sources. Until both are done, and only then, MacBrain keeps the Mac from going to sleep by itself (`WakeKeeper`), unless the work stands still for 15 minutes. The screen still turns off. A closed lid still means sleep: a download that broke off is tried again every 30 seconds and after the Mac wakes, and reading goes on from what it has.

Setup goes on where it was after a relaunch, which macOS asks for when Full Disk Access is allowed. Settings → Advanced → Run Again shows it again.

## Settings — implemented

Settings has six tabs; each row says what it does.

- **General:** a keyboard shortcut that opens and hides MacBrain from any app (⌃⌥M at first), and opening at login.
- **Sources:** manage sources, sync every 5 or 30 minutes, every hour or only on request, pause syncing and indexing on battery, and sync now.
- **Privacy:** delete chats not used for 30 or 90 days, manage memories, see and free the space the database takes, and clear saved answers.
- **Local AI:** the models on this Mac.
- **Advanced:** answer ratings and the setup guide.
- **About:** the version, and the website's help, privacy, terms and legal pages. They open once `Website.address` is set.

The sync loop looks every five minutes whatever the frequency, and syncs the sources whose last sync is old enough. Old chats are deleted at launch and when the day changes; the open chat and pinned chats stay. Freeing space runs SQLite's `VACUUM`: 12.3 GB became 2.2 GB in 31 seconds on a copy of a real database.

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
