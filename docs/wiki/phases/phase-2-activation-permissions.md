# Phase 2: activation and permissions

## Problem

The sidebar must be easy to open without making Accessibility, clipboard, filesystem, or other data access invisible.

## Treatment

Activation is explicit. The main window toolbar and Settings have an Open Sidebar button. Once the sidebar has been opened in a session, closing it leaves a thin activation bar at the screen edge. A click on the bar opens the sidebar; a drag moves the bar up or down (`ActivationBarController`, `ActivationBarInteraction`). Startup does not force the app to the foreground; only an explicit sidebar interaction does. A permission prompt brings the app forward only while that permission is still undetermined. There is no global keyboard shortcut, although `docs/PRD.md` plans one.

Live context comes only from chips the user adds from the composer's paperclip menu: selected text (needs Accessibility), clipboard, active app, and Git repository (`ContextSafeguards`). Chips are visible before send and removable. Each chip is cut to 2,000 characters, and all attached context together to 1,000 tokens. Clipboard and selected text expire after one request. The repository chip is sent only when the question mentions code or the repository. The active-app chip stays until the user removes it. Attached context is not searched, not routed on, and not checked for secrets. See [Architecture, Layer 5](../architecture.md#layer-5-context-engineering-and-orchestration).

A picked folder is opened through its security-scoped bookmark when one exists (`SecurityScopedLocalAccess`), separately from connector state. The app is not sandboxed, so the bookmark does not confine access: code checks and TCC do, and without a bookmark access falls back to the stored path.

Each connector asks for its own macOS permission when it is connected. A denied or lost permission sets the source to `needsAuthorization` with recovery text. Missing Accessibility or an empty selection shows recovery guidance under the chips. A denial never broadens access and does not disable other sources.

## Later work

The answer-accuracy work kept this phase's rule (only authorized, verified sources reach an answer) and extended it:

- Typed structured operations (counts and lists) apply the same eligibility and explicit-scope checks as search.
- The response cache key includes a source revision, so a revocation or a pause invalidates cached answers.
- Follow-ups carry earlier cited chunks only from sources that are still eligible.
- Since the close-out, MacBrain asks macOS, without a prompt, whether a source may still be read when a question is asked, and a paused source is not used at all.
- The intent check sends the model only the question and the previous question, never indexed content.

Permissions do not cover what indexed text says. The prompt marks indexed text as data, and a record cannot open a source block or a chat turn; a local model can still be misled by what it says. The relevance gate, which decides whether eligible content belongs in an answer at all, still lets only unrelated records into the answer of 13 of 150 general questions (8.7%, target 5% or less) on the held-out set v4. See [Architecture, Layer 7](../architecture.md#layer-7-guardrails).

## Verification and boundary

`ContextSafeguardsTests` cover chip bounds, one-request expiry, and repository relevance. `ActivationPolicyTests` check that startup and an already granted Photos permission do not bring the app forward. `SourceAccessRetrievalTests` check that unverified, revoked, and removed sources stay out of search, file reads, offline fallback, and typed operations. `FreshInstallConnectorE2ETests` check that permission loss and deletion isolate content at once. `ResponseCachingResponderTests` check that a revocation invalidates a cached grounded answer. `LiveMacContextTests` check bounded live Mac state.

These tests use fixtures, not real TCC. Accepting, denying, revoking, and restoring permissions (Full Disk Access included) on a real user account is still open release work ([Roadmap](../roadmap.md)). A permission revoked in System Settings is noticed when the next question is asked; for Notes and Books at the next sync, up to about 5 minutes later. See [Architecture, Layer 6](../architecture.md#layer-6-identity-and-access).
