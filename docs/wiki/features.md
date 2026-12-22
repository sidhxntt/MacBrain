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

<!-- NUMBERS:eval-overall -->

## Local inference, memories, and recovery — implemented foundation

Ollama is detected and configured locally with separate chat and embedding models. Responses stream with cancellation and actionable setup/failure state; when inference is unavailable, local source search remains useful. Explicit memories live in a separate local repository and can be inspected, edited, exported, or forgotten. A memory may guide a response but never impersonates a cited source document.
