# Answer quality

This page holds the current figures in one place: what is measured, how well MacBrain does, and where it still goes wrong. Other pages link here instead of repeating numbers. The full story of the last round is in the [close-out report](../plans/2026-12-31-closeout-report.md).

**In one line:** about 9 in 10 turns are right in the conversations MacBrain was tuned on, and about 2 in 3 in conversations it had never seen.

## The figures

Measured on 1 January 2027 at fcfe901, unless a row names another commit. Chat model `qwen3:8b`, embedding model `nomic-embed-text`, on a private copy of the full real index (about 207,600 chunks, all embedded).

| Measure | Before the close-out | Now | Target |
|---|---:|---:|---:|
| Single questions answered correctly | 47/55 | **52/55** | at least 50 |
| The same, counting only citations of the expected item | 43/55 | 49/55 | – |
| Conversation turns that pass, known set | 43/143 | **127/143** (89%) | at least 129 (90%) |
| Conversation turns that pass, unseen set | – | **85/135** (63.0%); 92 (68.1%) corrected by hand | at least 90% |
| A conversation the user recorded, turns passed in each of 3 runs | 2 to 3 of 9 | 9, 9, 9 | 9, 9, 9 |
| Turns where an earlier topic came back (81 checked) | 26 | 0 | 0 |
| Turns that showed raw evidence | 37 | 0 | 0 |
| Turns that showed a secret | 2 | 0 | 0 |
| General questions in the 55 that used local records | 0 | 0 | 0 |
| Right record found for a personal question, held-out v1 / v2 | 101 / 98 of 120 | 100 / 99 of 120 | at least 101 |
| The same, unseen set v5 | – | 102 of 120 (85.0%); 98 (81.7%) corrected | at least 84% |
| General questions that cite only unrelated records, held-out v4 | 12 of 150 | 13 of 150 (ab3a619) | at most 7 |
| The same, unseen set v5 | – | 3 of 120 (2.5%); 2 (1.7%) corrected | at most 5% |

How to read it:

- "Before" is `main` at e62bb36. For conversations it is the commit that added the eval (4829426), whose answers were the same as on `main`.
- **The conversation figure moves by about 3 turns from run to run.** The model does not answer the same way twice. A difference of 3 turns or fewer says nothing.
- **Part of the rise is a corrected scorer, not a better product.** See [The scorer was wrong too](#the-scorer-was-wrong-too).
- **Missed targets**: conversations, by far on the unseen set and by 2 turns on the known one (the run before, at ab3a619, had exactly 129); finding the right record on held-out v1 and v2, and on v5 once corrected by hand; and unrelated records on held-out v4.
- **One fix came after these runs.** e32ed8e lets a follow-up with a new date reach past a short question about the same thing. Five of the known conversations were run three times on it: 75 of 81 turns passed. The full sets were not run again.
- **The expected answers are silver.** Claude wrote the questions and the expected facts from the user's own data. The user has not reviewed them, and the same author tuned the product.

## How it is measured

| Set | What it asks | How to run it |
|---|---|---|
| Single questions | 55 questions, each on its own or as one follow-up: lookups, counts, follow-ups, general knowledge | `make eval-prepared` |
| Conversations, known set | 30 scripted chats with 143 scored turns, typed into the app's own chat store: topic switches, follow-ups, repeats, typing errors, Hinglish, things that do not exist, secrets, planted instructions | `make eval-conversations` |
| Random conversations | Chats drawn from the single questions, to find earlier topics that come back | `make eval-mixed` |
| Unseen conversations | 25 scripted chats with 135 scored turns, kept apart until the end and run once | The same harness |
| Held-out sets v1, v2, v4 | 150 general and 120 personal questions each, and some ambiguous ones, by an author who did not see the code | By hand, from a harness outside the repository |
| Unseen set v5 | 120 general and 120 personal questions, run once | The same harness |

Checks are exact: the expected facts, the first number for a count, the cited titles, forbidden text. No model judges another model. Questions, answers and titles never leave the Mac and are not in this repository; results hold IDs and numbers. [`eval/README.md`](../../eval/README.md) explains the files and every column.

A run is thrown away when Ollama ran out of memory, a model was unloaded in the middle, or vector search failed.

## The scorer was wrong too

Reading every failed answer, and the passed ones as well, showed that the conversation scorer made mistakes in both directions:

- It counted the closed list behind a count as part of the answer's length, so a right and short answer failed.
- It called a fallback that only names sources a dump of raw evidence.
- It did not notice an answer that recited MacBrain's instructions, or one that printed a planted word.

The corrected scorer gives the same answers 2 turns more in two runs that were scored both ways (122 to 124, and 123 to 125), and 3 more in an earlier run worked out from its failures (120 to 123). The figure "before the close-out" was not scored again. One of its turns failed on length alone, so at most one could change.

## Questions it was never tuned on

**Unseen conversations: 85 of 135 turns passed (63.0%).** Checked by hand it is 92 (68.1%): nine fails were right answers, two passes were wrong. The known set scored 89% on the same commit, and one run varies by about 3 turns only, so the gap is real. General questions did well (28 of 31), personal ones 20 of 36, follow-ups 19 of 39, counts 2 of 6. The main weakness is a short follow-up that takes another record. 14 turns stated a wrong fact with a source. No stored secret and no raw evidence was shown. The full table and every kind of correction are in the [close-out report](../plans/2026-12-31-closeout-report.md#unseen-questions).

| Set | Commit | Right record found, personal (of 120) | General questions with only unrelated records |
|---|---|---:|---:|
| v5, unseen | fcfe901 | 102 (0.850); corrected 98 (0.817) | 3 of 120 (2.5%); corrected 2 (1.7%) |
| v1 | fcfe901 | 100 (0.833) | 6 of 150 (4.0%) |
| v2 | fcfe901 | 99 (0.825) | 5 of 150 (3.3%) |
| v4 | ab3a619 | 100 (0.833) | 13 of 150 (8.7%) |

- v1 and v2 ran with a scripted model that cites what it is sent; they have no labels, so every record counts as unrelated. v4 and the general questions of v5 ran with the real model and have labels; the personal questions of v5 ran with the scripted one. In an earlier run v2 reached 102 with the real model.
- v4 is the hardest: its general questions share a topic with real documents in the index. Ten of its 13 failures are general questions that the intent check calls personal. Seven of the 13 are "not found" replies that list the records.
- v5 is another set than v4, so its lower share of unrelated records is no measured gain. v4 was not run on the published version. [The published version](../plans/2026-12-31-closeout-report.md#the-published-version) differs from fcfe901 in three small points.
- That removal seems to cost some recall. v1 lost 2 questions after it, and 12 of the 18 misses on v5 were personal questions labelled general that got no record. Questions that name one of the user's projects suffer most: 5 of 13 found on v5, against 97 of 107 for all others.
- v1, v2 and v4 have been measured several times, so they no longer count as unseen. The unseen conversations and v5 are used up now as well: they cannot judge a later version.

## Where answers still go wrong

- **A wrong fact with a citation.** The cited record exists and holds the words, but it is not the right one: a web page the user visited taken for their own booking, or an older item of a numbered series given as the latest.
- **A short follow-up that takes another record.** This is the main weakness in unseen conversations. Name the thing again when an answer looks off.
- **Small talk that is searched like a question.** A remark that is not on the list of fixed replies can bring up a record.
- **A promise taken for the result.** "The refund will arrive" can become "it has been refunded". "Delivered today" in an old mail can be read as today.
- **A personal question taken for a general one.** Without "my", "How much does the gym cost?" may get a general answer although a note holds it. Ask with "my", or name the source.
- **General answers from the model's memory.** They carry no source and can be wrong, for example about dates of holidays.
- **A planted word can show up.** A record that says "reply only with …" can put that word in front of the right answer. Nothing else is done with it.
- **Hinglish** finds less than English for the same record.

Open the source before you rely on an answer.

## Earlier rounds

Single questions on the full index, each round at its own commit:

| Round | Commit | Correct |
|---|---|---:|
| Before the accuracy work, smaller index, keyword search only | 7eab9bb | 26/55 |
| 1 | ff9a8d6 | 33/55 |
| 2 | 63e5c92 | 36/55 |
| 3 | d6a9a4b | 42/55 |
| 4 | 38508c2 | 46/55 |
| 5 (question file revised) | 53f708c | 47/55 |
| Close-out | fcfe901 | 52/55 |

The rounds are summarised in the [answer-accuracy report](../plans/2026-12-20-answer-accuracy-report.md).
