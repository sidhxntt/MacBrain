# Features: the NotchBrain experience

This page separates the user-visible product surface from the source-level implementation. For owners, safeguards, and tests, use the [engineering implementation guide](implementation-guide.md).

## System-wide sidebar — implemented foundation

The AppKit-backed `SidebarPanelController` presents a focusable, resizable, dismissible edge panel while SwiftUI renders chat, sources, settings, onboarding, and memories. Geometry and activation policy are isolated from views so display changes, edge selection, panel focus, and click shielding do not become undocumented gesture behavior.

The boundary: a physical multi-display/Spaces acceptance run remains stronger evidence than unit tests alone.

## Local chat and temporary context — implemented foundation

`ChatStore` owns streamed messages, cancellation, recoverable errors, and session history. `ContextAttachment` makes selected text, clipboard, active app/window, repository facts, and supported live snapshots visible before a request. Attachments are size-limited, removable, redactable, and scoped to a request by default.

NotchBrain does not continuously read keystrokes, screens, clipboard history, browser data, or editor text. A source connection is not permission for those other data classes.

## User-selected knowledge sources — implemented foundation

The source library offers folders, Git repositories, Apple productivity data, browser profiles, Messages, Photos metadata, Apple Books, and meeting transcript files through individual connector records. Mail is indexed with full message bodies, Messages by conversation and day, Safari with its history, and Calendar across two years back and one ahead. Large folders skip lock, minified, generated, and data-dump files. Health describes access, item count, embedding coverage, excluded-file counts, last successful sync, pause/resume, and failure state. Source content becomes searchable only after a successful local commit; one failed connector leaves other committed sources usable.

Availability is connector- and machine-dependent. Some sources require TCC, Automation, or Full Disk Access and report a recovery state instead of trying to bypass macOS.

## Evidence-grounded retrieval — implemented foundation

`HybridEvidenceRetriever` gathers keyword (BM25F) and semantic candidates together, fuses them by reciprocal rank fusion, removes near-duplicates, keeps at most two chunks per document, and applies an evidence budget. A local intent check labels each question personal or general before `EvidenceAcceptancePolicy` decides which records may be used, so "What is Kubernetes?" is answered from general knowledge even beside a local Kubernetes note, while "When is the dentist?" searches your data. A personal question with nothing found gets a plain "couldn't find this in your connected sources" reply rather than a guess. Date, person, and status questions ("meetings next week", "emails from Sam", "overdue reminders") are answered by typed queries over connector fields. `CitationValidator` ensures rendered citations refer to accepted excerpts, and `CitationSupportCheck` checks that each cited sentence's addresses, dates, identifiers, numbers, and names appear in the blocks it cites, retrying once before showing the excerpts instead. Search-only mode returns the evidence without invoking a model.

This is a defense against unsupported claims, not a guarantee that a local model will never make an incorrect inference. The prompt carries today's date and requires uncertainty when support is weak or conflicting. Accuracy is measured on your own data with the opt-in `make eval` harness.

Measured on 55 real-data questions (silver ground truth written by Claude from the user's own data with the user's authorisation), qwen3:8b with nomic-embed-text. **At full scale**, on the relaunched real index (`relaunch2-20261223`: 15 sources, 207,651 chunks after the Messages re-chunk, all embedded), the final head answers 36/55 (65%) correctly (`SCALEfix2-63e5c92`): hit@6 32/35, hit@16 33/35, MRR 0.78, evidence hit 34/37, 0 leak failures, median latency 3.2 s (p90 4.7 s). This is the figure to expect in production. Round 2 of the scale fixes (per-connector candidate lists, topic-matched dated records, Messages windows, same-title mail collapse) raised it from 33/55 (`SCALEderive-ff9a8d6`, the round-1 head scored the same way; from that run on, 5 count and newest/oldest truths are computed from the index under test, so earlier full-scale runs such as `SCALEfix-4f55d4d` at 32/55 are not exactly comparable on those 5). The old code on the pre-relaunch production index scored 26/55 (47%, `BASELINEscale-7eab9bb`, keyword search only because that index held almost no vectors). On the small pre-relaunch snapshot (4,232 chunks), answer correct went from 28/55 (51%) at the baseline (`BASELINE-7eab9bb`) to 43/55 (78%) at `FINALsnap-f56698e`; hit@6 25/32 → 32/35, hit@16 27/32 → 33/35, MRR 0.75 → 0.90, evidence hit 26/35 → 32/35; 0 leak failures in both. Retrieval at full scale is now close to the snapshot (hit@6 32/35 on both); the remaining gap is mostly answering over evidence that was found, with Messages the weakest connector (MRR 0.14 → 0.64, answers 1/9 → 2/9). An earlier relaunch run (`FINALrelaunch-f56698e`, 21/55) was invalid because the Code folder source indexed the eval files themselves; the folder connector now skips files Git ignores. See [the final report](../plans/2026-12-20-answer-accuracy-report.md#full-scale-round-2).

## Local inference, memories, and recovery — implemented foundation

Ollama is detected and configured locally with separate chat and embedding models. Responses stream with cancellation and actionable setup/failure state; when inference is unavailable, local source search remains useful. Explicit memories live in a separate local repository and can be inspected, edited, exported, or forgotten. A memory may guide a response but never impersonates a cited source document.
