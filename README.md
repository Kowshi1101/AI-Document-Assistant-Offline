# AI Document Assistant Offline

A SwiftUI PDF assistant that runs **entirely on the iPhone**. It imports PDFs, extracts text with PDFKit, reads scanned pages with Apple Vision OCR, stores everything in a local SQLite/FTS5 database, and answers questions with Apple's on-device foundation model. Every answer comes with validated citations (filename + 1-based PDF page number). After setup, there is no server, no Mac backend, no cloud API and no network traffic, so the app works in Airplane Mode.

## How it works

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the flow diagram and the MVVM folder structure, and open [docs/how-it-works.html](docs/how-it-works.html) in a browser for an interactive walkthrough.

| Step | Where it runs | Code |
| --- | --- | --- |
| Import one or many PDFs | Files picker | `Views/Home/HomeView.swift`, `ViewModels/HomeViewModel.swift` |
| Selectable text, page by page | PDFKit on iPhone | `Services/Indexing/PDFIndexer.swift` |
| Image-only / color scanned pages | Apple Vision OCR on iPhone | `Services/Indexing/PDFIndexer.swift` |
| Documents, pages, text, FTS5 index, history | SQLite in Application Support | `Services/Storage/LocalDocumentStore.swift` |
| Search scoped to the selected PDF | SQLite FTS5 (BM25) | `LocalDocumentStore.search` |
| Answers | Apple Foundation Models (on-device), or offline extractive engine | `Services/AI/` |
| Citation validation, history | Local | `Services/AI/AnswerValidator.swift`, `Services/DocumentAssistant.swift` |
| Model status and offline readiness check | Local | `App/AppState.swift`, `Views/Readiness/OfflineReadinessView.swift` |

UI flow: home screen with **+** (Add PDF) and **History** at the top right, PDFs shown as square cards, and a PDF Assistant page for each PDF. On that page, search, **Ask On-Device AI**, answers, citations and history apply only to that PDF. The status card on the home screen opens the **Offline readiness** check.

### Answer engines

1. **Apple on-device model** (`FoundationModels`) is used when Apple Intelligence is available. The prompt contains only passages from the selected PDF. Output is structured (`@Generable`) as an exam-style answer (the direct answer, then a short explanation from the passages) plus `{source, quote}` citations. The model uses Apple's *content transformation* guardrails, since it only works on the user's own PDF; if a structured reply is still refused as sensitive (common for medical PDFs), it is asked again for a plain-text `Answer: … / Quote 1: …` reply, which is checked the same way.
2. **Offline extractive engine** is used when the device has no Apple Intelligence, when it is turned off or still downloading, or when the model refuses or fails. It answers with the stored sentences that contain every meaningful question term, and summarizes by quoting each page's opening sentences. It needs no model.

### Study features

Built for students who load a chapter, a subject or a whole book and ask about it like an exam:

| Ask | What you get | Code |
| --- | --- | --- |
| "Who is Ravi?", "Tell me about Streptococcus", "Character sketch of Ravi", "Summary of round 1" | A summary grouped under headings (Who / what, Relationships, Work, Nature, What happens, Role in the story, What it causes, Signs and symptoms, Treatment in the PDF, Prevention), each point with its page. Medical topics end with "Not medical advice." | `Services/Topics/TopicProfiler.swift` |
| "Is there any link between Ravi and Meena?", "Did Ravi and Arun ever meet?" | Family, friends, lovers, married, enemies, rivals, colleagues, the same person, or "never appear together" with the pages where each one appears | `Services/Topics/RelationshipFinder.swift` |
| "Give me important questions", "What questions can I ask?" | Up to 12 exam questions from across the PDF, each with the page that answers it | `Services/Topics/QuestionMaker.swift` |
| "Who is the author?", "Who wrote this book?", "What is the name of this book?", "When was it published?", "Who is the publisher?" | Read from the cover, title and copyright pages (first 12 and last 6 pages), e.g. "The author is George R.R. Martin." from "By George R.R. Martin". Words like "authority" in the story are never used. If those pages do not show it, the app says so. | `Services/Topics/BookInfoFinder.swift` |
| A question about something not in the PDF | "The document does not say.", plus which words are missing and what the PDF is mostly about ("This PDF is mostly about Ravi, Meena and Kalur. Your question may be about a different book, story or chapter.") | `DocumentAssistant.notFoundNote` |

A topic summary reads every sentence that names the topic, plus the sentence before it and the two after it (so "He is her cousin." is kept), up to 40 passages spread through the PDF. It sends them to the model in up to 5 batches that fit its context, keeps a fact only when its quote is in the stored page and its words come from that passage, and adds keyword-rule facts the model missed. Without the model, keyword rules sort the same sentences under the headings. A short overview is added only when its words come from the checked facts.

Either way, the result has this shape:

```json
{"answer":"...","citations":[{"filename":"...","page_number":1,"quote":"..."}]}
```

Grounding rules (ported from the original FastAPI backend):

- Evidence pages must contain **every meaningful term** of the question, so a wall-color page cannot answer a floor-color question.
- Results tables (rows like `S.No. Application Roll-number Score Rank`) are answered exactly from their rows, without the model: "score of 90000000002" quotes that roll number's row, and "how many got 422 score" counts matching rows across every page and quotes example rows. "How many absents? return those roll numbers" lists them (the first 100 in the answer, all of them through **Share**), "Summarize this PDF" describes the table: title, columns, row count, score range, ABSENT/WITHHELD counts and the top score. Range, top-N and average questions are answered from every row too: "how many scored above 600", "between 400 and 500", "top 10 scores", "average score" (`Services/Tables/`).
- Summaries follow the same rule for their topic: "Summarize this PDF" uses every page, but "Summary of round 1" uses only pages that mention *round* and the whole number *1*, and answers `The document does not say.` when none do.
- Every quote must appear in the page text stored in SQLite. It is checked against the matched passage and then again against the database. When a model slightly alters a quote, it is replaced only by the stored sentence it closely matches (≥75% word overlap).
- If no citation survives, the answer is exactly `The document does not say.` with no citations.
- When the model's wording can't be matched to a stored sentence, the extractive engine answers instead of giving up.
- Every completed question is saved with its answer, citations, PDF filename and timestamp, plus the full **Share** list for long table answers. If the PDF is later re-imported with different text, its old answers are marked as outdated in History.

## Supported devices

- iOS 26.4 or later (the project's deployment target).
- **Generated answers:** iPhones that support Apple Intelligence (iPhone 15 Pro / 15 Pro Max, the iPhone 16 family, the iPhone 17 family including iPhone 17 Pro) with Apple Intelligence turned on in a supported language.
- **All other devices:** import, OCR, search, history and extractive cited answers all work offline. Only generated answers are unavailable.

## Offline setup

1. Install the app (Xcode, TestFlight or the App Store).
2. On an Apple Intelligence iPhone, turn on **Settings › Apple Intelligence & Siri** once while online. iOS downloads and manages the model; the app ships no model weights.
3. Open the app and tap the status card. **Offline readiness** should show the Apple on-device model as ready.
4. Switch on Airplane Mode. Importing, OCR, search, answers and history keep working.

If the model is not ready, the readiness screen explains why (not supported, turned off or still downloading) and links to Settings. Meanwhile, answers use the extractive engine.

## Storage location

`<app container>/Library/Application Support/AIDocumentAssistantOffline/documents.sqlite3` (WAL mode). The tables match the old backend: `documents`, `pages`, `page_search` (FTS5) and `chat_history`. Data persists across app restarts and is included in the user's device backup. Each PDF is identified by a SHA-256 fingerprint of its file:

- Re-importing the same PDF replaces its pages and keeps its question history.
- A different PDF with the same filename is kept beside the first as `name (2).pdf`.
- Pages are saved in batches of 50 while importing. If the app is stopped mid-import, the card says where it stopped; adding the PDF again finishes it.
- Touch and hold a PDF card and choose **Delete PDF** to remove its pages, search index and history from the app (the original file is not touched). Deleting the app deletes all data.

PDFs indexed by the old Mac backend live in that backend's own database and are **not** copied to the iPhone. Import them again in the app. The old backend data is left untouched.

## Model licensing

Apple's on-device foundation model is part of iOS and is used through the public `FoundationModels` framework. Nothing is bundled or redistributed, and Apple's acceptable-use requirements for Foundation Models apply. The extractive engine uses no third-party model. The previous Ollama `qwen2.5:1.5b` model is no longer used by the app.

To add a bundled quantized model for non-Apple-Intelligence devices (for example through MLX Swift or Core ML), implement `AnswerGenerating` and pass it to `DocumentAssistant` as the fallback engine. Before shipping, check that model's and tokenizer's license and redistribution terms, plus the extra app size, memory and battery cost.

## Limitations

- Apple's model has a 4,096-token context. At most 4 passages (questions) or 12 pages (summaries) are sent, trimmed to about 6,000 characters. PDFs longer than 12 pages are summarized in sections (up to 8 sections, each from evenly spaced pages), so very long PDFs are still summarized from a sample.
- An answer that needs two pages together, or a comparison between pages, may come back as `The document does not say.`
- Results-table answers need a header row and a serial-number column (`S.No.`).
- Search matches word prefixes and is not semantic. Questions whose wording differs from the PDF may return `The document does not say.`
- Topic summaries find a character by name. A character called by another name ("the boy", a nickname) is not linked to them, and a long book is read from at most 40 mentions, spread evenly. "Hero" or "villain" is the model's reading of the quoted lines.
- The link between two characters needs both names in the same passage (a sentence and its neighbours).
- OCR quality depends on scan quality. Handwriting is not supported reliably.
- Password-protected PDFs must be unlocked before import.

## App Store packaging notes

- The app makes no network requests. The local-network Info.plist keys used for the old Mac backend have been removed. `NWPathMonitor` is used only to show whether the device is currently offline.
- No model is bundled, so the app stays small and launches without loading weights. The model is warmed up in the background after launch.
- Privacy label: no data collected; documents and questions never leave the device.
- If a bundled model is added later, consider on-demand resources or Background Assets, and test memory on the oldest supported device.

## Development

Open `AIDocumentAssistantOffline.xcodeproj` in Xcode 26.4+ and run the `AIDocumentAssistantOffline` scheme.

To run on a real iPhone, create `Signing.local.xcconfig` next to `Signing.xcconfig` containing `DEVELOPMENT_TEAM = <your Team ID>` (git ignores it), or pick your team in Xcode › Signing & Capabilities.

Unit tests (`AIDocumentAssistantOfflineTests`, 60 tests in 12 suites) cover author, title, year and publisher questions, word forms ("author" does not match "authority"), topic summaries, character links, practice questions and the not-in-this-PDF note (on a made-up story and medical note), rejection of invented facts, links and questions, exam answers that add outside knowledge, plain-text reply parsing, persistence across a store restart, PDF-scoped search and history, wrong-subject citation rejection, invented-quote rejection, extractive fallback, sectioned summaries, the JSON shape, results-table lookups, counts, ranges, top-N and averages (on made-up rows), import edge cases (same name, interrupted import, garbled text, hyphenation), Delete PDF, and the history/stale-result screen fixes. They also generate a mixed searchable + color-scanned PDF and check OCR and 1-based page numbers. On a physical Apple Intelligence iPhone, two extra tests ask the real on-device model, including the study features.

```bash
xcodebuild test -project AIDocumentAssistantOffline.xcodeproj -scheme AIDocumentAssistantOffline -destination 'platform=iOS,name=<your iPhone>' -only-testing:AIDocumentAssistantOfflineTests
```

### Relation to the original project

This is a separate copy of `../AIDocumentAssistant`, made so both apps can live side by side:

| | `AIDocumentAssistant` (original) | `AIDocumentAssistantOffline` (this project) |
| --- | --- | --- |
| Answers | Mac FastAPI backend + Ollama `qwen2.5:1.5b` over the local network | Apple Foundation Models on the iPhone, extractive fallback |
| Storage | SQLite on the Mac | SQLite inside the app on the iPhone |
| Network | Needs the Mac on the same Wi-Fi | None, works in Airplane Mode |
| Bundle ID | `kowshimani.AIDocumentAssistant` | `kowshimani.AIDocumentAssistantOffline` |
| Home-screen name | AIDocumentAssistant | Doc AI Offline |

Because the bundle IDs differ, both apps can be installed on the same iPhone at once and keep separate data. The original FastAPI + Ollama backend stays in the original project's `Backend/` folder.
