# Notch Brain Privacy and Security Contract

## Defaults

- All indexing, embeddings, retrieval, conversations, and memories are local.
- No hosted model, analytics backend, or user-data server is required.
- The app never performs a general whole-Mac or home-directory disk scan. It offers supported local connectors, but reads nothing until the user explicitly selects a connector and grants any required macOS permission.
- Ollama receives only the prompt and evidence explicitly assembled for the current request, and, for the intent check, the question alone (plus the previous question for a follow-up). The intent check never sees a note, title, excerpt, or any other indexed content.
- Ollama is reached only on `127.0.0.1`.
- Network access is limited to explicitly enabled model setup/provider operations.

## Consent and permissions

Users explicitly select every Apple productivity connector, browser profile, folder, file, and repository to index. Selecting a connector requests only its applicable macOS permission. A successful connection immediately scans and atomically commits the source's current content; the user does not need to edit an item to prove the connection. Each source shows what will be read, whether its committed index is ready, where it is stored, and how to remove it. Clipboard, selected text, Accessibility, screen capture, and automation permissions are opt-in, explained in plain language, and independently disableable. Denial must leave the rest of the app usable.

Context capture is explicit, visible, scoped to the next request by default, bounded in size, and removable before submission. No continuous screen, keystroke, clipboard, browser, or editor collection is allowed in the MVP.

## Local source connectors

NotchBrain connects a source only after the user selects it and confirms its consent flow. The first successful connection immediately indexes the source's existing content and marks it searchable only after a complete source generation has been committed. While NotchBrain is running, each connected source is refreshed approximately every five minutes. Concurrent refresh requests share the same committed result, and queries continue to use the last verified generation until a replacement is committed. It remains local-only and does not send source content to a cloud service.

- **Apple Notes:** opt-in. NotchBrain asks macOS for Automation access and then indexes Notes accounts and folders available on this Mac.
- **Apple Mail:** opt-in. macOS Full Disk Access is required. NotchBrain reads the mail Apple Mail stores on this Mac: the Envelope Index for sender, recipients, subject, sent date, mailbox, and message/thread identifiers, and each message's local `.emlx` file for its full text (plain text preferred, HTML reduced to text, at most 64 KiB per message; the preview is used when the file is missing). Inbox, Sent, Archive, the user's own mailboxes, and Trash are indexed; Trash messages are labelled as Trash in their text and answers. Junk and Drafts are skipped. A single unreadable message file is counted and skipped; only systematic denial marks the source as needing authorization. Each sync reconciles the whole envelope, so deleted or moved mail leaves the index, and reads message files only for new or changed mail; the newest 20,000 messages are kept.
- **Apple Calendar:** opt-in. NotchBrain requests Calendar access and indexes events across local calendars from two years back to one year ahead (fetched in one-year slices). Occurrences of a repeating event are indexed one by one from 30 days back to 90 days ahead; outside that range one document describes the series. A Mac with no visible calendars is reported distinctly from one with no events.
- **Apple Reminders:** opt-in. NotchBrain requests Reminders access and indexes lists, completion state, due dates, and notes.
- **Apple Contacts:** opt-in. NotchBrain requests Contacts access and indexes names, organization, role, email, phone, and web-address fields; it does not read contact notes.
- **Browser Profiles:** disabled until you explicitly select **Browser Profiles** and confirm. NotchBrain then discovers known, supported local profile roots for installed browsers and keeps only those selected browser profiles in its local refresh loop. It indexes bookmarks, history, Reading List, downloads, and open tabs where each browser exposes them; Safari history is read from its `History.db`. A history database the running browser has locked is read from a private temporary copy (with its `-wal` and `-shm`) that is deleted right after the read. A permission failure (Full Disk Access) and a locked or unreadable file are reported as errors, never as an empty profile. It does not enable unrelated application integrations.
- **Messages:** opt-in. macOS Full Disk Access is required. NotchBrain indexes local message text and conversation provenance, grouped into one document per conversation and day. Text stored only in the `attributedBody` column (most messages since macOS 13) is read directly from the archive bytes, without instantiating archived classes.
- **Photos metadata:** opt-in. NotchBrain requests Photos access and indexes metadata such as media type, dates, dimensions, favorite status, and available location; it does not copy original photo or video files.
- **Apple Books:** opt-in. NotchBrain indexes locally stored book title, author, and library-path metadata. macOS may require Full Disk Access. A missing library is reported as unavailable, not as an empty source.
- **Meeting transcripts:** user explicitly chooses one `.txt`, `.md`, `.srt`, or `.vtt` file. Caption timestamps are discarded before search.
- **Git repositories:** user explicitly chooses one local repository. NotchBrain reads local branches and selected commit range metadata (at most 5,000 commits), including authors, changed files, and issue or pull-request references found in commit subjects.
- **Folders:** user explicitly chooses a folder. Besides dependency and build folders, a scan skips lock files, minified and generated files, source maps, large data dumps (CSV, JSONL, SQLite and similar above 256 KiB, JSON above 512 KiB), code files above 1 MB, documents above 10 MB, binaries without a text signature, and linked Git worktrees that duplicate a repository the folder already contains (a setting can include them). The source shows how many files each rule left out.

Each source shows its health, item count, last successful sync, embedding coverage (counts only), and permission failure state. A sync that stops making progress for 120 s, or runs past 2 hours, fails without replacing the committed index; a source that has never synced successfully is retried with backoff (5 minutes, doubling to 2 hours). A connected source is queryable only when its local SQLite index records a verified committed generation or a verified empty result. On restart, that database state remains authoritative. Pausing retains already indexed local content but blocks future syncs. If permission is revoked, the source is excluded from retrieval until reauthorization and a successful sync. Reauthorization retries the same source. Deleting a source removes its configuration and all indexed documents from local retrieval; stale legacy state cannot recreate it.

## Exclusions and sensitive data

Default exclusions include credentials, SSH keys, environment files, token/config directories, build products, dependency caches, generated binaries, and user-configured paths. A connector must preserve exclusions during discovery and re-indexing. Redaction occurs before prompt assembly and logs.

Folder sources also skip files and folders that Git ignores (`.gitignore` at every level, `.git/info/exclude` and the global excludes file), so ignored local files such as `.env` copies, private notes or generated data inside a repository are not indexed. Files that become ignored are removed from the index on the next verified sync. The check runs the local `git` binary on the Mac, only when developer tools are installed, and sends nothing anywhere. If Git is unavailable, fails, times out or is refused access, that work tree is indexed as before, and the scan log records only a reason code, never paths. A folder the user added is scanned in full even when an enclosing repository ignores it. This is not a secret scanner: a file Git tracks is indexed unless another exclusion applies, so exclude sensitive folders explicitly.

## Retention and deletion

Users can inspect indexed sources, delete a source, remove its documents/chunks/embeddings, clear conversations, edit/delete individual memories, delete all memories, and export memories. Deletion removes retrieval eligibility and durable local records; temporary in-flight buffers are discarded on cancellation or completion. Indexed source content and assistant-created memories are always displayed as different categories.

## Secrets and logs

Provider tokens and settings that are secrets belong in Keychain. Source content, prompts, responses, embeddings, file contents, clipboard text, and personal identifiers must not enter ordinary logs or crash metadata. Diagnostics contain event type, timing, coarse status, and redacted error codes only, and are local unless the user explicitly exports them.

Retrieval and gate logs carry fixed reason codes, counts, scores, the intent label, and timings, never the question, excerpts, or titles. The citation support check logs counts and claim kinds only, never answer or excerpt text. `scripts/index-diagnostics.sh` reads the database read-only and prints aggregate counts only.

## Response cache

Answers may be replayed from a local response cache. The key holds a pipeline version, the chat model, the embedding index identifier, the source revision, the local day, and the time zone. Not-found replies, evidence fallbacks, answers cut at the length limit, date-dependent questions, follow-ups, questions with attached context, and personal or scoped answers given while meaning-based search could not yet see every item are never stored. The source revision changes whenever a source is added, removed, paused, re-authorized, or re-synced with new content, so an answer built on a removed source cannot be replayed after the removal.

## Real-data evaluation

The opt-in eval harness (`make eval`, `make eval-prepared`) runs only when the developer asks for it. It copies the database and `local-sources.json` from `~/Library/Application Support/MacBrain/` into a temporary directory readable by the user only, runs against the copy, and removes it at the end (or at the start of the next run after a crash); the live index is never written. The questions file `eval/questions.local.json`, the results in `eval/results/`, and any snapshots or prepared copies in `eval/snapshots/` are gitignored and stay on the Mac. Results hold question IDs, counts, scores, and fixed reason codes only, never questions, answers, titles, or evidence.

## External actions

Read-only source opening may happen immediately. Any action that writes to a file, calendar, reminder, email, GitHub, or other external system requires a reviewable confirmation showing target, content, and side effect. External actions are post-MVP.

## Privacy acceptance tests

- A new install reads no connector data until the user explicitly selects a source and grants its required permission.
- Connecting a populated source indexes its existing content immediately without requiring the user to edit an item.
- A source becomes queryable only after a verified generation or verified empty result is committed, and its committed state survives restart.
- Connected sources refresh approximately every five minutes without exposing a partial replacement generation to chat.
- Disabled context providers contribute no data.
- Excluded files never appear in the index or prompt.
- Deleting a source removes it from search and citations.
- Forgetting a memory removes it from memory retrieval.
- Ollama request fixtures contain only assembled, authorized content.
- Logs remain content-free under indexing, retrieval, generation, and failure tests.
- A general question never pulls local content, including when a local note on the same topic is close in meaning, with the intent check on, off, or timing out.
- The intent-check request contains only the question and the previous question.
- Eval results contain no question, answer, title, or evidence text.
