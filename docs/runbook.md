# Runbook

What to do when MacBrain misbehaves, for the person who runs it on their own Mac. Commands are run in the repository folder. None of them prints the content of your sources.

MacBrain keeps everything in one folder, `~/Library/Application Support/MacBrain`. The database `macbrain.sqlite` holds the source list, the index, chats, memories and saved answers; `macbrain.sqlite-wal` and `macbrain.sqlite-shm` belong to it and must always be moved or copied with it.

## First look

```bash
pgrep -x MacBrain                # is MacBrain running?
curl -s http://127.0.0.1:11434/api/version   # is Ollama running?
ollama list                      # which models are installed
scripts/index-diagnostics.sh     # counts only: chunks, vectors, open jobs, per source
log stream --info --style compact --predicate 'subsystem == "com.macbrain.app"'   # its log; no content in it
```

Then open **Settings → Manage Local Sources**. Each source shows its state, its last successful sync and how much of it is embedded.

## Broken index

**One source is stale, empty or failed.**

1. Read its error in the source list. "Needs authorization" is a macOS permission: grant it in System Settings → Privacy & Security, then **Sync now**.
2. **Sync now**. A failed sync never replaces the last good index, so answers keep working from the older copy meanwhile.
3. Still wrong: **Delete source**, then add it again. That rebuilds only this source. The original data is never touched.

**"MacBrain could not prepare connected sources", or every source fails.** The database itself may be damaged. Check it with MacBrain closed:

```bash
make stop
/usr/bin/sqlite3 -readonly ~/Library/Application\ Support/MacBrain/macbrain.sqlite 'PRAGMA quick_check;'
```

- `ok`: the file is sound. Start MacBrain again and read the message; "unsupported schema" means an older build is opening a newer database (see [the next section](#wrong-answers-after-an-upgrade)).
- Anything else: [restore a backup](#restoring-a-backup). Without a backup, move the folder aside, as described there, and start with an empty one. You then add your sources again, and chats and memories are lost, so keep the old folder.

**Meaning-based search finds nothing, keyword search works.** Look at the embedding coverage in the source list. Below 100% it is still being built; that takes minutes to hours depending on size, and needs Ollama running. At 0% for a long time: check that the embedding model is installed.

## Wrong answers after an upgrade

An upgrade never replays answers saved by an earlier version, so a changed answer comes from the new code, the new index or another model.

1. Ask the question again in a **new chat**. If that is right, the earlier conversation confused it.
2. Check that the source holding the answer is at 100% coverage and synced recently.
3. Look for a "was updated in Ollama" notice: see [model mismatch](#model-mismatch).
4. Measure instead of guessing: `make eval-prepared`, then `make gate`. The gate compares the result with `eval/thresholds.json` and names the metric that fell.
5. Go back if you must. Database upgrades are one-way, and an older build refuses a newer database, so going back means the older code **and** the backup you made before upgrading:

   ```bash
   make stop
   git switch --detach <the commit you ran before>
   # restore the backup, see below
   make start
   ```

Before every upgrade, make a backup (below) and note the commit you are on.

## Model mismatch

A model name can start to mean other weights: `ollama pull qwen3:8b` may install a newer version under the same name. MacBrain records the digest of both models it uses.

| What changed | What MacBrain does | What you do |
|---|---|---|
| Chat model digest | Shows a notice. Answers saved from the earlier version are not reused. | Run `make eval-prepared` if answers seem worse. |
| Embedding model digest | Shows a notice. Deletes the old vectors and embeds everything again, once. Keyword search works meanwhile. | Leave Ollama running until coverage is back at 100%. |
| Another model chosen in Settings | The same as above, without a notice. | Nothing. |

The first launch of a version that records digests changes nothing: it keeps the vectors and records what is installed.

To be able to go back, keep a copy of a chat model that works before you update it. It shares the disk space of the original:

```bash
ollama cp qwen3:8b qwen3:8b-known-good
```

Choose `qwen3:8b-known-good` in Settings to return to it. Do not do this with the embedding model: under another name MacBrain treats it as a different model and embeds everything again.

## Ollama down

Without Ollama there are no written answers and no meaning-based search. Counts, lists and next-event questions still work, and so do sources, chats and memories. Nothing is lost: embedding jobs wait and go on later.

1. Start it: open the Ollama app, or `brew services restart ollama` if it was installed with Homebrew.
2. In MacBrain, **Settings → Check local setup**.
3. "Ollama or the selected model is unavailable" while Ollama is running: `ollama list`, then `ollama pull qwen3:8b` or `ollama pull nomic-embed-text`.
4. Answers time out: the model does not fit in memory beside everything else. Close other apps, use **Unload idle chat model**, or choose a smaller model.

MacBrain talks to Ollama at `127.0.0.1:11434` only. Do not make Ollama listen on other addresses to fix a problem.

## Restoring a backup

MacBrain does not make backups by itself. Time Machine covers its folder if you use it. To make one by hand, with MacBrain closed:

```bash
make stop
cd ~/Library/Application\ Support
cp -Rc MacBrain "MacBrain-backup-$(date +%Y%m%d)"
```

`cp -c` clones the files, so on the same disk it takes seconds and almost no space. A backup holds the text of everything you indexed: treat it like the original, and do not put it in a synced or shared folder.

To restore, move the current folder aside. Do not delete it until the restored one works:

```bash
make stop
cd ~/Library/Application\ Support
mv MacBrain "MacBrain-replaced-$(date +%Y%m%d-%H%M)"
cp -Rc MacBrain-backup-<date> MacBrain
make start
```

Never copy `macbrain.sqlite` alone or while MacBrain runs: without its `-wal` file the newest changes are missing. After the restore the next sync brings every source up to date.

## Turning features off

| To stop | Do this |
|---|---|
| Reading a source for now | **Pause** it. What paused means for answers is in [Privacy](privacy.md#local-source-connectors). |
| Using a source at all | **Delete source**. Its text and vectors leave the index. |
| Everything macOS allowed | `tccutil reset All com.macbrain.app`, or take the permission away in System Settings → Privacy & Security. |
| Saved memories | **Manage Saved Memories → Delete all**. |
| Saved chats | **Chat history → Clear history**. |
| The chat list | It is hidden at first. The button at the top left of the window shows it. |
| Embedding large folders | `defaults write com.macbrain.app MacBrain.Indexing.folderEmbeddingChunkLimit <chunks>`, then restart. The rest stays searchable by keyword. |
| Memory used by vector search | `defaults write com.macbrain.app MacBrain.VectorIndex.memoryLimitMB <MB>`, then restart. |
| Everything | `make stop`. MacBrain has no background helper; nothing syncs while it is closed. |

There is no switch for the relevance check, the citation check or the response cache. They are part of what makes an answer safe to believe.
