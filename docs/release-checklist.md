# Release checklist

Work through it top to bottom for every version that someone else will run. **Machine** steps are commands that pass or fail. **Only you** marks what no script or assistant can do: it needs your Apple account, your eyes, another Mac, or consent that must be yours.

## 1. The code

- [ ] Machine: `git status` is clean and you are on the commit you want to ship.
- [ ] Machine: `make eval-prepared` on the current snapshot, then `MACBRAIN_GATE_STRICT=1 make gate`. Strict fails when the eval was measured on other code.
- [ ] **Only you:** read the wrong answers of that eval. The expected answers were written by Claude and are only as good as your review of them.
- [ ] Set the new number in `VERSION` and commit it. The build number is the commit count.

## 2. The build

- [ ] Machine: `make release DRY_RUN=1`. It needs no Apple account and sends nothing. It proves that the release build compiles, that the bundle is versioned, and that signing with the hardened runtime and the entitlements works.
- [ ] **Only you, once:** join the Apple Developer Program, create a *Developer ID Application* certificate and save the notarisation login under a name of your choice:

  ```bash
  xcrun notarytool store-credentials macbrain-notary --apple-id <you> --team-id <TEAMID>
  ```

- [ ] **Only you:** the real build. It uploads the app, none of your data, to Apple:

  ```bash
  export MACBRAIN_RELEASE_IDENTITY="Developer ID Application: <name> (<TEAMID>)"
  export MACBRAIN_NOTARY_PROFILE=macbrain-notary
  make release
  ```

- [ ] Machine: the script ends with an accepted notarisation, a stapled ticket and a `.sha256` file. It stops at the first of these that fails.

The build runs on the processor type of the Mac that made it. Build on Apple silicon; Intel Macs are not covered by this checklist.

## 3. A clean Mac

**Only you.** Use a Mac, or at least a new user account, that never ran MacBrain. The Mac you develop on hides missing steps, because it already has Ollama, the models and every permission.

- [ ] Download the zip in a browser, so that macOS quarantines it. Unzip it, move MacBrain to Applications and open it. macOS must not say that it is damaged or from an unidentified developer.
- [ ] Repeat the first launch with the network off. The stapled ticket must be enough.
- [ ] Without Ollama: setup says so and links to it, and the rest of the app can be used.
- [ ] Install Ollama and download both models from inside MacBrain.
- [ ] Connect one small source and ask about something in it. The citation opens the original.
- [ ] Quit and reopen: sources, chats and memories are still there.
- [ ] Delete the source: a question about it finds nothing.

## 4. Permissions

**Only you.** macOS shows these prompts to a person, and only a signed build behaves as the released one does. For each of Notes and Mail (Automation), Calendar, Reminders, Contacts, Photos, and Full Disk Access (Mail, Messages, browser history, Books):

- [ ] **Grant**: the first sync starts by itself and the source becomes ready.
- [ ] **Deny**: the source says which permission is missing and how to grant it. Nothing else stops working.
- [ ] **Revoke** it in System Settings while MacBrain runs, then sync. The source asks for authorization again and no answer uses it.
- [ ] Grant it again and sync: the source returns without being added anew.

If Calendar, Contacts, Photos or Automation fails without any prompt in the released build but works with `make start`, an entitlement is missing in `script/MacBrain.entitlements`.

## 5. Displays and Spaces

**Only you.**

- [ ] Two displays: the activation bar and the sidebar open on the expected one, also after unplugging and reconnecting it, and with different scaling.
- [ ] The sidebar opens over a full-screen app and in every Space, without switching Space.
- [ ] Focus: typing goes to the sidebar when it opens and back to the other app when it closes.
- [ ] Light and dark appearance, and *Reduce transparency*.
- [ ] Sleep and wake during a sync and during an answer.

## 6. Upgrading from the version in use

**Only you**, on a Mac with a real index.

- [ ] Quit MacBrain and make a backup ([Runbook](runbook.md#restoring-a-backup)).
- [ ] Note the item counts and coverage: `scripts/index-diagnostics.sh`.
- [ ] Replace the app and open it. The database upgrades once; do not quit during it.
- [ ] Sources, chats and memories are all there. Compare the counts.
- [ ] Nothing is embedded again when neither the model nor the index format changed.
- [ ] Permissions: moving from a locally signed build (`make start`) to a Developer ID build changes the app's signature. macOS then asks for every permission again, and Full Disk Access may need MacBrain removed from the list and added again. Between two Developer ID builds it must not ask.
- [ ] Try the way back once: the previous app with the backup. The previous app cannot open the upgraded database.

## 7. Publishing

- [ ] **Only you:** publish the zip and its `.sha256`, and tag the commit `v<version>`.
- [ ] State the requirements: macOS 14 or later, Apple silicon, and about 6 GB of disk for the models. MacBrain was developed and measured on a Mac with 24 GB of memory; less is untested, so test it or say so.
- [ ] Say what is not promised: answers can be wrong, so open the citation before you rely on one.

## Running the gate in CI

The gate runs on your Mac only: `make gate`, or before each push after `make install-hooks`. A GitHub Actions workflow could run the build, the suite and the barrages on a `macos` runner. It was left out because macOS runner minutes on private repositories are billed at a multiple of Linux ones. The eval can never run there: it needs your data, which does not leave this Mac.
