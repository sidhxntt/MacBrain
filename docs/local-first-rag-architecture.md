# Local-first RAG architecture with Ollama: from private sources to grounded answers

Local-first RAG is an architectural pattern for systems that need to answer
questions over private, changing, or domain-specific information without
making a hosted model service the default data boundary. A person connects or
provides approved sources; the system prepares them for local search; it
retrieves a small evidence set for a question; and it gives that evidence to a
locally running language model.

This pattern is useful whenever sending all source data to a remote model would
be too private, too expensive, too slow, too unreliable, or too difficult to
audit. It cannot be achieved by placing every note, PDF, database record, or
repository into a model prompt. Real corpora are large, change frequently, and
contain both exact facts (an issue number or file path) and ideas expressed in
many different words.

The architecture divides responsibility between source connectors, local
storage, indexes, retrieval policy, inference, and citations. It is not merely
an AI prompting technique.

> **Important distinction:** running a model with Ollama is not the same as
> building or training an LLM from scratch. Ollama is a local model runtime: it
> downloads, manages, and serves compatible models on a machine. A team may
> choose a model, configure it, and build a local AI product around it without
> training the model’s weights.

## The core idea

Think of a local library:

- **Connectors** are librarians who may read only shelves a user approved.
- The **index** is the catalogue that makes the library searchable.
- **Retrieval** is the librarian selecting relevant pages for one question.
- **Ollama** is the writer who receives those selected pages and drafts an
  answer.
- **Citations** are the slips that tell the reader where the pages came from.

The writer never receives the whole library. It receives a compact, relevant,
traceable packet of evidence.

```mermaid
flowchart LR
    A[User explicitly connects a source] --> B[Connector reads authorized data]
    B --> C[Normalize document and provenance]
    C --> D[Chunk content]
    D --> E[Keyword index: SQLite FTS5]
    D --> F[Vector index: local embeddings]
    E --> G[Committed local knowledge library]
    F --> G
    H[User asks a question] --> I[Search and rank authorized evidence]
    G --> I
    I --> J[Bounded evidence packet with citations]
    J --> K[Local Ollama model]
    K --> L[Answer with source cards]
```

## Where this architecture fits

Use local-first RAG when knowledge must stay close to the user or operating
environment and answers should be explainable from source material. It is a
particularly strong fit for:

| Use case | Why local-first RAG fits |
| --- | --- |
| Personal knowledge assistants | Notes, files, email, and browser context can remain on the person’s device. |
| Developer tools | Repositories, local logs, architecture documents, and terminal output can be searched without uploading code. |
| Regulated or sensitive environments | Healthcare, legal, financial, defence, and research teams can control data residency and audit boundaries. |
| Field and edge systems | Factories, ships, clinics, retail locations, and remote teams may need offline or intermittent-network operation. |
| Enterprise internal search | A company can index approved internal documents inside its own network boundary. |
| Product support and operations | Manuals, runbooks, equipment data, and incident procedures can produce cited assistance at the point of work. |

It is not automatically the best fit for every problem. If a task needs broad
world knowledge, highly capable general reasoning, or collaboration over a
centrally managed corpus, a hosted model or a hybrid design may be more
appropriate. The decision is about data boundaries, reliability, quality,
latency, cost, and operational ownership—not ideology.

## Why this architecture exists

### Fragmented personal knowledge

Work knowledge is spread across notes, folders, PDFs, repositories, Apple
data, browser information, and temporary context such as copied terminal
output. Each source has a different format, permission model, refresh pattern,
and way to reopen the original item.

A local-first system handles these as connector-specific problems. A connector
translates its source into a shared document contract: stable identity,
content, title, date, location, and provenance. Once normalized, a PDF page, a
Markdown section, and a note can participate in one retrieval system without
losing the details required for a useful citation.

### Bounded model context

Even a capable model cannot sensibly receive every connected document for every
question. That would be slow, consume memory, dilute useful evidence, and make
the answer difficult to explain. On Apple silicon, macOS, active applications,
model weights, token cache, and embedding work also share unified memory.

The architecture moves broad knowledge storage and search outside the model.
The model sees only the answer-time evidence packet.

### Local-first privacy and control

A local-first deployment can keep its knowledge library, retrieval state,
conversations, citations, and explicit memories within the device or an
organization-controlled environment. Ollama commonly exposes the inference
model through a local HTTP endpoint.

Local-first does not mean “collect everything.” A new install has no connected
source. Every connector has its own permission and scope boundary, and users
can inspect, pause, reauthorize, or delete a source. Denied access is a visible
recovery state, not a reason to bypass macOS controls.

## The building blocks

### Connector

A **connector** is an adapter for one source family. An Apple Notes connector
understands permitted notes; a PDF connector understands pages; a Git connector
understands repositories, commits, branches, and tracked files.

Connectors do not send raw data straight to a model. They produce normalized
documents with enough provenance to explain and reopen the origin later.

### Document and provenance

A **document** is a system’s normalized local representation of one source
item. It contains searchable content plus metadata: title, source kind, date,
stable external identity, and a location or action that can reopen the source.

**Provenance** answers “where did this come from?” A PDF citation can name a
page; a Git citation can identify a repository and commit; a note citation can
identify the original note. This is what makes citations useful rather than
decorative.

### Chunking

**Chunking** divides a long document’s searchable content into smaller,
overlapping passages. It happens before keyword and vector indexes are built.

A twenty-page design document may become many chunks, each small enough to
retrieve and include in a prompt. Its title, source identity, date, and
location stay associated with each chunk, so a selected passage remains
traceable. Chunking makes the content retrievable at useful granularity; it
does not turn metadata into meaningless fragments.

### Keyword index

A **keyword index** maps words and phrases to the chunks containing them.
SQLite FTS5 is a common lexical-search foundation. It is strong for
exact matches: project names, issue identifiers, file paths, people, commit
hashes, and quoted phrases.

```text
"Aurora"        → [chunk-17, chunk-64]
"AUR-LOCAL-042" → [chunk-17]
"release"       → [chunk-17, chunk-93]
```

This is not simply extracting keywords; it is a searchable mapping from terms
in a question to the source passages that contain them.

### Embeddings and vector index

An **embedding** is a numeric representation of a text chunk’s meaning. Text
that expresses related ideas tends to have vectors close together in a
high-dimensional space. A **vector index** stores those embeddings so it can
find chunks with similar meaning to a question.

For example, a question about a “launch date” can find a note saying “ship on
September 15,” even when the exact words differ. The vector index is local
data, not a separate cloud database. It complements the keyword index rather
than replacing it.

### Hybrid retrieval

**Hybrid retrieval** combines lexical (keyword) and semantic (vector) results.

| Question | Strong signal |
| --- | --- |
| “Where is `AUR-LOCAL-042`?” | Keyword search |
| “What did we decide about privacy?” | Vector search |
| “What did Riya decide for Aurora?” | Both, plus bounded relationship context where available |

The retrieval layer merges candidates, removes duplicate/near-adjacent passages,
promotes diversity and recency where appropriate, and applies source-scope and
evidence rules. If semantic retrieval is unavailable, lexical search remains
useful.

### RAG: retrieval-augmented generation

**RAG** is the answer-time process that combines search with model generation:

1. **Retrieval:** find relevant chunks from the local indexes.
2. **Augmentation:** add selected chunks, their provenance, and authorized
   temporary context to the question prompt.
3. **Generation:** ask the model to write an answer using that evidence.

RAG is not “feed the entire index to the model.” It is “retrieve a small,
relevant, authorized evidence set, then use it for this question.”

## How a local-first RAG system works, step by step

Consider a user who connects Apple Notes and asks, **“What did we decide about
the Aurora release?”**

### 1. The user explicitly authorizes a source

The user chooses Apple Notes. macOS controls the permission path. If access is
denied, the application reports the source as unavailable and does not read it.
Other connected sources can continue working.

### 2. The connector normalizes the source

The connector translates each permitted note into a normalized local document.
An Aurora note might retain:

```text
title: Aurora release decision
source type: Apple Note
date: 2026-09-15
stable source ID: note-specific identifier
location: enough information to reopen the note
content: the note body
```

This is where a source-specific format becomes common retrieval input while
preserving the provenance that a citation requires.

### 3. The source is indexed as a complete local generation

The indexing service fingerprints content, chunks documents deterministically,
and stores the resulting records locally. Changed documents can be updated while
unchanged documents remain in place. A source becomes searchable only after its
complete state is committed; a cancelled or failed refresh must not expose a
half-built index.

The index includes chunk text, FTS5 entries, local embeddings/vector data, and
source-health state. Deleted or removed sources are pruned from retrieval rather
than remaining silently searchable.

### 4. The question establishes an authorized search scope

Before retrieval, the query path chooses the appropriate route and applies the
source scope. Only eligible, committed, authorized sources can supply evidence.
Connecting one source does not authorize the system to search unrelated data,
and revoked access prevents a source from continuing to answer questions.

### 5. Hybrid retrieval finds candidate evidence

For the Aurora question, keyword search finds literal Aurora references. Vector
search can find passages about release decisions, shipping, or local retrieval
when the wording differs. The retriever combines candidates and filters them
through relevance, authorization, citation, and context-budget policy.

### 6. Evidence is narrowed into a bounded packet

The goal is not to claim that a highest-scoring chunk is always correct. The
goal is to choose a compact set of direct, inspectable evidence for the model
and the user. Each accepted item keeps a source title/type/location, excerpt,
date when available, score, and stable citation ID.

```text
Question: What did we decide about the Aurora release?

Evidence 1
- Source: Aurora release decision
- Excerpt: The beta must keep document retrieval local to the Mac.
- Excerpt: The target beta date is 2026-09-15.
- Citation ID: aurora-release-decision
```

### 7. Ollama generates from that packet

The response layer passes the structured question, bounded evidence, and
authorized context to the configured local inference provider. Ollama streams
the response to the application and supports cancellation and actionable
failure state.

The model is asked to distinguish evidence from inference and to acknowledge
missing or conflicting support. It is not granted database access, connector
permissions, or authority to change sources.

### 8. The system validates and renders citations

An answer is not trustworthy merely because it sounds confident. Citation
validation ensures a rendered citation maps to accepted evidence, while source
cards retain the information needed to inspect or open the original material.
A stronger check also compares the checkable facts of each cited sentence
(numbers, dates, identifiers, names) with the excerpt it cites, and asks the
model again, or shows the excerpts, when they are not there.
Search-only mode can stop before generation and show evidence directly when a
model is unnecessary or unavailable.

## Why local Ollama is the default

Ollama provides a local provider boundary for model discovery, embeddings,
streaming, cancellation, and setup. Its benefits are architectural as well as
practical:

- **Privacy by default:** selected source excerpts and prompts stay on the Mac
  instead of going to a hosted model by default.
- **No per-request model charge:** frequent local embedding, re-indexing, and
  search do not create provider usage charges.
- **Offline resilience:** existing local search and supported inference can
  remain useful without a network connection.
- **User control:** people choose models that fit their machine and can keep
  sensitive work material under local control.
- **Provider separation:** `InferenceProvider` keeps the UI, connector, and
  retrieval architecture independent from a particular runtime.

There are real trade-offs. Local models can be weaker than hosted frontier
models for difficult reasoning or writing, and require downloads, disk space,
setup, and unified-memory management. A future hosted provider can be an
explicit opt-in, but it must make data transfer clear; it is not a silent
fallback.

## Practical architecture examples with Ollama

The local-first RAG pattern stays the same across domains, while the connector
catalog, security boundary, retrieval policy, and user interface change.

### 1. A developer’s codebase assistant

**Sources:** checked-out repositories, architecture documents, issue exports,
local build logs, and explicitly attached terminal output.

**Architecture decision:** index code and documentation locally, retain
repository/branch/file/commit provenance, and send only selected chunks to
Ollama. A query such as “why did this migration change?” can retrieve the
migration, its design note, and a related commit message.

**Why it fits:** source code may be proprietary; exact identifier lookup matters
as much as semantic recall; citations should take the developer back to a file,
line, or commit. A hosted provider may be enabled explicitly by policy, but
need not be the default route for every source query.

### 2. An offline field-service assistant

**Sources:** equipment manuals, maintenance procedures, safety checklists,
parts catalogues, and local inspection reports on a laptop or edge device.

**Architecture decision:** ship an approved model through Ollama and an
equipment-specific index to the site. Synchronize updated documents when a
network is available, but allow search and answering to continue offline.

**Why it fits:** a technician may be in a factory, ship, clinic, or remote site
with poor connectivity. Retrieval should identify the exact manual section;
answers should include citations because incorrect maintenance advice has real
consequences.

### 3. A privacy-sensitive case research tool

**Sources:** case files, contracts, clinical notes, policy documents, and user
managed research folders.

**Architecture decision:** keep indexes and Ollama on an approved workstation
or organization-controlled environment. Add role/source scope before retrieval,
audit which documents contributed evidence, and use search-only mode when the
user needs source inspection rather than generated prose.

**Why it fits:** the important requirement is not simply “use AI.” It is that
data access, provenance, retention, and model-provider boundaries are explicit
and reviewable.

### 4. A local home or small-business knowledge assistant

**Sources:** notes, invoices, meeting summaries, project folders, manuals, and
selected email exports.

**Architecture decision:** run a modest local Ollama model, SQLite/FTS search,
and an embedding model on one computer. Apply connector-level consent and
source deletion so the owner controls what becomes searchable.

**Why it fits:** the corpus is personal, questions are frequent, and a
per-request API fee or automatic external upload is unattractive. The trade-off
is responsibility for hardware, setup, and model quality.

### 5. A hybrid enterprise assistant

**Sources:** approved internal policies, product documentation, and runbooks.

**Architecture decision:** retain local or private-network retrieval and
provenance while offering a clearly labeled choice between local Ollama and an
approved hosted model. The application must state which provider will receive
the evidence packet before sending it.

**Why it fits:** one architecture can support two inference paths without
mixing their data boundaries. Retrieval remains a controlled, auditable layer;
the provider is an interchangeable generation layer.

## Choosing the right local-model architecture

Ollama is a good fit when a team wants a practical local runtime without
owning model serving from scratch. It handles model download/selection and a
local API, while the application owns the harder product-specific concerns:
source consent, document normalization, indexing, retrieval, citation, UI,
evaluation, and lifecycle policy.

Choose a fully local design when privacy, offline operation, predictable
data egress, or per-query costs dominate. Choose a hybrid design when some
questions benefit materially from a hosted model and users can make an informed
provider choice. Choose a hosted-only design when centralized management and
maximum general reasoning quality outweigh local-control requirements.

## Safeguards that make RAG dependable

RAG becomes unreliable when it is treated as a prompt trick alone. A dependable
architecture relies on system-level safeguards:

| Safeguard | Why it matters |
| --- | --- |
| Explicit connection and permission | A helpful assistant must not become a whole-disk scanner. |
| Stable identity and provenance | Every chunk needs a traceable origin and a way to reopen it. |
| Complete committed source generations | Retrieval must not cite a partially refreshed index. |
| Source query scope | Only authorized, eligible sources can supply evidence. |
| Evidence acceptance and prompt budgets | The model sees bounded context rather than a corpus dump. |
| Citation validation | A displayed citation must resolve to accepted evidence. |
| Fallback behavior | Keyword search and search-only remain useful when vectors or Ollama fail. |
| Separate memory model | Explicit memories cannot masquerade as source evidence. |
| Cancellation and redacted diagnostics | Slow/failed work remains recoverable without leaking source content. |

## Limits and trade-offs

This architecture makes answers more inspectable and better grounded; it cannot
prove every generated sentence is logically correct. A valid citation proves a
cited excerpt exists and was accepted as evidence, not that the model drew the
only possible conclusion from it. A support check that looks for a sentence's numbers,
dates, and names in its excerpt catches invented details, not wrong
reasoning over correct ones.

Deciding whether a question is about the user's own data is itself hard.
Word rules alone either let general questions pull a local note on the same
topic or turn away personal questions phrased without "my". Asking a small
local model for a one-word label separates the two far better, but it is a
model: it can mislabel, and it must have a rule-based fallback for when it is
slow or unavailable. Measure both kinds of error (general questions that read
local content, personal questions that find nothing) on questions the
implementation was never tuned against.

Vector similarity is useful but not magic. Ranking quality depends on the
corpus, embedding model, chunking policy, and question. A knowledge graph can
improve multi-document retrieval, but should expand direct evidence carefully
rather than replace it.

Automated tests prove deterministic contracts, not every live condition. Real
acceptance remains necessary for macOS permissions, changing source formats,
local-model installation, hardware memory pressure, and representative personal
corpora.

## MacBrain as one implementation

MacBrain is a concrete instance of this general pattern. Its SwiftUI/AppKit
application supplies a macOS interface; its connectors normalize selected local
sources; SQLite, FTS5, and local vectors support retrieval; its evidence and
citation policies bound and validate answer-time context; and Ollama is the
initial local `InferenceProvider` implementation.

The concrete choices MacBrain makes at each step:

| Step | MacBrain's implementation |
| --- | --- |
| Normalize | Connectors write dates as ISO 8601 with an offset at ingestion. Mail reads full message bodies from Mail's local `.emlx` files (text/plain preferred, HTML stripped, quoted-printable, base64, and charsets decoded, 64 KiB cap; Trash included and labelled, Junk and Drafts skipped). Messages decodes `attributedBody` text and groups messages into one document per conversation and day. Safari history comes from `History.db`; a locked browser database is read from a private temporary copy that is deleted afterwards. Calendar reads EventKit in one-year slices from two years back to one year ahead. |
| Chunk | Structural chunker (headings, paragraphs, sentences; 1,200 characters). Folder sources skip lock files, minified and generated files, large data dumps, dependency and build folders, and duplicate Git worktrees, and cap chunks per file. |
| Keyword index | FTS5 with stemming and accent folding over title, body, and metadata-value columns, ranked by a field-weighted BM25 (BM25F). |
| Vector index | `nomic-embed-text` with its `search_document:` / `search_query:` prefixes and a title/date/kind header, truncated to 256 of 768 dimensions (Matryoshka), held in memory as 16-bit floats and scored with Accelerate. Batched, retried embedding with a backfill keeps coverage complete. |
| Fuse | Reciprocal rank fusion (`k` = 60) of keyword and vector lists, raw scores kept per candidate; at most two chunks per document. |
| Decide relevance | A one-word intent check by the local chat model (personal or general) in front of a rule-based relevance gate; the rule gate decides alone when the check gives no label within 1.5 s. Personal questions with nothing accepted get a fixed not-found reply; general questions are not meant to use local content that merely shares their topic. |
| Structured questions | Typed connector queries with named arguments answer date, person, and status questions from stored fields, with a date-phrase resolver driven by an injected clock and calendar. |
| Generate | Today's date in the prompt, 8,192-token context, 1,024-token answers, a `NOT_IN_SOURCES` signal for answers the excerpts do not hold. |
| Validate | Every `[S#]` must resolve to accepted evidence, and the web addresses, emails, dates, identifiers, numbers, and names of a cited sentence must appear in the blocks it cites; one corrective retry, then the supported lines are kept, or the closest sources are named instead. |
| Cache | Versioned response cache that never replays date-dependent, follow-up, or not-found answers. |
| Measure | An opt-in real-data eval harness that runs the real pipeline over a private copy of the index and writes metrics only. |

Those details are useful examples, but they are not requirements of the
pattern. Another system could use a different operating system, interface,
database, vector implementation, connector catalog, or local runtime while
preserving the same core architecture.

## The architectural lesson

A healthy local-first RAG system separates responsibilities deliberately:

```text
Connectors acquire authorized source data.
Indexing prepares that data for local search.
Retrieval selects evidence for one question.
RAG augments the question with that evidence.
Ollama generates an answer from the bounded prompt.
Citations return the user to the original source.
```

That separation is what makes a local AI product more than a chat window. It
keeps consent explicit, context bounded, inference replaceable, failures
recoverable, and answers connected to the knowledge that supports them.
