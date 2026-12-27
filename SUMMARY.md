# Aurora release decision

Decision ID: AUR-LOCAL-042.

Project Aurora's beta must keep document retrieval local to the Mac. The approved
search foundation is SQLite FTS5 with local embeddings.

Riya Sen owns the beta release decision. The target beta date is 2026-09-15.

The release cannot proceed unless every answer about Aurora includes a citation
to its originating local source.

## Local Ollama versus hosted model APIs

NotchBrain uses local Ollama as its default inference path because its central
promise is private, local knowledge retrieval. Source excerpts, memories,
temporary context, and prompts remain on the Mac by default; frequent
embedding, indexing, and query work does not incur a per-request API cost; and
search/answering can remain available without an internet connection.

The trade-off is that local models can be weaker for difficult reasoning and
writing, while requiring model downloads, disk space, unified memory, and local
setup. The architecture should remain provider-neutral: Ollama is the
privacy-first default, while a future Claude or OpenAI provider can be an
explicit opt-in for users who want stronger answers and consent to sending the
selected prompt and evidence to that provider.

## How an Apple Note becomes a cited NotchBrain answer

Connecting Apple Notes does **not** send every note to Ollama. It gives
NotchBrain permission to build a private, searchable library on the Mac. When a
user asks a question, NotchBrain finds a small number of useful excerpts and
sends only those excerpts, together with the question, to Ollama.

```mermaid
flowchart TD
    A[User connects Apple Notes] --> B[macOS asks for permission]
    B -->|Allowed| C[Apple Notes connector reads the notes]
    B -->|Denied| X[NotchBrain shows a recovery message<br/>and does not read Notes]

    C --> D[NotchBrain saves useful note details<br/>title, ISO 8601 date, note ID, and text]
    D --> E[Long notes are split at headings,<br/>paragraphs, then sentences]
    E --> F[Keyword index: FTS5 ranked by BM25F<br/>title, body, and metadata weighted]
    E --> G[Vector index: local embeddings<br/>find similar meanings]
    F --> H[Private local search library<br/>stored on the Mac]
    G --> H

    I[User asks: What is in my note about Aurora?] --> Y{Asks for a date,<br/>person, or status?}
    Y -->|Yes| T[Typed connector query<br/>events, mail, messages, reminders, notes]
    Y -->|No| J[Keyword and meaning-based search together]
    H --> J
    H --> T
    J --> K[Reciprocal rank fusion<br/>orders the candidates]
    K --> Q[Intent check: the local chat model<br/>labels the question personal or general]
    Q --> R[Relevance gate keeps only evidence<br/>the question is actually about]
    R -->|Personal question, nothing accepted| Z[Fixed reply: not found<br/>in your connected sources]
    R --> L[Small evidence set<br/>at most 2 chunks per document]
    L --> M[Bounded prompt<br/>today's date + question + excerpts]
    M --> N[Local Ollama model]
    N --> V[Citation check: the numbers, dates,<br/>and names of each cited sentence<br/>must appear in its excerpt]
    V --> O[Answer in NotchBrain]
    T --> O
    L --> P[Source card and citation<br/>open the original Apple Note]
    O --> P
```

### This flow works for most connectors

Apple Notes is only the example in this diagram. Most connectors follow the
same broad path:

```text
Connector → normalized local documents → chunking and indexing →
keyword + vector retrieval → fusion → intent check and relevance gate →
selected evidence → Ollama → citation check → citations
```

What changes is the source-specific information and access boundary. A PDF
provides a file name and page number; a folder provides a path and heading; a
Git repository provides repository, branch, commit, and file facts; mail
provides sender, recipients, subject, date, mailbox, and the full message body
read from Mail's local store; Messages provides one document per conversation
and day; browser data provides a page title, URL, and visit time. Each
connector therefore needs its own permission, parser, stable identity, refresh
strategy, and way to open the original source. Once its data has been
normalized into NotchBrain’s common local document format, the indexing,
retrieval, RAG, and citation flow is the same.

Questions that ask for a date range, a person, or a status ("meetings next
week", "emails from Sam", "overdue reminders", "newest note") take a different
route: a typed query over the connector's stored fields answers them directly,
with the matching items as sources. If that query finds nothing, the question
is searched like any other.

### Step 1: Connect Notes deliberately

The user chooses the Apple Notes connector. macOS controls whether the app
receives the required permission. If permission is denied, NotchBrain reports
that Notes are unavailable and continues to work with other connected sources.

### Step 2: Index the notes

**Indexing** means preparing notes for fast local search. NotchBrain saves a
consistent local record for each permitted note: its title, text, date
(normalized to ISO 8601 with a time-zone offset), stable identity, and enough
location information to open the original later. It then divides long notes
into smaller chunks, so a question about one paragraph does not require putting
a whole long note into a model prompt.

Chunking happens **before** NotchBrain builds the keyword and vector indexes. It
operates on the note’s searchable text/content; title, date, note ID, and
source location are retained as metadata so a retrieved chunk can still be
identified and cited. The chunker (version 2) splits on structure: headings
first, then blank-line paragraphs, then sentences, up to 1,200 characters per
chunk, with overlap only when one paragraph has to be cut. When the chunker
version changes, NotchBrain re-chunks every affected source on its next sync
by itself; nobody has to delete the index.

NotchBrain builds two complementary local search aids from those chunks:

- **Keyword index (SQLite FTS5):** finds exact words, names, IDs, paths, and
  quoted phrases, such as `Aurora` or `AUR-LOCAL-042`. Each chunk is indexed in
  three columns (title, body, and selected metadata values such as sender,
  attendees, folder, or URL host) with stemming and accent folding, and ranked
  by a field-weighted BM25 (BM25F): a title match counts three times a body
  match and a metadata match twice, and each column is length-normalized on
  its own, so a short contact card no longer outranks a full note.
- **Vector index (embeddings):** finds similar meaning. Each chunk is embedded
  with a one-line header (title, date, and source kind) and the model's
  document prefix (`search_document:` for `nomic-embed-text`). For
  `nomic-embed-text`, NotchBrain keeps the first 256 of its 768 dimensions
  (Matryoshka truncation), stored as normalized Float32 and held in memory as
  16-bit floats under a 512 MB cap. Embedding runs in batches of 32 with
  retries and backoff, so a busy or restarting Ollama no longer leaves most of
  the index without vectors; each source shows its embedding coverage.

The vector index is not a separate cloud database. It is local data used with
NotchBrain’s SQLite-backed knowledge library. Changing the embedding model,
prefixes, dimensions, header, or storage format changes the index identifier,
and every chunk is re-embedded in the background.

### Step 3: RAG — retrieve evidence, augment the prompt, and generate an answer

**RAG** means *retrieval-augmented generation*: find relevant source material
first, add it to the question, then let the model write an answer using that
material.

RAG has three connected parts:

- **Retrieval:** find relevant chunks from the indexes.
- **Augmentation:** include the selected chunks in the prompt.
- **Generation:** Ollama writes the answer using that evidence.

For “What is in my note about Aurora?”, NotchBrain searches both indexes at
once. Keyword search finds direct mentions of Aurora; vector search finds
passages with related meaning. This combination is **hybrid retrieval**. The
two ranked lists are merged by reciprocal rank fusion (each candidate scores
`1 / (60 + rank)` in every list that has it), because BM25 and cosine scores
are on unrelated scales; the raw scores travel with each candidate for the
next step.

Before any local excerpt reaches the model, NotchBrain decides whether the
question is about the user's own data at all. The **intent check** sends the
question (and the previous question, for a follow-up) to the selected local
chat model and asks for one word, PERSONAL or GENERAL. No note, title, or
excerpt is part of that request, and the log records only the label and the
time it took. If the model does not answer within 1.5 seconds, the **rule
gate** (`EvidenceAcceptancePolicy`) decides alone, as it did before. The
label then steers the gate:

- **Personal:** evidence is accepted by the keyword rules for personal
  questions, by meaning (top cosine at least 0.60), or by a tie to the user's
  record. If nothing passes, NotchBrain replies that it could not find the
  answer in the connected sources instead of answering from general
  knowledge.
- **General:** only evidence tied to the user's own record (an identifier, the
  record's title, a named person, the user's own dates) is kept. A general
  question such as "What is Kubernetes?" is answered from general knowledge
  even when a local note about Kubernetes exists.

NotchBrain removes duplicates and near-duplicate passages (such as quoted
mail threads), keeps at most two chunks per document, passes chunks whole, and
fits everything into an 8,192-token context with 1,024 tokens reserved for the
answer. Sending every note would be slow, use too much memory, and make it
easier for the model to mix unrelated facts. If vector search is unavailable,
keyword search can still return useful evidence.

A follow-up ("and when is it due?") runs a fresh search for the earlier
question plus the new one, and may carry over at most two chunks the previous
answer cited. The model's own earlier answer is never used as evidence.

NotchBrain does not feed the complete index to the model. It sends only the
small, relevant, sorted evidence set for the user’s current question, plus
today's local date, weekday, and time, so "tomorrow" and "next week" mean the
right days.

For the Aurora question, Ollama might receive:

```text
Question: What is in my note about Aurora?

Evidence from an authorized local note:
- Title: Aurora release decision
- Excerpt: The beta must keep document retrieval local to the Mac.
- Excerpt: The target beta date is 2026-09-15.
- Citation ID: aurora-release-decision
```

Ollama receives this small relevant package—not the entire Apple Notes library.
NotchBrain attaches a citation/source card so the user can inspect the original
note. The model is asked to acknowledge missing or conflicting evidence rather
than present a guess as fact. When the excerpts do not hold the answer, the
model replies with a fixed signal and NotchBrain shows a not-found sentence
with the closest matches instead of an invented answer.

### Step 4: Check the answer before showing it

A citation proves only that an excerpt exists. NotchBrain also checks
(`CitationSupportCheck`) that the source block a sentence cites supports it:
every web address or file name, email address, date with a day number (in any
format; one without a year matches the same day in any year), identifier
(ticket or order number, version string, a word mixing letters and digits),
number, and capitalized name in a cited sentence must appear, after
normalization, in the block or blocks it cites, as the model was shown them
(title line with dates and people, then the content). A sentence's first word
and common words are not taken as names. A sentence that cites an ID no block
has (`[Q3]`, `[S9]` when there are six blocks) fails too. If a cited answer
fails, the model is asked once more with an instruction naming the
unsupported claims and unknown IDs; if the second answer fails too, NotchBrain
shows the evidence excerpts instead. An answer that cites nothing gets no
retry: the excerpts are shown. Every earlier answer in the conversation is
sent back to the model with its citation markers removed, so it cannot copy
an old ID that now names a different block.

When a question about the user's own data has no accepted evidence, NotchBrain
replies with a fixed sentence without calling the model: a question limited
to named or selected sources names them ("I couldn't find matching material
in Apple Notes.", up to three names), and any other lookup in the user's own
records says it couldn't find this in the connected sources. When the model
itself signals not found, the reply names the scope the same way and lists the
closest matches. None of these replies is cached. Typed connector queries keep
their own "nothing found" texts, and general questions are unaffected.

### Cached answers

Answers can be replayed from a local response cache. The cache key holds a
pipeline version, the chat model, the embedding index identifier, the source
revision, the local day, and the time zone, so an answer written by an older
retrieval or prompt, or on another day, is never replayed. Questions that
depend on the date ("due tomorrow", "next meeting", "latest email"), follow-ups,
questions with attached context, and not-found replies are never cached.

## Measuring answer accuracy

`make eval` runs the real answer pipeline over a private copy of the user's
own index against a gitignored questions file (`eval/questions.local.json`)
and writes counts and metrics only, never answers or titles. See
[eval/README.md](eval/README.md).

Measured on 55 real-data questions (silver ground truth written by Claude from the user's own data with the user's authorisation), qwen3:8b with nomic-embed-text. **At full scale**, on the relaunched real index (`relaunch2-20261223`: 15 sources, 207,651 chunks after the Messages re-chunk, all embedded), the final head answers 46/55 (84%) correctly (`SCALEfix4-38508c2`; 45/55 by the model alone, 2 excerpt fallbacks). Its retrieval figures are hit@6 32/35, hit@16 33/35, MRR 0.78 and evidence hit 34/37. Citations supported are 34/35, there were 0 leak failures, and median latency is 4.4 s (p90 5.8 s). This is the figure to expect in production. The eval also counts an answer as correctly cited when it cites a block that, as the model saw it, holds every expected fact (for example the same fact in a mail rather than in the expected Messages day). Scored only against the expected item, as runs before round 3 were, the same run gives 42/55 (76%). Round 4 raised it from 42/55 (`SCALEfix3-d6a9a4b`; 38/55 by the expected-item rule), with no question lost. Its changes were dated and typed counts (Photos by capture date, Messages by day or by sender, a dated count never answered with the undated total), plus the choice of the chunk and recurring-mail copy holding the question's words. Round 3 (answer stage: own records before bulk mail, folder and browser blocks, long bulk excerpts cut to the matched part, conflicting values named, names restated from the question accepted by the support check, cited-first fallback) had raised it from 36/55 (`SCALEfix2-63e5c92`). Round 2 of the scale fixes (per-connector candidate lists, topic-matched dated records, Messages windows, same-title mail collapse) had raised it from 33/55. That figure is `SCALEderive-ff9a8d6`, the round-1 head scored with 5 count and newest/oldest truths computed from the index under test. Earlier full-scale runs such as `SCALEfix-4f55d4d` at 32/55 are not exactly comparable on those 5. The old code on the pre-relaunch production index scored 26/55 (47%, `BASELINEscale-7eab9bb`, keyword search only because that index held almost no vectors). On the small pre-relaunch snapshot (4,232 chunks), answer correct went from 28/55 (51%) at the baseline (`BASELINE-7eab9bb`) to 43/55 (78%) at `FINALsnap-f56698e`: hit@6 25/32 → 32/35, hit@16 27/32 → 33/35, MRR 0.75 → 0.90, evidence hit 26/35 → 32/35, and 0 leak failures in both. At full scale, structured questions went from 9/13 to 12/13 and Messages from 6/9 to 8/9 answers. Of the 9 questions still wrong, 5 have the expected item in the evidence but the answer misses (a chunk or same-title copy without the fact, a distractor block), 1 is a browser history count (no count route) and 3 are retrieval misses. An earlier relaunch run (`FINALrelaunch-f56698e`, 21/55) was invalid because the Code folder source indexed the eval files themselves; the folder connector now skips files Git ignores. See [the final report](docs/plans/2026-12-20-answer-accuracy-report.md#full-scale-round-4).
