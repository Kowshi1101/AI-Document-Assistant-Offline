# How AI Document Assistant Offline works

Doc AI Offline (this `AIDocumentAssistantOffline` project) runs everything below on the iPhone. There is no server, and nothing is sent over the network. For an interactive version, open [how-it-works.html](how-it-works.html) in a browser.

## Flow diagram

```mermaid
flowchart TD
    subgraph IMPORT["1 · Add a PDF"]
        A[Tap + and pick PDFs<br/>Files picker] --> B{Does the page<br/>have a text layer?}
        B -- yes --> C[PDFKit reads the text]
        B -- no, it's a scan --> D[Apple Vision OCR<br/>reads the image]
        C --> E[(SQLite on the iPhone<br/>documents · pages · FTS5 index)]
        D --> E
        E --> F[PDF appears as a square card]
    end

    subgraph ASK["2 · Ask a question about one PDF"]
        G[Open a PDF card<br/>type a question] --> TB{Results-table question?<br/>roll number, how many,<br/>above / top N / average}
        TB -- yes --> TR[Read the matching rows exactly<br/>count across every page]
        TR --> V
        TB -- no --> H{Summary request?}
        H -- yes --> T{Any topic words left?<br/>e.g. 'summary of round 1'}
        T -- "no: 'summarize this PDF'" --> I[Take every page of this PDF<br/>over 12 pages: one summary per section]
        T -- "yes: round, 1" --> J
        H -- no --> J[Search this PDF for pages that<br/>contain ALL the key words]
        J -- no pages --> N
        I --> K{Apple Intelligence<br/>ready?}
        J --> K
        K -- yes --> L[Apple on-device model<br/>writes answer + quotes]
        K -- no, or it fails --> M[Extractive engine<br/>quotes matching sentences]
        L --> V{Is every quote really<br/>on that stored page?}
        M --> V
        V -- no quote survives --> N["The document does not say."]
        V -- yes --> O[Answer + citations<br/>file name · PDF page]
        N --> P[(Save to history<br/>question · answer · citations · PDF · time)]
        O --> P
    end

    E -. same database .- J
```

## Folder structure (MVVM + service layer)

```text
AIDocumentAssistantOffline/
├── App/                         App entry point and app-wide state
│   ├── AIDocumentAssistantOfflineApp.swift   builds AppState + HomeViewModel
│   └── AppState.swift                 model status, network status, readiness
├── Models/                      Plain data types, no logic
│   ├── Document.swift                 DocumentSummary, PDFPagePayload, PageMatch
│   ├── Answer.swift                   Citation, GroundedAnswer, ChatResponse
│   ├── TopicFacts.swift               fact headings, relationship kinds, drafts
│   └── ChatHistoryItem.swift
├── Views/                       SwiftUI screens and components (UI only)
│   ├── Home/                          HomeView, DocumentCard, ModelStatusCard
│   ├── Detail/                        DocumentDetailView, AnswerCard
│   ├── Readiness/                     OfflineReadinessView
│   └── Shared/                        HistorySheet
├── ViewModels/                  Screen state and actions (@Observable)
│   ├── HomeViewModel.swift            load PDFs, import + index, history
│   └── DocumentDetailViewModel.swift  search, ask, history for one PDF
├── Services/                    The work: no UI code here
│   ├── DocumentAssistant.swift        the one entry point the view models call
│   ├── Indexing/PDFIndexer.swift      PDFKit + Vision OCR
│   ├── Storage/LocalDocumentStore.swift  SQLite + FTS5 (Application Support)
│   ├── Topics/                       study features
│   │   ├── TopicProfiler.swift          "Who is Ravi?": every mention → checked facts under headings
│   │   ├── RelationshipFinder.swift     "link between Ravi and Meena?"
│   │   └── QuestionMaker.swift          practice exam questions with pages
│   ├── Tables/                       exact answers from results tables
│   │   ├── ResultTable.swift            finds header columns and rows on a page
│   │   └── TableAnswerer.swift          roll-number lookup, counts, ranges, top N, average
│   └── AI/
│       ├── AnswerGenerating.swift        protocol every answer engine follows
│       ├── FoundationModelAnswerEngine.swift  Apple on-device model (exam-style answers)
│       ├── FoundationModelTopicEngine.swift   model calls for facts, links, questions
│       ├── ModelErrors.swift             iOS 26 and iOS 27 model errors
│       ├── ExtractiveAnswerEngine.swift  model-free fallback
│       ├── AnswerValidator.swift         checks every quote against stored text
│       └── OnDeviceModelStatus.swift     is Apple Intelligence ready?
├── Utilities/TextRules.swift    key words, excerpts, sentence splitting
└── Resources/Assets.xcassets
```

**Dependency rule:** Views → ViewModels → `DocumentAssistant` → (Indexer, Store, Answer engines). Arrows only point down. Views never touch SQLite or the model directly, and services never import SwiftUI.

## The three safety rules for answers

1. **Only this PDF.** Search and answers are filtered by the selected PDF's filename.
2. **All key words must be on the page.** "What color is the floor?" needs a page containing *floor*. A page about wall color is never used. Summaries follow the same rule for their topic: "Tell me the summary of round 1" needs pages with *round* and the whole number *1*; "Summarize this PDF" has no topic, so it uses every page.
3. **Every quote must exist in the stored page text.** If no quote survives, the answer is exactly `The document does not say.`

## Edge cases handled

| Area | What happens |
| --- | --- |
| Same filename, different PDF | Kept as `name (2).pdf` (files are told apart by a SHA-256 fingerprint) |
| App stopped mid-import | Pages are saved every 50; the card says "Import stopped at page X of Y" |
| Garbled or very short text layer | The page is read again with Vision OCR |
| Words split across lines (`informa-`/`tion`) | Joined back before saving |
| Removing a PDF | Touch and hold → Delete PDF removes pages, index and its history |
| Long PDF summary | One summary per 12-page section, up to 8 sections |
| Model rewords a quote | Extractive engine answers from the real sentence instead |
| Long table lists | First 100 shown, all of them via Share; the list is kept in History |
| PDF re-imported with new text | Old history answers are marked outdated |
| New question after a search | Old search results are cleared |
| Question about another book or chapter | "The document does not say." plus the missing words and what this PDF is mostly about |
| Character never meets another | "Never appear together", with the pages where each appears |
| Model invents a fact, link or question | Dropped: its quote must be in the page and its words must come from that passage |
| Medical PDF refused as "sensitive" | Content-transformation guardrails, then a plain-text retry |
| Model errors on iOS 27 | `LanguageModelError` handled alongside the iOS 26 errors |

## Two apps, side by side

| | `AIDocumentAssistant` (original) | `AIDocumentAssistantOffline` (this project) |
| --- | --- | --- |
| Who answers | Mac FastAPI backend + Ollama | Apple Foundation Models on the iPhone, extractive fallback |
| Needs | The Mac on the same Wi-Fi | Nothing, works in Airplane Mode |
| Bundle ID / home-screen name | `kowshimani.AIDocumentAssistant` | `kowshimani.AIDocumentAssistantOffline` / Doc AI Offline |

Both can be installed on the same iPhone; each keeps its own PDFs and history.
