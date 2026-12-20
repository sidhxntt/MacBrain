# Real-data eval

`make eval` asks the real answer pipeline your own questions over a copy of your
NotchBrain index and scores two things separately: did retrieval find the right
item, and did the answer state the right facts with a citation to it.

Your questions and the results stay on this Mac. Both are gitignored
(`eval/*.local.json`, `eval/results/`).

## 1. Fill in the questions

`eval/questions.local.json` is a template of about 30 entries built from
`question-to-ask.md`. Every user-specific field says `TODO`; an entry with any
`TODO` left (or a blank fact) is skipped and counted. Fill in 20–30 entries
whose answers you know. Never guess an expected answer: if you don't know it,
leave the entry as `TODO` or delete it. If the file is missing, copy
`eval/questions.example.json` (fake data, for the format only).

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

A `public` entry passes only when the answer cites no local evidence (leak check).

The rendered `### Sources` list is not part of the answer for fact matching, so a
fact is not satisfied by a cited title alone. Structured answers (counts, newest
item) carry no citations: give the title as a fact and leave `expectedItemTitle`
empty, unless you expect the answer to cite the item.

## 2. Run

Quit NotchBrain first so the index isn't mid-write, have Ollama running with
your chat model, then:

```sh
make eval
```

The harness copies `macbrain.sqlite` (+ `-wal`, `-shm`) and `local-sources.json`
from `~/Library/Application Support/MacBrain/` into a temporary directory and runs
against the copy, so your index is never modified. The response cache is
bypassed. It skips with a message when the database is missing or empty, the
questions file has no filled entries, or Ollama isn't ready.

| Variable | Default |
|---|---|
| `NOTCHBRAIN_EVAL_DATA_DIR` | `~/Library/Application Support/MacBrain` |
| `NOTCHBRAIN_EVAL_QUESTIONS` | `eval/questions.local.json` in this checkout |
| `NOTCHBRAIN_EVAL_RESULTS_DIR` | `eval/results` in this checkout |
| `NOTCHBRAIN_LIVE_CHAT_MODEL` | `qwen3:8b` |
| `NOTCHBRAIN_LIVE_EMBEDDING_MODEL` | `nomic-embed-text` |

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

| Metric | Meaning |
|---|---|
| hit@6, hit@16 | The expected item (title and connector) is among the first 6 / 16 ranked retrieval candidates. |
| Evidence hit | The expected item was among the evidence given to the model. |
| Answer correct | Every expected fact appears in the answer, the answer cites the expected item when `expectedItemTitle` is set, and a public answer cites nothing local. |
| Leak failures | Public questions whose answer cited local evidence. |

hit@k, evidence hit, and the citation check count only questions with an
`expectedItemTitle`. The JSON also records each question's route, terminal
category, and latency.
