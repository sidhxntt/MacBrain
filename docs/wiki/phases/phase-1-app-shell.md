# Phase 1: native app shell

## Problem

Before any knowledge or model feature can be useful, NotchBrain needs a system-level home that behaves predictably beside other macOS apps.

## Treatment

The app uses SwiftUI for content and keeps AppKit window behaviour out of the views. `SidebarPanelController` owns the sidebar panel: show, hide, focus, the compact (360 pt) and expanded (560 pt) widths, and repositioning when the display changes. Policy lives in small helpers instead of implicit view layout rules:

- `SidebarGeometry` places the panel inside the screen's visible frame. It supports a left or right edge; the controller always uses the right edge.
- `ClickShieldPanel` and `ClickShieldView` cover the screen just below the sidebar. A click outside the sidebar closes it, and scrolls outside it do not reach the app underneath. The sidebar also hides when NotchBrain stops being the active app.
- `ActivationBarController`, `ActivationBarGeometry`, and `ActivationBarInteraction` draw a small handle (9 × 58 pt) on the right edge. A short press opens the sidebar. A drag moves the handle up or down, clamped to the visible frame.
- `OverlayWindowPolicy` sets the window level and lets the sidebar and handle join every Space and sit over full-screen apps.

## Later changes

- NotchBrain is now a regular Dock app (`OverlayWindowPolicy.applicationActivationPolicy` is `.regular`). It has a main workspace window and a Settings window. Startup does not force the app to the foreground.
- The sidebar opens from the edge handle, the workspace, or Settings. The handle appears only after the sidebar has been opened once.
- The PRD lists a global keyboard shortcut. None is built yet.
- What happens after a question is asked is covered in [Architecture](../architecture.md), starting with the [request path](../architecture.md#request-path-one-question-from-activation-to-answer).

## Verification and boundary

Seven test classes cover this layer, 19 tests in all, and they pass at the current code: `SidebarGeometryTests`, `OverlayWindowPolicyTests`, `ActivationBarGeometryTests`, `ActivationBarInteractionTests`, `ActivationPolicyTests`, `SidebarPanelControllerTests`, and `DesktopSidebarMetricsTests` (the workspace's chat-list width, 280 to 340 pt). They test placement, Spaces and window policy, handle press versus drag, and activation. `SidebarPanelControllerTests` only checks that the controller uses the chat store it is given. Show, hide, and the click shield have no automated test.

Manual acceptance is still required for multiple displays, Spaces, full-screen apps, and focus, because those depend on the running macOS session. See [Development and verification](../development.md).
