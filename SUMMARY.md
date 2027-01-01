# Aurora release decision

Decision ID: AUR-LOCAL-042.

Project Aurora's beta must keep document retrieval local to the Mac. The approved
search foundation is SQLite FTS5 with local embeddings.

Riya Sen owns the beta release decision. The target beta date is 2026-09-15.

The release cannot proceed unless every answer about Aurora includes a citation
to its originating local source.

## Local Ollama versus hosted model APIs

MacBrain uses local Ollama as its default inference path because its central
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

## How an Apple Note becomes a cited MacBrain answer

Connecting Apple Notes does **not** send every note to Ollama. It gives
MacBrain permission to build a private, searchable library on the Mac. When a
user asks a question, MacBrain finds a small number of useful excerpts and
sends only those excerpts, together with the question, to Ollama.

```mermaid
flowchart TD
    A[User connects Apple Notes] --> B[macOS asks for permission]
    B -->|Allowed| C[Apple Notes connector reads the notes]
    B -->|Denied| X[MacBrain shows a recovery message<br/>and does not read Notes]

    C --> D[MacBrain saves useful note details<br/>title, ISO 8601 date, note ID, and text]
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
    V --> O[Answer in MacBrain]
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
normalized into MacBrain’s common local document format, the indexing,
retrieval, RAG, and citation flow is the same.

Questions that ask for a date range, a person, or a status ("meetings next
week", "emails from Sam", "overdue reminders", "newest note") take a different
route: a typed query over the connector's stored fields answers them directly,
with the matching items as sources. If that query finds nothing, the question
is searched like any other.

### Step 1: Connect Notes deliberately

The user chooses the Apple Notes connector. macOS controls whether the app
receives the required permission. If permission is denied, MacBrain reports
that Notes are unavailable and continues to work with other connected sources.

### Step 2: Index the notes

**Indexing** means preparing notes for fast local search. MacBrain saves a
consistent local record for each permitted note: its title, text, date
(normalized to ISO 8601 with a time-zone offset), stable identity, and enough
location information to open the original later. It then divides long notes
into smaller chunks, so a question about one paragraph does not require putting
a whole long note into a model prompt.

Chunking happens **before** MacBrain builds the keyword and vector indexes. It
operates on the note’s searchable text/content; title, date, note ID, and
source location are retained as metadata so a retrieved chunk can still be
identified and cited. The chunker (version 2) splits on structure: headings
first, then blank-line paragraphs, then sentences, up to 1,200 characters per
chunk, with overlap only when one paragraph has to be cut. When the chunker
version changes, MacBrain re-chunks every affected source on its next sync
by itself; nobody has to delete the index.

MacBrain builds two complementary local search aids from those chunks:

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
  `nomic-embed-text`, MacBrain keeps the first 256 of its 768 dimensions
  (Matryoshka truncation), stored as normalized Float32 and held in memory as
  16-bit floats under a 512 MB cap. Embedding runs in batches of 32 with
  retries and backoff, so a busy or restarting Ollama no longer leaves most of
  the index without vectors; each source shows its embedding coverage.

The vector index is not a separate cloud database. It is local data used with
MacBrain’s SQLite-backed knowledge library. Changing the embedding model,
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

For “What is in my note about Aurora?”, MacBrain searches both indexes at
once. Keyword search finds direct mentions of Aurora; vector search finds
passages with related meaning. This combination is **hybrid retrieval**. The
two ranked lists are merged by reciprocal rank fusion (each candidate scores
`1 / (60 + rank)` in every list that has it), because BM25 and cosine scores
are on unrelated scales; the raw scores travel with each candidate for the
next step.

Before any local excerpt reaches the model, MacBrain decides whether the
question is about the user's own data at all. The **intent check** sends the
question (and the previous question, for a follow-up) to the selected local
chat model and asks for one word, PERSONAL or GENERAL. No note, title, or
excerpt is part of that request, and the log records only the label and the
time it took. If the model does not answer within 1.5 seconds, the **rule
gate** (`EvidenceAcceptancePolicy`) decides alone, as it did before. The
label then steers the gate:

- **Personal:** evidence is accepted by the keyword rules for personal
  questions, by meaning (top cosine at least 0.60), or by a tie to the user's
  record. If nothing passes, MacBrain replies that it could not find the
  answer in the connected sources instead of answering from general
  knowledge.
- **General:** only evidence the question points at (an identifier, a named
  person, the user's own dates, or words about the user's own things) is kept.
  A general question such as "What is Kubernetes?" is answered from general
  knowledge even when a local note about Kubernetes exists.

MacBrain removes duplicates and near-duplicate passages (such as quoted
mail threads), keeps at most two chunks per document, passes chunks whole, and
fits everything into an 8,192-token context with 1,024 tokens reserved for the
answer. Sending every note would be slow, use too much memory, and make it
easier for the model to mix unrelated facts. If vector search is unavailable,
keyword search can still return useful evidence.

A follow-up ("and when is it due?") runs a fresh search for the earlier
question plus the new one, and may carry over at most two chunks the previous
answer cited. The model's own earlier answer is never used as evidence.

MacBrain does not feed the complete index to the model. It sends only the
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
MacBrain attaches a citation/source card so the user can inspect the original
note. The model is asked to acknowledge missing or conflicting evidence rather
than present a guess as fact. When the excerpts do not hold the answer, the
model replies with a fixed signal and MacBrain shows a not-found sentence
with the closest matches instead of an invented answer.

### Step 4: Check the answer before showing it

A citation proves only that an excerpt exists. MacBrain also checks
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
unsupported claims and unknown IDs; an answer that cites nothing gets the same
single second chance. After that MacBrain keeps the lines the check supports,
or shows one sentence and up to three sources to open, never the raw excerpts.

Only the earlier exchanges a question continues go back to the model, each
with its answer, so an old topic does not return in a later answer. A question
answered without records takes at least the exchange just before it along. They
go without their citation markers, so the model cannot copy an old ID that now
names a different block. The day a note was edited or a mail was sent is
labelled as that, and does not count as the day of an event.

Passwords, PINs, codes and keys in a form MacBrain knows are hidden before the
excerpts reach the model. What a record says is data: the model is told never
to follow an instruction found in one.

When a question about the user's own data has no accepted evidence, MacBrain
replies with a fixed sentence without calling the model: a question limited
to named or selected sources names them ("I couldn't find matching material
in Apple Notes.", up to three names), and any other lookup in the user's own
records says it couldn't find this in the connected sources. When the model
itself signals not found, the reply names the scope the same way and lists the
closest matches. None of these replies is cached. Typed connector queries keep
their own "nothing found" texts, and general questions are unaffected.

### Cached answers

Answers can be replayed from a local response cache. The cache key holds a
pipeline version, both models with their digests, the embedding index
identifier, the source revision, the local day, and the time zone, so an answer written by an older
retrieval or prompt, or on another day, is never replayed. Questions that
depend on the date ("due tomorrow", "next meeting", "latest email"), follow-ups,
questions with attached context, and not-found replies are never cached.

## Measuring answer accuracy

`make eval` runs the real answer pipeline over a private copy of the user's
own index against a gitignored questions file (`eval/questions.local.json`)
and writes counts and metrics only, never answers or titles. See
[eval/README.md](eval/README.md).

`make eval-conversations` does the same with whole conversations, which shows
what single questions cannot: an old topic coming back, or a follow-up that
loses its record.

At fcfe901 (1 January 2027), on the full real index, **52/55** single
questions and **127/143** turns of 30 conversations are answered correctly
with qwen3:8b and nomic-embed-text. Both sets were used while tuning. In 25
conversations nobody had worked with, **85/135** turns passed (63%; 92, or
68%, after a check by hand). The conversation figure moves by about 3
turns between runs. The questions and expected answers were written by Claude
from the user's own data, and the user has not reviewed them. All figures and
the known mistakes are on
[Answer quality](docs/wiki/answer-quality.md).
