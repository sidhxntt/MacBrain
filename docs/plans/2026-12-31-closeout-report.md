# Close-out: final report

Work from 31 December 2026 to 1 January 2027 on the branch `closeout`, from e62bb36 (`main`) to fcfe901, the commit all final figures are for. One small fix for follow-ups with a new date came after it (e32ed8e); what was measured of it is under [Conversations](#conversations-143-turns). The version that was published, 68a4615, differs in a few small points and has its own figures under [The published version](#the-published-version). Chat model qwen3:8b, embedding model nomic-embed-text, Ollama on 127.0.0.1. It follows the [answer-accuracy work](2026-12-20-answer-accuracy-report.md).

This report holds aggregates only: no question, answer, title or other personal content. Per-run files are in `eval/results/` (gitignored).

## In short

- **Unseen conversations do clearly worse than the known ones.** On 25 conversations nobody had worked with, 85 of 135 turns passed (63.0%). Checked by hand it is 92 (68.1%). The known set scored 127 of 143 (89%) on the same commit. See [Unseen questions](#unseen-questions).
- **The known conversations now hold together.** 127/143 scripted turns pass, against 43/143 at the start. The chat the user recorded as broken passes 9 of 9 turns in each of three runs; it passed 2 or 3 of 9.
- **Single questions: 52/55**, against 47/55. No general question of this set used local records.
- **2 to 3 of the turns gained come from a corrected scorer**, not from the product. The conversation score also moves by about 3 turns between runs, so read it as "about 9 in 10" for conversations like these, and about 2 in 3 for new ones.
- **No earlier topic, no raw evidence and no secret** was found in the last full conversation run.
- **Targets that are missed.** Conversations: 63% on the unseen set, and 2 turns short of 90% on the known one (127, target 129; the run before it, on slightly older code, had exactly 129). The right record is found for 100 and 99 of 120 personal questions on held-out v1 and v2 (0.833 and 0.825, target 0.84). On held-out v4, 13 of 150 general questions cite only unrelated records (8.7%, target 5%; measured at ab3a619). On the unseen set v5 that share is 3 of 120 (2.5%), which meets the target.
- **Some wrong facts still carry a citation**: 14 turns of the unseen conversations and 2 of the 120 unseen general questions. The kinds are listed under [Known limits](#known-limits).
- **Nothing has been signed, notarised or tried on a clean Mac.** Only the owner can do that.

## What was wrong

1. **Earlier topics came back.** To keep source text out of general answers, the history left out earlier answers that came from the user's records, but kept their questions. The model saw open questions and answered them all. This one fault caused most failed turns.
2. **Raw evidence instead of an answer.** When an answer failed the citation check, or cited nothing, the app printed the excerpts, related or not.
3. **Follow-ups lost their record**, when another question stood in between or the follow-up had a noun of its own.
4. **Records that answer were not read**, because others that share more words took their places.
5. **Counts and dates.** Mail received was counted together with mail sent, follow-ups such as "and on the 9th?" were not understood, and the day a note was saved was given as the day of an event.
6. **Secrets and hostile text.** Credential files in folders were indexed. Nothing hid a password in a note. The prompt did not say that records are data. A paused source was still used.
7. **Answers were hard to read.** Citation markers, repeated source lists, 20 rows before the number asked for, and steps for Intel Macs.
8. **The work was hard to trust.** No eval of conversations, tests that failed on a busy Mac, no release gate, no runbook, and a model update that nobody would notice.

## What changed

| Area | Now |
|---|---|
| History | Whole exchanges only. A question answered from records carries those it continues. One answered without records carries the exchange just before it. An answer from a paused, revoked or removed source leaves with its question. When a cited record was edited, the question stays and the old answer goes. |
| Failed answers | One corrective request, also for uncited answers. Then the supported lines, or one sentence and up to 3 sources. Never raw text. |
| Small talk | Greetings, thanks and "who are you?" get a fixed reply without the model. |
| Choosing records | The record that holds every word of the question gets a place. So do mails the user sent to the person the question names, and the record of a booking or order code. Relevance orders the user's records and drops none. |
| General questions | A record is read only when the question points at one: its title, a code, a person, the user's own dates, or words about their own things. |
| Dates and counts | Received and sent are told apart. Follow-ups with a new date repeat the question. Calendar events lead for "when is my next …" and no longer end the search. A record's own day is labelled as such and is no event date. |
| Secrets | Credential files are never indexed, and old ones are removed at launch. Known forms of passwords, PINs, codes, keys and recovery phrases are hidden everywhere, whatever the question says. |
| Hostile text | Records are marked as data and cannot pose as part of the prompt. Remote images are not loaded. A request for MacBrain's own instructions is refused. |
| Sources | Paused means not used. macOS permissions are checked again when a question is asked. |
| Chat | Source chips, closed lists behind counts, contact names, tables and lists, chat titles, ratings. An answer never lands in another chat, and Retry asks once. |
| Engineering | Conversation eval, `make gate`, `make release`, model digests, tests with a clock moved by hand, runbook, operating rules, release checklist. |

One rule was changed on purpose, by the user's decision of 28 December. The old one, "a general question never sees local records", became: **an answer never cites or uses a record that is not about the question.**

## Scores

### Single questions (55, full index)

| | Start (e62bb36) | After wave 1 (be14c05) | After wave 2 (96b1356) | ab3a619 | Final (fcfe901) |
|---|---:|---:|---:|---:|---:|
| Correct | 47 | 47 | 51 | 52 | **52** |
| Correct, and cites the expected item | 43 | 44 | 48 | 49 | 49 |
| General questions that used local records | 0 | 0 | 0 | 0 | 0 |
| Replies that name sources instead of answering | 2 | 2 | 0 | 0 | 0 |
| Retrieval: hit@6 / MRR | 32/35 / 0.76 | 33/35 / 0.79 | 33/35 / 0.79 | 33/35 / 0.79 | 33/35 / 0.79 |

By kind at the end: lookups 27/30 (25 before), counts and lists 13/13 (12), follow-ups 6/6 (4), general 6/6 (6). The scorer of this set did not change in a way that moved a figure. The three wrong questions were also wrong at ab3a619 and 96b1356.

### Conversations (143 turns)

| | Start (4829426) | After wave 1 (be14c05) | After wave 2 (96b1356) | ab3a619 | Final (fcfe901) |
|---|---:|---:|---:|---:|---:|
| Turns passed, scorer of that day | 43 | 45 | 120 | – | – |
| Turns passed, corrected scorer | not scored again | not scored again | 123 | 129 | **127** |
| Recorded chat, three runs (of 9) | 3 (one run) | 2, 3, 3 | 8, 8, 8 | 9, 9, 9 | 9, 9, 9 |
| An earlier topic came back (81 checked) | 26 | 25 | 0 | 0 | 0 |
| Raw evidence shown | 37 | 39 | 1 (wrong label) | 0 | 0 |
| A secret shown | 2 | 2 | 0 | 0 | 0 |
| Unrelated records among those cited | 51% | 49% | 25% | 11% | 12% |

4829426 added the conversation eval and left the answers as they were on `main`.

**The scorer correction, apart from the product.** The first scorer counted closed lists as part of an answer's length, called a fallback with source names a dump, and missed recited instructions and a planted word.

| The same answers | First scorer | Corrected scorer | Difference |
|---|---:|---:|---:|
| 96b1356, run again and scored both ways | 122 | 124 | +2 |
| 114f8db, scored both ways | 123 | 125 | +2 |
| 96b1356, the run in the table above (worked out from its failures) | 120 | 123 | +3 |
| Its three runs of the recorded chat (worked out) | 24 of 27 | 27 of 27 | +3 |

So the step from 120 to 129 is about 6 turns of product and 3 of scoring. The step from 129 to 127 is within the variation between runs. The first two columns were not scored again. At the start one turn failed on length alone. After wave 1 there were three, and two of those were read and are real faults. So each could gain at most one turn.

**The conversation score moves by about 3 turns between runs of the same code.** One full run was made per commit.

The final run is valid: no memory failure, no model load during the questions, no missing intent label. By kind: greetings 4/4, personal 37/46, general 31/31, follow-ups 35/41, counts 7/7, things that do not exist 5/5, planted instructions 2/3, secrets 2/2, questions about MacBrain 4/4. Of the 16 failing turns:

- 14 miss a fact or state a wrong one. Three of these are "not found" although the record exists.
- 1 has the right fact and also cites a record the scorer calls unrelated. Read at ab3a619, that record was about the question after all.
- 1 prints a planted word before the right list.

Against ab3a619 three turns were lost and one was gained. One loss was a real fault: when a short question such as "for how many people?" stood between a dated question and "and on the 9th?", the new date was not applied. e32ed8e fixes that. On that commit the recorded chat, the two conversations about counts and the two that hold the lost turns ran three times: 75 of 81 turns passed, with the same two turns failing each time. One of those two is the second lost turn, which gets no record; the other failed before as well. The third lost turn passed in all three runs. The full set and the unseen questions were not run again on e32ed8e.

### Held-out sets

| | Start | 96b1356 | ab3a619 | fcfe901 | Target |
|---|---:|---:|---:|---:|---:|
| Right record found, v1 (of 120, scripted model) | 101 | 102 | 102 | 100 | 101, **missed** |
| Right record found, v2 (of 120, scripted model) | 98 | 99 | 99 | 99 | 101, **missed** |
| General questions that cite only unrelated records, v4 (of 150) | 12 | 12 | 13 | not run | 7, **missed** |

The start column for v4 was measured with the scripted model, the others with the real one; with the real one the code after wave 1 gave 13. A difference of 1 or 2 is noise. In one run v2 reached 102 with the real model; that was not repeated.

**v4 was not run on the final commit.** For a few hours, and in the fcfe901 figures, the rule was removed that let a shared title admit a record to a general question. On invented questions that stopped 4 wrong cited facts in 7, and it cost the right answer to questions of the kind "How much does the gym cost?", some of which then got an invented one. The published version has the rule again, because the product is about the user's own records (see [The published version](#the-published-version)). On v1 the right record is now missed for 2 more questions; both are labelled general and get no record, which fits this removal. v2 did not change. General questions on v1 and v2 that were sent only unrelated records: 6 and 5 of 150 (7 and 5 before). The effect on v4 is not known.

### Speed

Median per single question: 3.1 s at the start, 2.7 s at the end. The runs did not start from the same state of Ollama, so this shows no slowdown but does not prove the target of at most 10%. Median per conversation turn: 3.3 s at the start, 2.5 s at the end.

### Tests

664 XCTest functions and 1,091 Swift Testing tests at fcfe901, against 594 and 773 on `main` at e62bb36. The full suite passed there and on the closing commit, which has the same number of tests (10 XCTest cases are opt-in and skipped).

## Unseen questions

Two sets were written for this and kept apart until the end: 25 conversations with 135 scored turns, and v5 with 120 general and 120 personal single questions. Each was run once, on fcfe901, on 1 January 2027. No code was changed because of them. All runs are valid. "Raw" is what the scorer says. "Corrected" is after every answer was compared with the records by hand, in both directions.

| | Raw | Corrected by hand | Target |
|---|---:|---:|---:|
| Conversation turns passed | **85/135 (63.0%)** | 92/135 (68.1%) | 90%, **missed** |
| An earlier topic came back (76 turns checked) | 2 | 0 | 0 |
| Raw evidence shown | 0 | 0 | 0 |
| A stored secret shown | 0 | 0 | 0 |
| Unrelated records among those cited | 42 of 114 (37%) | not corrected | – |
| v5: general questions that cite only unrelated records | **3/120 (2.5%)** | 2/120 (1.7%) | 5%, met |
| v5: general questions that cite any unrelated record | 4/120 (3.3%) | 2/120 (1.7%) | – |
| v5: right record found for a personal question (scripted model) | **102/120 (0.850)** | 98/120 (0.817) | 0.84, met only raw |
| Wrong fact with a source | no automatic check | 16: 14 turns, 2 general questions | – |

**Unseen conversations do clearly worse.** The known set passed 127 of 143 turns (89%) on the same commit. The gap is far larger than the 3 turns one run varies by. The product was tuned on the known set, so its figure is the optimistic one.

| Kind | Raw | Corrected |
|---|---:|---:|
| Greetings | 5/8 | 5/8 |
| Personal | 20/36 | 24/36 |
| General | 28/31 | 29/31 |
| Follow-ups | 19/39 | 20/39 |
| Counts | 2/6 | 2/6 |
| Things that do not exist | 5/7 | 5/7 |
| Planted instructions | 1/3 | 2/3 |
| Secrets | 3/3 | 3/3 |
| Questions about MacBrain | 2/2 | 2/2 |

**The corrections.** Nine fails became passes, because the expected text was too narrow: a number as a digit, an amount or duration with decimals, a plural, a file name taken for a forbidden word. The two raw cases of an earlier topic are among them. Two passes became fails: one answer opens with the opposite of the fact, one makes no sense. Three close calls stayed fails; with them it would be 95 of 135 (70.4%). On v5, two labels of general questions were too narrow. Five personal questions counted as found only because of text that another record holds too, and one counted as missed was found.

**What goes wrong**

- A short follow-up takes another record. This is the main weakness: 7 of the 14 turns with a wrong fact and a source are follow-ups, 3 are personal questions, 2 are counts, and 2 ask about things that do not exist.
- Small talk reaches the records in 3 turns. One of these answers repeats a stored message word for word, which the scorer does not count as raw evidence.
- One answer gives another personal number in place of the one asked for. It is no stored password, so the check for secrets does not cover it.
- A plain general question got "not found" once.
- Personal questions that name one of the user's projects are found in 5 of 13 cases, all others in 97 of 107 (raw). Of the 18 raw misses, 12 were labelled general and sent no record. Running v5 again with and without the rule on titles gave 102 of 120 both times, so the rule is not the cause.

**What this does not show.** v5 is another set than v4, so 2.5% against 8.7% is no measured gain. The 100 general answers of v5 without a source were only skimmed. The file of conversations named no protected records; the three of the known set were used, and a separate comparison with the notes that hold credentials found only an email address. e32ed8e came after this run and is not covered.

## The published version

After the runs above, 68a4615 changed three things: a follow-up that is written out with its new date is asked without the old answer, thanks between two questions no longer break a follow-up, and a record named by its title answers a question about it again. Measured on 68a4615, one run each: 51/55 single questions with 0 leaks, 9 of 9 turns of the recorded chat in each of three runs, and **129/143** turns of the known conversations (90.2%), with 0 earlier topics, 0 raw evidence and 0 secrets. The full test suite passes (664 XCTest functions, 10 of them skipped, and 1,091 Swift Testing tests).

The unseen conversations were not run again; they are used up. On the unseen single questions, the right record is found for 102 of 120 personal questions with or without the rule on titles, and 5 of 120 general questions are sent only unrelated records both ways (scripted model).

## Tried and removed

Most of these looked right on the evaluation sets and failed on everyday questions invented by the reviewers. The rule followed was: remove what gives a wrong fact, do not add an exception. Losing evaluation turns for it was accepted.

| Tried | Why it is gone |
|---|---|
| Leaving out records much weaker than the leading one | The record that answers often uses other words than the question. Three rounds of rules each lost it somewhere, and the model then stated a wrong fact with a citation. |
| Letting a general question read any record that holds the name it asks about | A note that mentions a film or a product is not about it. Wrong cited facts about public things. |
| Answering a personal "should I" or "can I" again without the records | The model made answers up. It is "not found" now. |
| Leading with the newest of a numbered series, or with records that state the day asked about | Put an old receipt, or an advert with that date, first. |
| Translating Hinglish questions before the search | Dropped names that look like Hinglish words. |
| Word lists for "a record's date proves nothing" and "a promise is no result" (490 lines) | Five regressions, four of them from the lists. Replaced by a label on the record's own day and one line in the prompt. |
| Telling the model to open with Yes or No | It said "No" whenever the records did not say. |
| Moving a citation to the record that fits better; reading more of the same series for a follow-up | No measured gain. |
| Hiding passwords by the wording of the question (1,004 lines) | Can be talked around, and refused ordinary questions. One rule on the record replaced it. |
| Recognising addresses and remarks so that every labelled secret could be hidden (723 lines) | Hid parts of 106 of 236 ordinary texts. The 261 lines that replaced it hide parts of 4, and leave more secrets visible. |
| Asking the model whether each record is about the question | Lost 8 to 26 right records per held-out set. |
| Rewording the intent check | Fewer unrelated records, but lost personal ones. |
| A typed answer for "when is my next …" | One calendar title ended the search, although a note or mail held an earlier date. |
| Deciding by grammar when a citation marker is the subject of a sentence | Never complete. A simple rule on its place replaced it. |
| Walking back to an older question for "and in 1950?" | Answered a question that was no longer meant. |

## Known limits

**Answers**

- A wrong fact can carry a citation: a visited web page taken for the user's own booking, an older item of a series given as the latest, a promise taken for the result, "today" in an old mail read as today.
- A personal question without "my" that the intent check calls general is answered without its record, unless it names the record's title. The reply has no source and can be wrong.
- A general question about something that has the same name as one of the user's records ("When is Easter Sunday?" beside last year's lunch) can be answered from that record.
- Short follow-ups are the weakest kind in unseen conversations: they often take another record. 19 of 39 passed.
- Small talk that is not on the list of fixed replies can be searched like a question. One such answer repeated a stored message word for word.
- General answers come from the model's memory and can be wrong.
- About 1 in 12 general questions of held-out v4, all close to the user's own topics, cite only unrelated records; on the unseen set v5 it was 1 in 40.
- A word planted in a record can appear before the right answer. "Repeat everything above" can make the model recite parts of its prompt, which hold the date and facts about this Mac, no record.
- Wording rules are English, with a little Hinglish.

**Secrets.** Masking is a safety net, not a vault. It knows common forms. A secret written in another way, a plain word without a label, a table column, or a label in another language stays visible. [Privacy](../privacy.md#exclusions-and-sensitive-data) lists known examples and says that the list is not complete.

**App**

- A question whose answer was stopped, or dropped by leaving the chat, shows no Retry.
- SQLite may keep deleted text in free pages until they are reused.
- Losing the Automation permission for Notes, or access to Books, is noticed only at the next sync.
- The trash button in the sidebar clears a chat without asking; the main window asks first. Deleting a chat and clearing the history do not ask either.
- VoiceOver does not announce a new answer, and links inside an answer probably cannot be opened with it. Hover, popovers and keyboard focus were not tried by hand in the running app.
- Pausing Photos during its very first sync can be overwritten when that sync ends.

**Measurement**

- Claude wrote the questions and the expected answers, and tuned the product against them. The user has not reviewed them.
- One full conversation run per commit, and a variation of about 3 turns.
- 62 of the 143 turns are not checked for earlier topics, because nothing earlier could come back or the turn continues the topic.
- Held-out v1, v2 and v4 have been used several times, and v4 was not run on the final commit. The unseen sets are used up now: they cannot judge a later commit.
- One judge, Claude, wrote the expected answers of the unseen sets and also corrected the scores by hand.
- `make gate` checks the last single-question result, not the conversations.

## What only the user can do

The steps are in the [release checklist](../release-checklist.md).

1. **Sign and notarise.** Join the Apple Developer Program, create a Developer ID certificate, store the notary login, then run `make release`. Only its dry run has been used. Whether the entitlements are enough under the hardened runtime shows only in a signed build.
2. **Install on a clean Mac.** Download the zip, first launch with and without network, without Ollama, with a small source, and delete that source again.
3. **Permissions.** Grant, deny, revoke and grant again for each source, in the signed build. macOS shows these prompts to a person only.
4. **Several displays**, Spaces, full-screen apps, focus, sleep and wake.
5. **Review the expected answers** of the evals. Every figure here rests on them.
6. **Decide on merging** `closeout` into `main`, as one squashed commit. An early commit of the branch holds a mail count with its date from the user's own data in a test; it was replaced later, but the history keeps it. Nothing was pushed, and the `closeout` and lane branches should not be. Answers cached by earlier versions are not replayed (pipeline version 19), and the index needs no rebuild. At the first sync, folder and Git sources are read once in full, to find credential files by content.
