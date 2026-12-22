# Real-data eval

`make eval` asks the real answer pipeline your own questions over a copy of your
NotchBrain index and scores two things separately: did retrieval find the right
item, and did the answer state the right facts with a citation to it.

Your questions, the results, and any data snapshots stay on this Mac. All are
gitignored (`eval/*.local.json`, `eval/results/`, `eval/snapshots/`).

## 1. Fill in the questions

`eval/questions.local.json` is a template of about 30 entries built from
`question-to-ask.md`. Every user-specific field says `TODO`. Fill in 20–30
entries whose answers you know. Never guess an expected answer: if you don't
know it, leave the entry as `TODO` or delete it. If the file is missing, copy
`eval/questions.example.json` (fake data, for the format only).

An entry is skipped (and counted as `unfilled`) when:

- a field is exactly `TODO` (surrounding spaces ignored) — a real title or fact
  that merely contains the word, such as `TODO list`, is fine;
- its `id` or `question` is blank, or one of its facts is blank;
- it is not `public` and has neither an `expectedItemTitle` nor any
  `expectedFacts`, because there would be nothing to check.

Each entry:

| Field | Meaning |
|---|---|
| `id` | Unique, stable name. It is the only per-question text written to results. |
| `question` | Exactly what you would type in the chat. |
| `connector` | Where the answer lives: `appleNotes`, `appleMail`, `calendar`, `reminders`, `contacts`, `browserProfile`, `messages`, `photos`, `books`, `folder`, `gitRepository`. Empty for public questions. |
| `expectedItemTitle` | Part of the title of the item that holds the answer (case-insensitive substring). Empty for count, capability, and public questions. |
| `expectedFacts` | Strings that must all appear in the answer, e.g. a name, date, or number. Matching ignores case, accents, extra spaces, and punctuation (except inside numbers such as `3.5` or `2041-01-17`, and inside email addresses), and matches whole words. Keep each fact short. May be `[]`. |
| `category` | `lookup` (find one item), `structured` (count, newest, next, …), `followUp`, or `public` (general knowledge). |
| `followUpOf` | Optional. The `id` of the entry asked first in the same conversation. The parent must be runnable too. |
| `notes` | Optional free text for you; ignored by the harness. |

A `public` entry passes only when the answer comes from general knowledge alone
(leak check): the question was planned as a general one (route `casual` or
`evidence-search`), no local content was used for the answer, and the answer
carries no citation ID.

The rendered `### Sources` list is not part of the answer for fact matching, so a
fact is not satisfied by a cited title alone. A count has no item: leave
`expectedItemTitle` empty and give the number as a fact. A structured answer that
lists items (newest, oldest, next event, first due reminder) carries no citation
markers; the items it lists count as cited, so you can set `expectedItemTitle`.

## 2. Run

Quit NotchBrain first so the index isn't mid-write, have Ollama running with
your chat model, then:

```sh
make eval
```

The harness copies `macbrain.sqlite` and `local-sources.json` from
`~/Library/Application Support/MacBrain/` into a temporary directory and runs
against the copy, so your index is never modified. The response cache is
bypassed. It skips with a message when the database is missing or empty, the
questions file has no filled entries, or Ollama isn't ready.

How the database is copied:

- When its write-ahead log (`-wal`) holds data — NotchBrain is running, or it
  did not exit cleanly — the harness reads it through a read-only SQLite
  connection and the online backup API, which gives one consistent snapshot.
  The database and its log are not changed; SQLite may refresh the `-shm`
  reader index next to them, as any reader does.
- Otherwise, or if the backup fails, the files are copied as they are.

The copy is your personal data. It is created readable by you only, removed when
the run ends, and a run that crashed has its copy removed at the start of the
next run.

| Variable | Default |
|---|---|
| `NOTCHBRAIN_EVAL_DATA_DIR` | `~/Library/Application Support/MacBrain` |
| `NOTCHBRAIN_EVAL_QUESTIONS` | `eval/questions.local.json` in this checkout |
| `NOTCHBRAIN_EVAL_RESULTS_DIR` | `eval/results` in this checkout |
| `NOTCHBRAIN_LIVE_CHAT_MODEL` | `qwen3:8b` |
| `NOTCHBRAIN_LIVE_EMBEDDING_MODEL` | `nomic-embed-text` |

To score against a fixed copy of your data (for example one taken before an
index-format change), put the copy in `eval/snapshots/<name>/` and set
`NOTCHBRAIN_EVAL_DATA_DIR` to that directory.

To score an older commit, check it out in a worktree and point it at this
checkout's questions and results:

```sh
NOTCHBRAIN_EVAL_QUESTIONS="$PWD/eval/questions.local.json" \
NOTCHBRAIN_EVAL_RESULTS_DIR="$PWD/eval/results" \
make -C ../notchbrain-baseline eval
```

## 3. Read the results

Each run writes `eval/results/<yyyyMMdd-HHmmss>-<git short sha>.md` (summary)
and a sibling `.json` (per-question metrics). The SHA gets a `-dirty` suffix when
tracked files had uncommitted changes. Results hold question IDs and metrics
only, never answers, titles, or evidence.

The summary has two tables with the same columns: overall and per connector, then
per category. Both are also printed to the test log.

| Column | Meaning |
|---|---|
| hit@6, hit@16 | The expected item (title and connector) is among the first 6 / 16 ranked retrieval candidates. |
| MRR | Mean reciprocal rank of the expected item among the 16 traced candidates: 1 for rank 1, 0.5 for rank 2, 0 when it is not among them. |
| Evidence hit | The expected item was among the local content the answer was built from: the evidence given to the model, or the file or items a direct answer shows. |
| Answer correct | The pipeline delivered an answer, every expected fact appears in it, it cites the expected item when `expectedItemTitle` is set, and a public answer passed the leak check. |
| Answer correct (model) | The same, but an answer that fell back to raw evidence excerpts counts as wrong. |
| Fallback | Answers that are raw evidence excerpts instead of a model answer (terminal `citation-fallback` or `lexical-fallback`). |
| Leak failures | Public questions that failed the leak check. |

Which questions a column counts:

- hit@6, hit@16 and MRR: questions with an `expectedItemTitle` for which a
  retrieval stage ran. A structured or file answer and a question that ended
  without a trace have no ranking and are left out (shown as `–`, `null` in the
  JSON). A follow-up is ranked like any other question: it runs a fresh search
  for the earlier question plus the new one. Chunks carried over from its
  previous answer are not candidates; they count for Evidence hit only.
- Evidence hit and the citation check: every question with an
  `expectedItemTitle`.
- Answer correct, both columns: every question. An answer is never correct when
  the run did not deliver one: terminal `failed`, `cancelled`, `timeout`,
  `no-trace`, `provider-unavailable`, `local-no-evidence`, or `restricted`.

Each entry of `questions` in the JSON has these keys, all always present (`null`
when a metric does not apply):

| Key | Meaning |
|---|---|
| `id`, `category`, `connector` | From the questions file. |
| `route` | How the question was planned: `evidence-search`, `connector-query`, `connector-capability`, `system`, `casual`, `restricted`, or `none` without a trace. |
| `terminal` | How it ended, e.g. `ready`, `citation-fallback`, `local-not-found`, `file-ready`, `connector-query`, `local-no-evidence`, `timeout`. `local-not-found` means the model was given evidence and reported that it does not hold the answer; the answer is then a fixed sentence plus the closest matches, not model text. |
| `candidateCount`, `evidenceCount` | Traced retrieval candidates (at most 16) and pieces of local content used. |
| `latencyMs` | Time to the complete answer. |
| `expectedRank` | 1-based rank of the expected item among the candidates; `null` when it is absent or ranking does not apply. |
| `hitAt6`, `hitAt16`, `evidenceHit`, `citationHit` | As above. |
| `factsMatched` | Every expected fact appears in the answer. |
| `leaked` | Public questions only. |
| `fallback`, `answerCorrect`, `answerCorrectModel` | As above. |

The JSON also holds `summary` (overall and per connector), `categorySummary`,
and `skipped` (question ID to reason).
