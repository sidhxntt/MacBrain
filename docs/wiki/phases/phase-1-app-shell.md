# Phase 1: native app shell

## Problem

Before any knowledge or model feature can be useful, MacBrain needs a system-level home that behaves predictably beside other macOS apps.

## Treatment

The first version put the chat in an AppKit panel at the screen's right edge, opened by a small handle, with its window policy kept in helpers outside the views. That panel, its handle and their tests were removed on 2027-01-01 because the user did not want them. What is left is one SwiftUI window:

- `MacBrainApp` opens it centred at 760 × 640. `FixedSizeWindow` keeps that size: no resizing, zooming or full screen.
- `AppCoordinator` owns the stores and starts syncing and indexing.
- `MacBrainWorkspaceView` holds the chat list, hidden at first, beside the chat, the sources or the settings.

## Later changes

- MacBrain is now a regular Dock app (its activation policy is `.regular`). It has a main workspace window and a Settings window. Startup does not force the app to the foreground.
- `GlobalShortcutController` registers the shortcut chosen in Settings with macOS. It needs no Accessibility permission.
- What happens after a question is asked is covered in [Architecture](../architecture.md), starting with the [request path](../architecture.md#request-path-one-question-from-activation-to-answer).

## Verification and boundary

`MainWorkspaceStoreTests`, `MainWorkspaceSectionTests`, `MacBrainWorkspaceViewTests` and `ActivationPolicyTests` cover this layer. `ChatRenderingTests` lays the chat out at the usual and the smallest window width.

Manual acceptance is still required for multiple displays, Spaces and focus, because those depend on the running macOS session. See [Development and verification](../development.md).
