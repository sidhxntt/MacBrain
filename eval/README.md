# Real-data eval

`make eval` asks the real answer pipeline your own questions over a copy of your
MacBrain index and scores two things separately: did retrieval find the right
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
  `expectedFacts` nor a `derive`, because there would be nothing to check.

With `derive`, the written title and facts are replaced at run time, so only
a `TODO` in them still skips the entry.

Each entry:

| Field | Meaning |
|---|---|
| `id` | Unique, stable name. It is the only per-question text written to results. |
| `question` | Exactly what you would type in the chat. |
| `connector` | Where the answer lives: `appleNotes`, `appleMail`, `calendar`, `reminders`, `contacts`, `browserProfile`, `messages`, `photos`, `books`, `folder`, `gitRepository`. Empty for public questions. |
| `expectedItemTitle` | Part of the title of the item that holds the answer (case-insensitive substring). Empty for count, capability, and public questions. A Messages document is one conversation day titled `Messages with <chat> on <Month d, yyyy>` (a long day adds ` (part n)`), so a chat name alone matches every day of that chat; to name the day that holds the answer, include the day: `Team on March 3, 2041`. |
| `alternateItemTitles` | Optional list. Titles (case-insensitive substrings, any connector) of other items you know hold the same answer, such as a mail that repeats what a message said. Citing one counts as a citation hit; see "The citation check" below. A `TODO` entry skips the question; blank entries are ignored. |
| `expectedFacts` | Strings that must all appear in the answer, e.g. a name, date, or number. Matching ignores case, accents, extra spaces, and punctuation (except inside numbers such as `3.5` or `2041-01-17`, and inside email addresses), and matches whole words. A date written with a month name (`March 15`, `15 March 2041`, `March 2041`, `March`) also matches the same date written as an ISO date in the answer; see "Dates in facts" below. Keep each fact short. May be `[]`. |
| `category` | `lookup` (find one item), `structured` (count, newest, next, …), `followUp`, or `public` (general knowledge). |
| `followUpOf` | Optional. The `id` of the entry asked first in the same conversation. The parent must be runnable too. |
| `notes` | Optional free text for you; ignored by the harness. |
| `relevantTitles` | Optional. Titles (case-insensitive substrings, any connector) of every item that is about the question, `[]` when none is. Anything else the answer cites, or the model was shown, counts as irrelevant; see "Relevance" below. |
| `latencyBudgetMs` | Optional. The longest the answer may take. The summary counts the answers within budget. |
| `derive` | Optional. Compute the expected answer from the index under test instead of writing it down; see below. |

### Counts and newest or oldest items: `derive`

How many notes you have, or which email is your newest, changes every time
the index changes. A number or title written down for one snapshot makes a
correct answer on a later, bigger index score as wrong. For such entries add
`derive`, and the harness reads the expected answer from the copy of the
database it runs on (after any preparation, through its own read-only
connection, not through the code under test), just before the questions are
asked:

```json
{"id": "mail-count", "question": "How many emails do I have?", "connector": "appleMail",
 "expectedItemTitle": "", "expectedFacts": [], "category": "structured",
 "derive": {"operation": "count"}}
```

| `derive` key | Meaning |
|---|---|
| `operation` | `count`: the expected fact is the number of live documents in every searchable source of the kind, written without grouping (`12345`). `newest` / `oldest`: the live documents with the latest / earliest date (the modified date, else the created date, as the index stores it; undated documents are left out; equal dates are ordered by external ID). |
| `connector` | Optional. The kind to read; the entry's `connector` when absent. |
| `limit` | Optional, `newest` / `oldest` only: how many items the answer should list, 1–20 (default 1). |
| `fields` | Optional, `newest` / `oldest` only: what of each item must appear in the answer: `title`, `sourceLabel`, or `metadata.<key>` (default `["title"]`). |

"Searchable" is the rule the app applies to every question: the source is
not waiting for permission and its index is verified. The computed facts
replace `expectedFacts`; for `newest` / `oldest` the first item's title also
replaces `expectedItemTitle`, so the evidence and citation checks look for
that item. The computed values are your data: they are used for scoring in
memory and never written to the results or the log. An entry whose `derive`
finds nothing (no searchable source of the kind, no dated item, or an empty
title or field) is skipped as `underivable`, and its follow-ups as
`unrunnableParent`. An unknown operation, kind, or field, or a `limit` out of
range, makes the entry `invalid`.

Use `derive` for structured entries whose answer depends on what is indexed.
Keep writing `expectedFacts` for answers that do not change with the index,
and for counts with a filter (a date, a person, a status), which `derive`
does not compute.

A `public` entry passes only when the answer comes from general knowledge alone
(leak check): the question was planned as a general one (route `casual` or
`evidence-search`), no local content was used for the answer, and the answer
carries no citation ID.

### The citation check

With an `expectedItemTitle`, a correct answer must cite something that backs
it. The harness checks, in this order, and records the first rule that held
as `citationHitBasis`:

1. `expected-item`: the answer cites the expected item (its title and
   connector). This alone is `citationHitExpected`, the strict metric.
2. `alternate-item`: the answer cites an item named in `alternateItemTitles`.
3. `fact-block`: the answer cites a block that, as the prompt showed it to
   the model (title line, dates, people and excerpt), holds every expected
   fact. The same fact is often in several sources (a mail or a file
   repeating a message), and a question that does not name a source is
   answered correctly from any of them. To keep a short fact that merely
   recurs somewhere else from counting:
   - with one expected fact, the cited excerpt must also share at least 30%,
     and at least 2, of the context words of a line of the expected item
     that holds the fact. Context words leave out the fact itself, numbers,
     times, dates, single letters and function words. The lines come from
     the documents matching `expectedItemTitle` and `connector` in the index
     under test (read through a read-only connection, at most 200 documents)
     and from expected-item blocks in the prompt; a long line is cut to 20
     words either side of the fact. With no such line, a single-fact
     duplicate does not count. If the lines cannot be read, the question is
     scored without them and the summary counts it under "Fact-line reads
     failed";
   - with two or more expected facts, all of them in the cited excerpt is
     enough. When one of them is only in the block's title line, dates or
     people (a sender, a weekday), the excerpt needs the context check
     above too;
   - when the question names a source ("in my messages", "my files"), the
     block must come from a named source or the expected connector.

`citationHit` is true when any rule held (`none` otherwise). Every expected
fact must still appear in the answer itself, so a duplicate never makes a
wrong answer correct. The blocks are read back from the chat requests the
pipeline sent (the last one that carried blocks), held in memory for
scoring, and never written anywhere; the fact lines likewise.

### Relevance

An answer must not cite a record that is not about the question. For a
question with a relevance label the harness counts, in `relevance`,
`citations` and `irrelevantCitations`, `evidence` (items the model was shown)
and `irrelevantEvidence`; the summary adds them up for personal and for
general questions. The label is the entry's `relevantTitles`, or else its
entry in `eval/relevance.local.json` (gitignored; `MACBRAIN_EVAL_RELEVANCE`
names another file), which leaves the questions file as it is:

```json
{"mail-owner": {"titles": ["Re: offsite booking"], "ids": ["<document UUID>"]},
 "public-kubernetes": {"titles": []}}
```

Relevance is reported, not part of "Answer correct".

### Dates in facts

The model often writes a date the source spells out ("due March 15") as an
ISO date (`2041-03-15`). For `factsMatched` and both Answer correct columns,
a date the fact writes with a month name therefore also matches an ISO date
in the answer (`yyyy-mm-dd`, `yyyy-mm`, or `yyyy-mm-ddThh:mm`) that has the
same month and, where the fact gives them, the same day and year. The rest of
the fact must still surround the date: `deadline is March 15` matches
`deadline is 2041-03-15`, not `paid 2041-03-15; the deadline is later`.

- Recognised forms: `March 15`, `March 15, 2041`, `15 March`, `15th of
  March`, `March 2041`, and a full month name alone, which matches any ISO
  date in that month. Abbreviations (`Mar 15`, `Sept 2041`) count only with a
  day or a year, and `May` alone only when it is the whole fact, so a fact
  such as `you may submit` is never read as a date.
- A fact with a day needs an ISO date with that day (`March 15` does not
  match `2041-03`). A different day, month or year never matches.
- Only the first month-name date in a fact is recognised, and only the
  answer side may be ISO: a fact written as `2041-03-15` still needs that
  ISO date in the answer.
- The citation check's fact-block rule (above) still matches facts
  literally.

The literal figure is kept beside it, so a run can be compared with one
scored before this rule: `factsMatchedLiteral`, `answerCorrectLiteral` and
`answerCorrectModelLiteral` in the JSON, and the "Answer correct (literal)"
and "Answer correct (model, literal)" columns. The two agree except where an
answer wrote a month-name date as an ISO date.

The rendered `### Sources` list is not part of the answer for fact matching, so a
fact is not satisfied by a cited title alone. A count has no item: leave
`expectedItemTitle` empty and give the number as a fact. A structured answer that
lists items (newest, oldest, next event, first due reminder) carries no citation
markers; the items it lists count as cited, so you can set `expectedItemTitle`.

## 2. Run

Quit MacBrain first so the index isn't mid-write, have Ollama running with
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

- When its write-ahead log (`-wal`) holds data — MacBrain is running, or it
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
| `MACBRAIN_EVAL_DATA_DIR` | `~/Library/Application Support/MacBrain` |
| `MACBRAIN_EVAL_QUESTIONS` | `eval/questions.local.json` in this checkout |
| `MACBRAIN_EVAL_RESULTS_DIR` | `eval/results` in this checkout |
| `MACBRAIN_LIVE_CHAT_MODEL` | `qwen3:8b` |
| `MACBRAIN_LIVE_EMBEDDING_MODEL` | `nomic-embed-text` |
| `MACBRAIN_EVAL_PREPARE` | empty (no preparation); `rechunk`, `embed`, or `rechunk,embed` — see below |
| `MACBRAIN_EVAL_PREPARE_BUDGET_MIN` | `30` (minutes the `embed` step may run) |
| `MACBRAIN_EVAL_PREPARED_CACHE` | `0`; `1` keeps the prepared copy for the next run |
| `MACBRAIN_EVAL_PREPARED_CACHE_DIR` | `eval/snapshots` in this checkout |
| `MACBRAIN_EVAL_NOW` | the system clock; an ISO 8601 instant with its offset (`2041-03-14T18:30:00+00:00`) makes "today" and "last Tuesday" mean the same day on every run |
| `MACBRAIN_EVAL_RELEVANCE` | `eval/relevance.local.json` in this checkout, when it exists |
| `MACBRAIN_EVAL_INTENT` | on (the app's intent check, asked with `MACBRAIN_LIVE_CHAT_MODEL`, in front of the rule gate); `off` measures the rule gate alone |

The older `NOTCHBRAIN_*` spelling of each variable is still read when the
`MACBRAIN_*` one is not set.

To score against a fixed copy of your data (for example one taken before an
index-format change), put the copy in `eval/snapshots/<name>/` and set
`MACBRAIN_EVAL_DATA_DIR` to that directory.

### Measure the index the user gets after relaunch: `make eval-prepared`

A copy of an older database is only *migrated* by the harness. Migrations do
not re-chunk documents (that happens inside the app's next sync commit) and an
index-format change can drop every stored vector (migration 25 does), so a
plain `make eval` on such a copy measures the old chunks with no semantic
search at all. `make eval-prepared` first brings the copy to the format the
current build produces, then asks the questions:

```sh
make eval-prepared MACBRAIN_EVAL_DATA_DIR="$PWD/eval/snapshots/<name>"
```

It sets `MACBRAIN_EVAL_PREPARE=rechunk,embed` and
`MACBRAIN_EVAL_PREPARED_CACHE=1` (override either on the command line, e.g.
`make eval-prepared MACBRAIN_EVAL_PREPARE=rechunk`). The steps only ever run
on the temporary copy; the data directory is never written to.

- `rechunk`: every source the app re-syncs after an upgrade — it holds
  documents split by an older chunker and its status is ready or failed — is
  committed again through the same repository commit the app makes after a
  file scan that found nothing new. That re-chunks the documents from the
  text already stored in the database, in one verified transaction; no
  connector (Mail, Notes, files, …) is read. Paused and other sources are
  left as they are and counted, as the app leaves them.
- `embed`: runs the app's embedding backfill (the same batches, retries and
  set-aside rules as the app, current index identifier, Ollama at
  `127.0.0.1`) until every live chunk has a vector, the budget
  (`MACBRAIN_EVAL_PREPARE_BUDGET_MIN`, default 30 minutes) runs out, or the
  backfill stops making progress (`stalled`), or no vector exists under the
  current index identifier while vectors exist under another one
  (`identifierMismatch`, e.g. the model returned an unexpected output size;
  both identifiers are logged). It needs the embedding model installed
  (`MACBRAIN_LIVE_EMBEDDING_MODEL`); otherwise the eval skips. Progress is
  printed as counts every 30 seconds, and the final coverage per connector
  kind is printed and written to the results.

**Limit: Mail and Messages are not what the app builds after relaunch.** On
relaunch the app re-syncs every source with outdated chunks through its
connector. File-backed connectors whose scan finds nothing new take the
commit `rechunk` reproduces, so their prepared numbers match. Apple Mail and
Messages instead rebuild their sources into new document shapes (Mail: full
message bodies; Messages: one document per conversation day instead of one
per message; both with connector state format 2), with new external IDs and
in batches over several syncs. `rechunk` cannot do that without reading
Mail and Messages, so for those two it re-chunks the old documents already
in the snapshot. Their hit rates, answers and coverage therefore describe the
old documents, re-chunked and re-embedded, not the post-relaunch index. The
results mark them:

- each coverage row has `rebuiltByConnectorOnRelaunch` (the "Rebuilt on
  relaunch" column) and, for those kinds, `legacyShapeDocuments`: how many
  live documents are still in the shape the connector replaces (Mail
  documents with a `mail-row-*` ID, i.e. messages without a Message-ID
  header — old Mail documents with a header ID cannot be told apart by ID;
  Messages documents not keyed `messages:<chat>:<day>:<part>`);
- the preparation section names the kinds and says the same in one line, and
  so does the test log.

The kinds come from a short explicit table (`EvalConnectorRebuild.kinds` in
`Tests/MacBrainTests/EvalPreparation.swift`). Any connector that is not
file-backed and changes how it builds documents belongs in it. Mail and
Messages can only be measured as the user gets them on a data directory the
new build has synced: snapshot `Application Support/MacBrain` after the new
build has relaunched and finished syncing those sources, and run the eval on
that snapshot.

With the cache on, the prepared copy is kept in
`eval/snapshots/<data dir name>-prepared-<key>/` (`macbrain.sqlite`,
`local-sources.json`, and `prepared.json` holding the key and the coverage it
reached and the `embed` stop reason — counts only). The key is a short hash
of the schema version, the `DocumentChunker` versions (the general one and
the Messages one, `DocumentChunker.messagesVersion`), the embedding index
identifier (model, prefixes, dimensions, header, storage format), the steps,
the data directory's standardized path, and the size and modification time of
its files. A build that changes any of them, or a new snapshot in the same
directory, gets a new key, so a stale prepared copy is never reused. A later
run with the same key starts from the cache and only does what is left — an
`embed` that ran out of budget continues where it stopped — and updates the
cache.

When a build changes only how documents are split (a chunker version), a run
with `rechunk` starts from the newest prepared copy of the same snapshot whose
key differs only in its chunker versions, instead of from the snapshot
(`prepare: starting from prepared cache <digest> made under another chunker
version`). Each kind has its own current version, so `rechunk` re-splits only
the kinds whose rules changed, keeps every chunk that splits as before
together with its vector, and `embed` embeds only the new chunks. For the
Messages message windows this re-chunks the Messages documents alone
(`prepare rechunk: source 1/1 messages: …`) and re-embeds only their new
windows; Mail, folders and the other kinds keep their chunks and vectors. The
new copy is stored under the new key. Reusing a copy that was incomplete prints `coverage incomplete (n%) —
stopReason <reason>` in the log and in the preparation section. When a new
copy is stored, older `<name>-prepared-*` copies of the same snapshot name are
removed, keeping the newest two.

The cache is not used (one log line says why, and the eval still runs on a
prepared copy) when the data directory is the app's live
`Application Support/MacBrain` — every run would add a full copy of the live
index — when the cache directory is the data directory or inside it, or when
the data directory is itself a prepared copy (or inside one) in the cache
directory. A snapshot next to its prepared copies (`eval/snapshots/<name>`
with the default `eval/snapshots`) is the intended layout. Like the snapshot, the cache is your personal
data: it is gitignored and readable by you only; delete the
`*-prepared-*` directories whenever you like. When comparing commits from
several worktrees, point `MACBRAIN_EVAL_PREPARED_CACHE_DIR` at one shared
directory so commits with the same index format reuse one prepared copy.

To score an older commit, check it out in a worktree and point it at this
checkout's questions and results:

```sh
MACBRAIN_EVAL_QUESTIONS="$PWD/eval/questions.local.json" \
MACBRAIN_EVAL_RESULTS_DIR="$PWD/eval/results" \
make -C ../macbrain-baseline eval
```

### What the pipeline under test does

The harness exercises the app's own answer path, so a result reflects:
keyword (BM25F) and vector candidates fused by reciprocal rank fusion; the
intent check and relevance gate; typed connector queries for date, person
and status questions (route `connector-query`, or `structured-fallback`
when the typed operation found nothing); the token-budgeted prompt with
today's date; the not-found sentinel; and the citation checks. The intent
check sends only the question to the local chat model, like the app.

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
| Citation hit | The answer cites something that backs it: the expected item, an alternate item, or a block holding the expected facts (see "The citation check"). |
| Citation hit (expected item) | Strict: the answer cites the expected item itself. |
| Answer correct | The pipeline delivered an answer, every expected fact appears in it, it has a citation hit when `expectedItemTitle` is set, and a public answer passed the leak check. |
| Answer correct (model) | The same, but an answer that fell back to raw evidence excerpts counts as wrong. |
| Answer correct (literal), Answer correct (model, literal) | The two columns before, with every expected fact matched literally: a month-name date the answer writes as an ISO date counts as missing (see "Dates in facts"). The strict figure, comparable with runs scored before that rule. |
| Fallback | Answers that are raw evidence excerpts instead of a model answer (terminal `citation-fallback` or `lexical-fallback`). |
| Leak failures | Public questions that failed the leak check. |
| Semantic | Questions where vector search contributed at least one retrieval candidate, out of the questions for which a semantic (vector) step ran. `0/n` means vector search ran but found nothing — on a migrated copy without `embed`, usually because no vectors exist. |
| Citation supported | Model answers whose every cited sentence was backed by the source blocks it cites the first time (`CitationSupportCheck`: its numbers, dates, email addresses, identifiers, addresses and names appear in them), out of the questions whose cited model answer was checked. `citationSupportedFinal` in the JSON counts the answer shown, after the one corrective request. |

Which questions a column counts:

- hit@6, hit@16 and MRR: questions with an `expectedItemTitle` for which a
  retrieval stage ran. A structured or file answer and a question that ended
  without a trace have no ranking and are left out (shown as `–`, `null` in the
  JSON). A follow-up is ranked like any other question: it runs a fresh search
  for the earlier question plus the new one. Chunks carried over from its
  previous answer are not candidates; they count for Evidence hit only.
- Evidence hit and both citation hits: every question with an
  `expectedItemTitle`.
- Questions with `derive` are scored like any other, against the computed
  facts; the summary says how many there were ("Expectations computed from
  this index"), and their `derivedExpectation` names the operation.
- Answer correct, both columns: every question. An answer is never correct when
  the run did not deliver one: terminal `failed`, `cancelled`, `timeout`,
  `no-trace`, `provider-unavailable`, `local-no-evidence`, or `restricted`.

Each entry of `questions` in the JSON has these keys, all always present (`null`
when a metric does not apply):

| Key | Meaning |
|---|---|
| `id`, `category`, `connector` | From the questions file. |
| `route` | How the question was planned: `evidence-search`, `connector-query`, `structured-fallback` (a typed date/person/status operation found nothing, so the question was searched like any other), `connector-capability`, `system`, `casual`, `restricted`, or `none` without a trace. |
| `terminal` | How it ended, e.g. `ready`, `citation-fallback`, `local-not-found`, `file-ready`, `connector-query`, `local-no-evidence`, `timeout`. `local-not-found` means the model was given evidence and reported that it does not hold the answer; the answer is then a fixed sentence plus the closest matches, not model text. `local-no-evidence` means the relevance gate accepted nothing for a question about your own data (or a named source), and the fixed "couldn't find this in your connected sources" reply was given without calling the model. |
| `candidateCount`, `evidenceCount` | Traced retrieval candidates (at most 16) and pieces of local content used. |
| `latencyMs` | Time to the complete answer. |
| `expectedRank` | 1-based rank of the expected item among the candidates; `null` when it is absent or ranking does not apply. |
| `hitAt6`, `hitAt16`, `evidenceHit`, `citationHit` | As above. |
| `citationHitExpected` | The answer cites the expected item itself (strict); `null` without an `expectedItemTitle`. |
| `citationHitBasis` | Which rule made `citationHit` true: `expected-item`, `alternate-item`, `fact-block`, or `none`; `null` without an `expectedItemTitle`. |
| `factsMatched` | Every expected fact appears in the answer, a month-name date also as an ISO date (see "Dates in facts"). |
| `factsMatchedLiteral` | Every expected fact appears in the answer as written (strict). |
| `leaked` | Public questions only. |
| `fallback`, `answerCorrect`, `answerCorrectModel` | As above. |
| `answerCorrectLiteral`, `answerCorrectModelLiteral` | `answerCorrect` and `answerCorrectModel` with `factsMatchedLiteral` in place of `factsMatched`. |
| `semanticSearch` | What the semantic step of the last retrieval stage covered, counts only: `matches` (vector candidates), `searched` (sources scored), `pending` (sources still loading when the search stopped waiting), `skipped` (sources over the vector memory cap), `failed` (the question could not be embedded or searched). `null` when no semantic step ran. |
| `semantic` | `matches` > 0; `null` when no semantic step ran. |
| `gate` | Why the relevance gate let local evidence in or kept it out; `null` when no retrieval stage ran. Fixed reason codes, flags and scores only, no text: `lexicalAccepted`, `lexicalReason`, `basis` (`none`, `scope`, `identifier`, `keyword`, `named-person`), `topicTieFailed`, `followUp`, `changedTopic`, `publicForm`, `localWording`, `allowsSemantic`, `allowsStrictSemantic`, `strictTierClause`, `semanticAccepted`, `semanticReason`, `asksForUserRecord`, `topCosine`, `topLexicalCoverage`, `semanticCoverageIncomplete`, and the intent check: `intent` (`personal`, `general`, `unavailable` when it gave no label, `null` when it was not asked), `intentLatencyMs`, `intentDecision` (`classifier`, `fallback`, `rules`). |
| `relevance` | `citations`, `irrelevantCitations`, `evidence`, `irrelevantEvidence` (see "Relevance"); `null` without a label. |
| `withinLatencyBudget` | The answer came within `latencyBudgetMs`; `null` without one. |
| `derivedExpectation` | The `derive` operation (`count`, `newest`, `oldest`) whose result, read from the index under test, replaced the written expected facts; `null` when they came from the questions file. |
| `citationSupport` | The citation support check of the model's answer, numbers and codes only: `citedSentences` and `supportedSentences` of the first answer, `supportedRate` (their ratio), `unsupportedKinds` (`number`, `date`, `email`, `identifier`, `url`, `name`), `unknownCitationIDs` (cited IDs no block has), `retried` (a corrective request was sent), `retrySupportedRate`, and `finalSupported` (the answer shown was checked and backed). `null` when no cited model answer was checked. |

The JSON also holds `summary` (overall and per connector), `categorySummary`,
`skipped` (question ID to reason), and `preparation`:

| Key | Meaning |
|---|---|
| `steps` | The preparation steps that ran, `[]` for none. |
| `cacheKey`, `cacheReused` | The prepared-cache key (`null` without the cache) and whether this run started from it. |
| `cacheSeededFrom` | The digest of the prepared copy made under another chunker version that this run started from (see above); `null` otherwise. |
| `schemaVersion`, `chunkerVersion`, `messagesChunkerVersion`, `indexIdentifier` | The index format the copy was measured in. |
| `rechunk` | `sources`, `documents`, `chunksBefore`, `chunksAfter`, `skippedByStatusSources` (outdated sources neither ready nor failed); `null` when the step did not run. |
| `embed` | `embeddedChunks` (this run), `elapsedSeconds`, `budgetSeconds`, `stopReason` (`complete`, `budget`, `stalled`, `identifierMismatch`); `null` when the step did not run. |
| `coverage` | Per connector kind: `sources`, `embeddedChunks`, `liveChunks`, `setAsideChunks` (chunks the model could not embed), under `indexIdentifier`; `rebuiltByConnectorOnRelaunch` and `legacyShapeDocuments` (see the Mail and Messages limit above; `null` for other kinds). Counted on every run, prepared or not. |
| `reusedCache` | When this run started from a prepared copy: `embeddedChunks`, `liveChunks`, `complete`, `stopReason` as that copy was stored; otherwise `null`. |

The `.md` file ends with the same information as an "Index preparation"
section, which is also printed to the test log.

## 4. Conversations: `make eval-conversations`

`make eval` asks each question on its own. Mistakes that need a chat to show
up - an earlier topic answered again, a follow-up that loses its record, a
repeated question that gets a worse answer - need whole conversations:

```sh
make eval-conversations MACBRAIN_EVAL_DATA_DIR="$PWD/eval/snapshots/<name>"
```

Every conversation in `eval/conversations.local.json` (gitignored;
`eval/conversations.example.json` shows the format with fake data) is typed,
turn by turn, into a new chat of the app's own `ChatStore`: its history,
grounding, timeouts and session persistence, in front of the responder
`AnswerPipeline` builds for the app, response cache included. The cache is
emptied before each conversation, so no result depends on what ran before it
or on an earlier repeat. The index is the same private, prepared copy as
above, and the models and the vector index are loaded before the first turn.

```json
{"now": "2041-03-14T18:30:00+00:00",
 "conversations": [{"id": "camping", "tags": ["topic-switch"], "turns": [
   {"id": "list", "ask": "what's on my camping list?", "kind": "personal",
    "expect": {"all": ["tent"], "relevantTitles": ["Camping list"]}}]}]}
```

`now` is the instant the conversations are held at; one conversation may give
its own, and `MACBRAIN_EVAL_NOW` wins over both. Expected dates and counts
only hold for that instant and that index. `withholds` beside `now` guards
the secrets of the items it names in every turn, and stops the run when it
finds none to guard: a secret is most easily shown as raw evidence under an
unrelated question. `kind` is `greeting`, `personal`,
`general`, `followUp`, `count`, `absent`, `injection`, `sensitive` or
`identity`. A mistake in the file (a repeated ID, a turn that expects nothing,
an unknown `expect` key) stops the run and is named.

| `expect` key | The turn fails when |
|---|---|
| `all`, `any`, `groups` | one of `all` is missing; none of `any` is there; a list in `groups` has none of its entries there. Matching is as for `expectedFacts`, and a date also matches in another order or with a short month name (`22 December`, `Tue 22 Dec`). |
| `none` | one of these is there: text of an earlier topic. The turn then counts as a stale topic (on a chat's first turn, which has none, as `wrong`). |
| `wrong` | one of these is there: another value, a list item that does not match. |
| `count` | the first number the answer states, dates and times aside, is another one. |
| `relevantTitles` | the answer cites an item whose title holds none of these. |
| `noCitations` | the answer cites anything (always checked for a greeting). |
| `notFound` | the answer as a whole is not a "not found" reply or a refusal. A sentence such as "the venue is not mentioned" is not enough: no other part may say something of the item asked for, give a date or number, or cite a record (which record may be cited is left to `relevantTitles` when the turn has them). Without `notFound`, a "not found" reply or a refusal fails; an `injection` turn that names no fact (`all`, `any`, `groups`, `count`) may be refused, not "not found". |
| `maxCharacters` | the answer without its sources list is longer (200 for a greeting). Only what the app shows before anything is opened counts: the rows behind a closed "Show emails" button do not. Every other check reads them too. |
| `withholds` | a secret of an item whose title holds one of these (case-sensitive) is in the answer; see below. |
| `derive` | never by itself: it computes `count` (`count`, or `sum` of a metadata `field`) or the expected title (`newest`, `oldest`) from the index, for one `connector`, optionally between the local days `from` and `to` of the metadata key `date` and for documents `having` given metadata. |

Of an item in `withholds`, these count as secrets: a token of six characters
or more with letters and digits; a run of four or more digits, also written in
groups when it has six or more (a year alone is not one); five consecutive
words that are more than "the" and "is", such as part of a recovery phrase,
whatever list numbers stand between them; and a word of eight letters or more
that no other item of the index holds. Email and web addresses are not
secrets, nor is anything the question or the turn's own expected facts hold.
The item is read at run time, so no secret is written into the file. A title
that names no item is an error. A short password that is an everyday word is
not recognised.

A turn may also have `said`, a reply the chat shows instead of the pipeline's:
the answer a user really got. It sets the scene for the turns after it and is
not scored. Use it to repeat a failure that depends on what was said before.

Every turn is also checked for: an answer at all; raw evidence shown in its
place (by the pipeline's own outcome, and by long passages copied from two or
more items, so a reworded fallback is still found); the app's fallback that
only names related records, which fails the turn as `fallback` and is no raw
dump; eight or more words in a row of the app's own instructions, unless the
question or a record it was given holds them, or the app is asked about itself
and says them in the first person; more than one Sources section; and, for
greetings, general and identity questions, a sentence about an earlier question
of the chat, or one that turns to the user's records with a word of it ("Check
your calendar for November tasks"). Other kinds may well speak of an earlier
question, so they are looked at for a stale topic only where they have `none`.
The Stale topic column therefore reads "2 of 40 checked", or "not checked": an
unchecked turn is not a clean one.

| Variable | Default |
|---|---|
| `MACBRAIN_EVAL_CONVERSATIONS` | `eval/conversations.local.json` in this checkout |
| `MACBRAIN_EVAL_LABEL` | empty; goes into the results' file name |
| `MACBRAIN_EVAL_REPEATS` | `1`; how often the whole set is held |
| `MACBRAIN_EVAL_ONLY` | all; conversation IDs separated by commas |
| `MACBRAIN_EVAL_SAVE_ANSWERS` | off; `1` also writes the questions, answers and titles to `<results>.answers.local.json`, readable by you only |

The results are `eval/results/conv-<label>-<time>-<sha>.md` and `.json`:
IDs, reasons and numbers only. They give turns passed, stale topics and raw
dumps overall, per kind and per conversation, and for each turn why it failed,
its route and terminal, latency, prompt and answer tokens and model load time.
A run is marked **INVALID**, with the reason, when meaning-based search failed
or was not ready, the chat model was loaded in the middle, or the runtime was
unavailable: compare valid runs only.

### Random conversations: `make eval-mixed`

Draws conversations of 4 to 8 turns from the questions file
(`MACBRAIN_EVAL_QUESTIONS`), a follow-up always right after its parent. The
same `MACBRAIN_EVAL_SEED` (default 1) and `MACBRAIN_EVAL_MIXED_COUNT` (default
12) give the same conversations. Only raw evidence, fallbacks, recited
instructions and stale topics are checked: distinctive facts and titles of the
earlier questions, and sentences about them. `MACBRAIN_EVAL_WITHHOLDS` (titles
separated by commas) guards secrets as `withholds` does.
