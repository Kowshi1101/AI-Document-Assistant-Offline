//
//  AIDocumentAssistantOfflineTests.swift
//  AIDocumentAssistantOfflineTests
//
//  Offline behavior of the on-device storage, search, OCR and answer grounding.
//  None of these tests uses the network.
//

import Foundation
import FoundationModels
import Testing
import UIKit
@testable import AIDocumentAssistantOffline

private func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func page(_ number: Int, _ text: String, source: String = "selectable") -> PDFPagePayload {
    PDFPagePayload(pageNumber: number, text: text, source: source)
}

/// Stands in for Apple's model so grounding can be tested deterministically.
private struct StubModel: AnswerGenerating {
    let kind = AnswerEngineKind.appleFoundationModel
    let reply: DraftAnswer

    func draft(question: String, passages: [EvidencePassage], isSummary: Bool) async throws -> DraftAnswer { reply }
}

private struct FailingModel: AnswerGenerating {
    struct Failure: Error {}
    let kind = AnswerEngineKind.appleFoundationModel

    func draft(question: String, passages: [EvidencePassage], isSummary: Bool) async throws -> DraftAnswer { throw Failure() }
}

private func seededStore(_ directory: URL) async throws -> LocalDocumentStore {
    let store = try LocalDocumentStore(directory: directory)
    try await store.replaceDocument(filename: "text.pdf", pages: [
        page(1, "The shop opens at nine a.m."),
        page(2, "The walls are red and blue."),
    ])
    try await store.replaceDocument(filename: "scan.pdf", pages: [
        page(1, "The floor is gray.", source: "vision"),
    ])
    return store
}

struct LocalStoreTests {
    @Test func searchIsPageAwareScopedAndPersistent() async throws {
        let directory = temporaryDirectory()
        let store = try await seededStore(directory)

        let walls = try await store.search("walls blue")
        #expect(walls.map { "\($0.filename)#\($0.pageNumber)" } == ["text.pdf#2"])

        // A new store on the same file simulates an app restart.
        let restarted = try LocalDocumentStore(directory: directory)
        let floor = try await restarted.search("floor gray")
        #expect(floor.first?.filename == "scan.pdf")
        #expect(floor.first?.pageNumber == 1)
        #expect(try await restarted.search("What is the shop floor color?", requireAll: true).isEmpty)
        #expect(try await restarted.search("floor gray", filename: "text.pdf").isEmpty)
        #expect(try await restarted.search("floor gray", filename: "scan.pdf").first?.filename == "scan.pdf")
        #expect(try await restarted.listDocuments().count == 2)
        #expect(await restarted.isFullTextSearchAvailable)
    }

    @Test func reimportReplacesPagesButKeepsHistory() async throws {
        let store = try await seededStore(temporaryDirectory())
        try await store.saveChat(question: "When does it open?", answer: .doesNotSay, documentFilename: "text.pdf")
        try await store.replaceDocument(filename: "text.pdf", pages: [page(1, "Completely new content about turbines.")])

        #expect(try await store.search("walls", filename: "text.pdf").isEmpty)
        #expect(try await store.search("turbines", filename: "text.pdf").count == 1)
        #expect(try await store.chatHistory(documentFilename: "text.pdf").count == 1)
        #expect(try await store.listDocuments().first { $0.filename == "text.pdf" }?.pageCount == 1)
    }

    @Test func historyIsScopedToEachPDF() async throws {
        let store = try await seededStore(temporaryDirectory())
        let citation = Citation(filename: "text.pdf", pageNumber: 2, quote: "The walls are red and blue.")
        try await store.saveChat(question: "Wall color?", answer: GroundedAnswer(answer: "Red and blue.", citations: [citation]), documentFilename: "text.pdf")
        try await store.saveChat(question: "Floor color?", answer: .doesNotSay, documentFilename: "scan.pdf")

        let textHistory = try await store.chatHistory(documentFilename: "text.pdf")
        #expect(textHistory.map(\.question) == ["Wall color?"])
        #expect(textHistory.first?.citations == [citation])
        #expect(try await store.chatHistory(documentFilename: "scan.pdf").map(\.question) == ["Floor color?"])
        #expect(try await store.chatHistory().count == 2)
    }

    @Test func rejectsZeroBasedPageNumbers() async throws {
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        await #expect(throws: LocalDocumentStore.StoreError.self) {
            try await store.replaceDocument(filename: "bad.pdf", pages: [page(0, "text")])
        }
    }
}

struct GroundingTests {
    @Test func summaryTopicIgnoresSummaryWords() {
        #expect(TextRules.summaryTopicTerms("Tell me the summary of round 1") == ["round", "1"])
        #expect(TextRules.summaryTopicTerms("Summarize this PDF") == [])
        #expect(TextRules.summaryTopicTerms("Give me the key points of the document") == [])
    }

    @Test func numbersMustMatchWholeNumbers() {
        #expect(TextRules.pageContainsAllTerms("Round 1 starts now.", terms: ["round", "1"]))
        #expect(!TextRules.pageContainsAllTerms("Round 2 starts on 10 June 2021.", terms: ["round", "1"]))
        #expect(TextRules.pageContainsAllTerms("The rounds are short.", terms: ["round"]))
    }

    @Test func wrongSubjectCitationIsRejected() {
        let match = PageMatch(pageID: 1, filename: "sample.pdf", pageNumber: 1, excerpt: "", text: "The shop walls are red and blue.")
        let passages = [EvidencePassage(source: 1, match: match, prompt: match.text)]
        let draft = DraftAnswer(answer: "Red and blue.", citations: [.init(source: 1, quote: "The shop walls are red and blue.")])
        let result = AnswerValidator.validate(draft, passages: passages, question: "What is the shop floor color?", isSummary: false)
        #expect(result == .doesNotSay)
    }

    @Test func howLongDoesNotRequireTheWordLong() {
        #expect(TextRules.subjectTerms("How long does light from the Sun take to reach Earth?") == ["light", "sun", "take", "reach", "earth"])
        #expect(TextRules.subjectTerms("How many planets are rocky?") == ["planets", "rocky"])
        // Only after "how": "long" is a real subject elsewhere.
        #expect(TextRules.subjectTerms("Who lived a long life?").contains("long"))
    }

    @Test func extractiveAnswersFromTwoNeighbouringSentences() async throws {
        let text = "The outer planets are large. Jupiter is the largest planet. Its Great Red Spot is a giant storm that has lasted for hundreds of years. Saturn has rings."
        let match = PageMatch(pageID: 1, filename: "space.pdf", pageNumber: 3, excerpt: "", text: text)
        let passages = [EvidencePassage(source: 1, match: match, prompt: text)]
        let question = "What is the Great Red Spot on Jupiter?"
        let draft = try await ExtractiveAnswerEngine().draft(question: question, passages: passages, isSummary: false)
        let result = AnswerValidator.validate(draft, passages: passages, question: question, isSummary: false)
        #expect(result != .doesNotSay)
        #expect(result.answer.contains("Great Red Spot is a giant storm"))
        #expect(result.citations.first?.pageNumber == 3)

        // Terms spread over sentences that are not next to each other are not an answer.
        let far = "Jupiter is the largest planet. Saturn has rings. Its Great Red Spot is a storm."
        let farMatch = PageMatch(pageID: 2, filename: "space.pdf", pageNumber: 4, excerpt: "", text: far)
        let farDraft = try await ExtractiveAnswerEngine().draft(question: question, passages: [EvidencePassage(source: 1, match: farMatch, prompt: far)], isSummary: false)
        #expect(farDraft.citations.isEmpty)

        // Neighbours that do not refer back are separate facts.
        let unrelated = "The floor is gray. Oak trees grow outside."
        let unrelatedMatch = PageMatch(pageID: 3, filename: "yard.pdf", pageNumber: 1, excerpt: "", text: unrelated)
        let unrelatedDraft = try await ExtractiveAnswerEngine().draft(question: "Is the floor oak?", passages: [EvidencePassage(source: 1, match: unrelatedMatch, prompt: unrelated)], isSummary: false)
        #expect(unrelatedDraft.citations.isEmpty)
    }

    @Test func invented_quotes_are_rejected_and_near_quotes_are_recovered() {
        let text = "Installation takes about twenty minutes. Restart the device afterwards."
        #expect(AnswerValidator.verifiedQuote("Installation takes about an hour on most machines.", in: text) == nil)
        #expect(AnswerValidator.verifiedQuote("Installation takes about twenty minutes", in: text) == "Installation takes about twenty minutes")
        #expect(AnswerValidator.verifiedQuote("Installation takes around twenty minutes.", in: text) == "Installation takes about twenty minutes.")
    }

    @Test func structuredJSONShape() throws {
        let answer = GroundedAnswer(answer: "Gray.", citations: [Citation(filename: "scan.pdf", pageNumber: 1, quote: "The floor is gray.")])
        #expect(answer.jsonString == #"{"answer":"Gray.","citations":[{"filename":"scan.pdf","page_number":1,"quote":"The floor is gray."}]}"#)
    }
}

struct AssistantTests {
    @Test func modelAnswerIsValidatedAndSaved() async throws {
        let store = try await seededStore(temporaryDirectory())
        let model = StubModel(reply: DraftAnswer(answer: "The floor is gray.", citations: [.init(source: 1, quote: "The floor is gray.")]))
        let assistant = DocumentAssistant(store: store, modelEngine: model, modelStatus: { .available })

        let response = try await assistant.ask("What color is the floor?", documentFilename: "scan.pdf")
        #expect(response.engine == .appleFoundationModel)
        #expect(response.answer.citations == [Citation(filename: "scan.pdf", pageNumber: 1, quote: "The floor is gray.")])
        #expect(try await assistant.history(documentFilename: "scan.pdf").first?.answer == "The floor is gray.")
    }

    @Test func questionsNeverUseAnotherPDF() async throws {
        let store = try await seededStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("What color is the floor?", documentFilename: "text.pdf")
        #expect(response.answer == .doesNotSay)
        #expect(try await assistant.history(documentFilename: "text.pdf").first?.answer == GroundedAnswer.notInDocument)
    }

    @Test func hallucinatedModelAnswerBecomesDoesNotSay() async throws {
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "yard.pdf", pages: [page(1, "The floor is gray. Oak trees grow outside.")])
        let model = StubModel(reply: DraftAnswer(answer: "The floor is oak.", citations: [.init(source: 1, quote: "The floor is made of oak planks.")]))
        let assistant = DocumentAssistant(store: store, modelEngine: model, modelStatus: { .available })
        #expect(try await assistant.ask("Is the floor oak?", documentFilename: "yard.pdf").answer == .doesNotSay)
    }

    @Test func unverifiableModelWordingFallsBackToTheRealSentence() async throws {
        let store = try await seededStore(temporaryDirectory())
        let model = StubModel(reply: DraftAnswer(answer: "The floor is oak.", citations: [.init(source: 1, quote: "The floor is made of oak planks.")]))
        let assistant = DocumentAssistant(store: store, modelEngine: model, modelStatus: { .available })
        let response = try await assistant.ask("What is the floor?", documentFilename: "scan.pdf")
        #expect(response.engine == .extractive)
        #expect(response.answer.answer == "The floor is gray.")
        #expect(response.answer.citations.first?.quote == "The floor is gray.")
    }

    @Test func longPDFSummaryCoversEverySection() async throws {
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        let pages = (1...30).map { page($0, "Chapter \($0) is about topic number \($0). It has more detail.") }
        try await store.replaceDocument(filename: "long.pdf", pages: pages)
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Summarize this PDF", documentFilename: "long.pdf")
        #expect(response.engine == .extractive)
        let text = response.answer.answer
        #expect(text.contains("Pages 1–10:") && text.contains("Pages 11–20:") && text.contains("Pages 21–30:"))
        let cited = Set(response.answer.citations.map(\.pageNumber))
        #expect(cited.contains { $0 <= 10 } && cited.contains { (11...20).contains($0) } && cited.contains { $0 >= 21 })
        #expect(DocumentAssistant.evenlySpaced(Array(try await store.pagesForDocument(filename: "long.pdf")), count: 4).map(\.pageNumber) == [1, 11, 20, 30])
    }

    @Test func extractiveFallbackAnswersWhenModelUnavailableOrFails() async throws {
        let store = try await seededStore(temporaryDirectory())
        for assistant in [
            DocumentAssistant(store: store, modelStatus: { .unsupported("test") }),
            DocumentAssistant(store: store, modelEngine: FailingModel(), modelStatus: { .available }),
        ] {
            let response = try await assistant.ask("What time does the shop open?", documentFilename: "text.pdf")
            #expect(response.engine == .extractive)
            #expect(response.answer.citations.first?.pageNumber == 1)
            #expect(response.answer.answer.contains("nine"))
        }
    }

    @Test func summaryUsesEveryPageOfSelectedPDF() async throws {
        let store = try await seededStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Summarize this PDF", documentFilename: "text.pdf")
        #expect(response.answer.citations.map(\.pageNumber) == [1, 2])
        #expect(response.answer.citations.allSatisfy { $0.filename == "text.pdf" })
    }

    @Test func summaryOfAMissingTopicSaysTheDocumentDoesNotSay() async throws {
        let store = try await seededStore(temporaryDirectory())
        // Even a model that writes a summary is ignored: no page mentions round 1.
        let model = StubModel(reply: DraftAnswer(
            answer: "The shop opens at nine and the walls are red.",
            citations: [.init(source: 1, quote: "The shop opens at nine a.m.")]
        ))
        for status in [OnDeviceModelStatus.available, .unsupported("test")] {
            let assistant = DocumentAssistant(store: store, modelEngine: model, modelStatus: { status })
            let response = try await assistant.ask("Tell me the summary of round 1", documentFilename: "text.pdf")
            #expect(response.answer == .doesNotSay)
            #expect(response.engine == .none)
        }
    }

    @Test func summaryOfATopicUsesOnlyPagesAboutIt() async throws {
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "games.pdf", pages: [
            page(1, "The tournament has two rounds. Teams register in May."),
            page(2, "Round 1 is a quiz. In round 1 each team answers ten questions."),
            page(3, "Round 2 is a debate. The final is held on 10 June."),
        ])
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })

        let round1 = try await assistant.ask("Give me a summary of round 1", documentFilename: "games.pdf")
        #expect(Set(round1.answer.citations.map(\.pageNumber)) == [2])
        #expect(round1.answer.answer.contains("quiz"))

        let round3 = try await assistant.ask("Summarize round 3", documentFilename: "games.pdf")
        #expect(round3.answer == .doesNotSay)
    }
}

/// A made-up results PDF with the same layout as published exam results:
/// header, then "S.No. Application Roll Score Rank" rows, then a footer.
private func resultsStore(_ directory: URL) async throws -> LocalDocumentStore {
    let header = "EXAM BOARD PUBLISHED RESULT S.No. Application Sequence Number Roll Number Total Score ** (Out of 720) EXAM 2026 Rank"
    let footer = "Result is displayed in ascending order of Roll Numbers. **Refer webnotice for Cut-Off Scores."
    let page1 = [
        "1 AP26000001 90000000001 331 88900", "2 AP26000002 90000000002 422 41250",
        "3 AP26000003 90000000003 ABSENT ABSENT", "4 AP26000004 90000000004 250 141350",
    ]
    let page2 = [
        "5 AP26000005 90000000005 422 41250", "6 AP26000006 90000000006 120 422",
        "7 AP26000007 90000000007 300 100001", "8 AP26000008 90000000008 ABSENT ABSENT",
    ]
    let store = try LocalDocumentStore(directory: directory)
    try await store.replaceDocument(filename: "results.pdf", pages: [
        page(1, ([header] + page1 + [footer, "Page 1 of 2"]).joined(separator: "\n")),
        page(2, ([header] + page2 + [footer, "Page 2 of 2"]).joined(separator: " ")),
    ])
    try await store.replaceDocument(filename: "text.pdf", pages: [page(1, "The shop opens at nine a.m.")])
    return store
}

struct ResultTableTests {
    @Test func parsesHeaderColumnsAndRows() throws {
        let table = try #require(ResultTable.parse("S.No. Application Number Roll Number Total Score Rank 1 AP1 900001 331 88900 2 AP2 900002 422 41250 3 AP3 900003 ABSENT ABSENT Page 1 of 9"))
        #expect(table.columns == [.serial, .application, .roll, .score, .rank])
        #expect(table.rows.count == 3)
        #expect(table.rows[2] == ["3", "AP3", "900003", "ABSENT", "ABSENT"])
        #expect(ResultTable.parse("The shop opens at nine a.m. and closes at 6.") == nil)
    }

    @Test func readsTheQuestion() {
        let lookup = TableQuestion("what is the sroce of 90000000002?")
        #expect(lookup.identifiers == ["90000000002"])
        #expect(lookup.columns == [.score])
        #expect(!lookup.isCount)
        let count = TableQuestion("How many student got the 422 score?")
        #expect(count.isCount && count.countValue == "422" && count.columns == [.score])
    }

    @Test func rollNumberLookupQuotesTheRow() async throws {
        let assistant = DocumentAssistant(store: try await resultsStore(temporaryDirectory()), modelStatus: { .available })

        let score = try await assistant.ask("What is the score of 90000000002?", documentFilename: "results.pdf")
        #expect(score.engine == .table)
        #expect(score.answer.answer == "For roll number 90000000002, the total score is 422.")
        #expect(score.answer.citations == [Citation(filename: "results.pdf", pageNumber: 1, quote: "2 AP26000002 90000000002 422 41250")])

        let whole = try await assistant.ask("90000000007", documentFilename: "results.pdf")
        #expect(whole.answer.answer == "For roll number 90000000007: application number AP26000007, total score 300, rank 100001.")
        #expect(whole.answer.citations.first?.pageNumber == 2)

        let rank = try await assistant.ask("rank of AP26000003", documentFilename: "results.pdf")
        #expect(rank.answer.answer == "For application number AP26000003, the rank is ABSENT.")

        let missing = try await assistant.ask("What is the score of 90000000099?", documentFilename: "results.pdf")
        #expect(missing.answer == .doesNotSay)
        let otherPDF = try await assistant.ask("What is the score of 90000000002?", documentFilename: "text.pdf")
        #expect(otherPDF.answer == .doesNotSay)
    }

    @Test func countsMatchingRowsAcrossEveryPage() async throws {
        let assistant = DocumentAssistant(store: try await resultsStore(temporaryDirectory()), modelStatus: { .available })

        let score = try await assistant.ask("How many student got the 422 score?", documentFilename: "results.pdf")
        #expect(score.engine == .table)
        #expect(score.answer.answer == "In this PDF, 2 entries have a total score of 422. Example rows are quoted below.")
        #expect(score.answer.citations.map(\.pageNumber) == [1, 2])

        let anyColumn = try await assistant.ask("How many 422?", documentFilename: "results.pdf")
        #expect(anyColumn.answer.answer == "In this PDF, 3 entries contain 422: as total score in 2 and rank in 1. Example rows are quoted below.")

        let absent = try await assistant.ask("How many were absent in score?", documentFilename: "results.pdf")
        #expect(absent.answer.answer.hasPrefix("In this PDF, 2 entries are marked ABSENT for total score."))

        let none = try await assistant.ask("How many got 999 score?", documentFilename: "results.pdf")
        #expect(none.answer == .doesNotSay)
    }

    @Test func listsRollNumbersAndSharesLongLists() async throws {
        let assistant = DocumentAssistant(store: try await resultsStore(temporaryDirectory()), modelStatus: { .available })
        let absent = try await assistant.ask("how absents are there? return those roll number", documentFilename: "results.pdf")
        #expect(absent.engine == .table)
        #expect(absent.answer.answer == "In this PDF, 2 entries are marked ABSENT for total score and rank. Their roll numbers: 90000000003, 90000000008. Example rows are quoted below.")
        #expect(absent.export == nil)
    }

    @Test func longListsGoToTheShareButton() async throws {
        let header = "RESULT S.No. Roll Number Score"
        let rows = (1...250).map { "\($0) \(80000000000 + $0) \($0 % 2 == 0 ? "ABSENT" : "100")" }
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "big.pdf", pages: [page(1, ([header] + rows).joined(separator: " "))])
        let assistant = DocumentAssistant(store: store, modelStatus: { .available })
        let response = try await assistant.ask("list the roll numbers of absentees", documentFilename: "big.pdf")
        #expect(response.answer.answer.contains("125 entries are marked ABSENT for score"))
        #expect(response.answer.answer.contains("… and 25 more. Tap Share to get all 125."))
        let export = try #require(response.export)
        #expect(export.text.split(separator: "\n").count == 126)
        #expect(export.text.hasPrefix("roll number\n80000000002\n"))
    }

    @Test func summarizesAResultsTable() async throws {
        let assistant = DocumentAssistant(store: try await resultsStore(temporaryDirectory()), modelStatus: { .available })
        for question in ["summaries what's in this pdf", "Summarize this PDF", "What is in this PDF?"] {
            let response = try await assistant.ask(question, documentFilename: "results.pdf")
            #expect(response.engine == .table)
            let text = response.answer.answer
            #expect(text.hasPrefix("This PDF is the EXAM BOARD PUBLISHED RESULT."))
            #expect(text.contains("table of 8 entries on 2 pages, with the columns S.No., application number, roll number, total score and rank"))
            #expect(text.contains("The total score ranges from 120 to 422"))
            #expect(text.contains("2 entries are marked ABSENT"))
            #expect(text.contains("The highest total score, 422, belongs to roll number 90000000002."))
            #expect(response.answer.citations.first?.quote == "EXAM BOARD PUBLISHED RESULT")
        }
        // Ordinary PDFs still get the normal summary.
        let shop = try await assistant.ask("Summarize this PDF", documentFilename: "text.pdf")
        #expect(shop.engine != .table)
    }
}

struct TableEdgeCaseTests {
    private func assistant() async throws -> DocumentAssistant {
        DocumentAssistant(store: try await resultsStore(temporaryDirectory()), modelStatus: { .available })
    }

    @Test func sixDigitValuesAreCountedNotLookedUp() async throws {
        let rank = try await assistant().ask("how many have rank 100001", documentFilename: "results.pdf")
        #expect(rank.answer.answer.hasPrefix("In this PDF, 1 entry has a rank of 100001."))
        let who = try await assistant().ask("who has rank 422", documentFilename: "results.pdf")
        #expect(who.answer.answer == "In this PDF, 1 entry has a rank of 422. Their roll numbers: 90000000006. An example row is quoted below.")
    }

    @Test func rangesTopNAndAverages() async throws {
        let a = try await assistant()
        let above = try await a.ask("how many scored above 300", documentFilename: "results.pdf")
        #expect(above.answer.answer.hasPrefix("In this PDF, 3 entries have a total score above 300."))
        let between = try await a.ask("list roll numbers with score between 250 and 331", documentFilename: "results.pdf")
        #expect(between.answer.answer.contains("3 entries have a total score between 250 and 331. Their roll numbers: 90000000001, 90000000004, 90000000007."))
        let top = try await a.ask("top 3 scores", documentFilename: "results.pdf")
        #expect(top.answer.answer == "Top 3 by total score: 1. total score 422 — roll number 90000000002; 2. total score 422 — roll number 90000000005; 3. total score 331 — roll number 90000000001.")
        #expect(top.answer.citations.count == 3)
        let highest = try await a.ask("who got the highest score?", documentFilename: "results.pdf")
        #expect(highest.answer.answer == "The best total score in this PDF is 422, for roll number 90000000002.")
        let bestRank = try await a.ask("who has the highest rank", documentFilename: "results.pdf")
        #expect(bestRank.answer.answer == "The best rank in this PDF is 422, for roll number 90000000006.")
        let average = try await a.ask("what is the average score", documentFilename: "results.pdf")
        #expect(average.answer.answer.hasPrefix("The average total score is 307.5 across 6 entries"))
        #expect(average.answer.answer.hasSuffix("It ranges from 120 (roll number 90000000006) to 422 (roll number 90000000002)."))
        #expect(average.engine == .table)
    }

    @Test func pagesWithoutAHeaderUseTheFirstPagesColumns() async throws {
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "list.pdf", pages: [
            page(1, "MERIT LIST S.No. Roll Number Total Score Rank 1 70000001 500 1 2 70000002 450 2 3 70000003 400 3"),
            page(2, "4 70000004 77 9 5 70000005 77 10 6 70000006 ABSENT ABSENT"),
        ])
        let assistant = DocumentAssistant(store: store, modelStatus: { .available })
        let lookup = try await assistant.ask("score of 70000005", documentFilename: "list.pdf")
        #expect(lookup.answer.answer == "For roll number 70000005, the total score is 77.")
        #expect(lookup.answer.citations.first?.pageNumber == 2)
        let count = try await assistant.ask("how many got 77 score", documentFilename: "list.pdf")
        #expect(count.answer.answer.hasPrefix("In this PDF, 2 entries have a total score of 77."))
        let summary = try await assistant.ask("summarize this pdf", documentFilename: "list.pdf")
        #expect(summary.answer.answer.contains("table of 6 entries on 2 pages"))
    }

    @Test func multiWordNamesStayInOneCell() async throws {
        let table = try #require(ResultTable.parse("S.No. Name Roll Number Marks 1 Rahul Kumar 70000001 450 2 Priya 70000002 380 3 Anil Kumar Singh 70000003 ABSENT 4 Meena R 70000004 299 Page 1 of 1"))
        #expect(table.columns == [.serial, .name, .roll, .score])
        #expect(table.rows.map { $0[1] } == ["Rahul Kumar", "Priya", "Anil Kumar Singh", "Meena R"])
        #expect(table.rows[3] == ["4", "Meena R", "70000004", "299"])
        #expect(table.footer == "Page 1 of 1")

        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "names.pdf", pages: [page(1, "S.No. Name Roll Number Marks 1 Rahul Kumar 70000001 450 2 Priya 70000002 380 3 Anil Kumar Singh 70000003 ABSENT 4 Meena R 70000004 299")])
        let assistant = DocumentAssistant(store: store, modelStatus: { .available })
        #expect(try await assistant.ask("name of 70000003", documentFilename: "names.pdf").answer.answer == "For roll number 70000003, the name is Anil Kumar Singh.")
        #expect(try await assistant.ask("marks of 70000003", documentFilename: "names.pdf").answer.answer == "For roll number 70000003, the score is ABSENT.")
    }

    @Test func repeatedRollNumbersReturnEveryRow() async throws {
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "dup.pdf", pages: [page(1, "S.No. Roll Number Score 1 70000001 450 2 70000002 380 3 70000001 410")])
        let assistant = DocumentAssistant(store: store, modelStatus: { .available })
        let response = try await assistant.ask("score of 70000001", documentFilename: "dup.pdf")
        #expect(response.answer.answer == "70000001 appears in 2 rows. 1. For roll number 70000001, the score is 450. 2. For roll number 70000001, the score is 410.")
        #expect(response.answer.citations.count == 2)
    }

    @Test func ordinaryPDFsIgnoreTableWords() async throws {
        let store = try await seededStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("What is the highest price?", documentFilename: "text.pdf")
        #expect(response.engine != .table)
    }
}

/// Generates real PDFs on the device and runs them through PDFKit and Vision.
struct PDFIndexingTests {
    private enum Kind { case text, scanned, scannedWithPageNumber }

    private func makePDF(_ pages: [(Kind, String)]) throws -> URL {
        let bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let url = temporaryDirectory().appendingPathComponent("generated.pdf")
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 28), .foregroundColor: UIColor.black]
        try UIGraphicsPDFRenderer(bounds: bounds).writePDF(to: url) { context in
            for (kind, text) in pages {
                context.beginPage()
                switch kind {
                case .text:
                    (text as NSString).draw(in: bounds.insetBy(dx: 40, dy: 60), withAttributes: attributes)
                case .scanned, .scannedWithPageNumber:
                    // A color raster image with no text layer, like a phone scan.
                    let image = UIGraphicsImageRenderer(size: bounds.size).image { _ in
                        UIColor(red: 1, green: 0.96, blue: 0.85, alpha: 1).setFill()
                        UIRectFill(CGRect(origin: .zero, size: bounds.size))
                        (text as NSString).draw(in: bounds.insetBy(dx: 40, dy: 60), withAttributes: [
                            .font: UIFont.boldSystemFont(ofSize: 30), .foregroundColor: UIColor(red: 0.1, green: 0.2, blue: 0.6, alpha: 1),
                        ])
                    }
                    image.draw(in: bounds)
                    if kind == .scannedWithPageNumber {
                        // A real text layer holding only the page number.
                        ("p. 7" as NSString).draw(at: CGPoint(x: 290, y: 760), withAttributes: [.font: UIFont.systemFont(ofSize: 9)])
                    }
                }
            }
        }
        return url
    }

    @Test func mixedSearchableAndScannedPDFKeepsPageNumbers() async throws {
        let url = try makePDF([
            (.text, "Chapter one describes the harbor lighthouse."),
            (.scanned, "Invoice total is 4200 rupees"),
            (.text, "Chapter three covers the river bridge."),
        ])
        let pages = try PDFIndexer.pages(from: url)
        #expect(pages.map(\.pageNumber) == [1, 2, 3])
        #expect(pages.map(\.source) == ["selectable", "vision", "selectable"])
        #expect(pages[1].text.lowercased().contains("invoice"))

        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "mixed.pdf", pages: pages)
        #expect(try await store.search("invoice total", filename: "mixed.pdf").first?.pageNumber == 2)
        #expect(try await store.search("bridge", filename: "mixed.pdf").first?.pageNumber == 3)
    }

    @Test func mostlyScannedPageWithATinyTextLayerIsReadWithOCR() throws {
        let url = try makePDF([(.scannedWithPageNumber, "Delivery address is Gandhi Road Chennai")])
        let pages = try PDFIndexer.pages(from: url)
        #expect(pages.first?.source == "vision")
        #expect(pages.first?.text.lowercased().contains("gandhi") == true)
    }

    @Test func batchedImportSavesAsItGoes() async throws {
        let url = try makePDF([(.text, "First page about apples."), (.text, "Second page about bananas."), (.text, "Third page about cherries.")])
        let assistant = DocumentAssistant(store: try LocalDocumentStore(directory: temporaryDirectory()))
        let target = try await HomeViewModel.read(url, into: assistant, batchSize: 2) { _, _ in }
        #expect(target.filename == "generated.pdf")
        let document = try #require(try await assistant.documents().first)
        #expect(document.pageCount == 3 && document.storedPageCount == 3 && document.isComplete)
        #expect(try await assistant.search("cherries", documentFilename: "generated.pdf").first?.pageNumber == 3)
    }
}

struct ImportEdgeCaseTests {
    @Test func cleansLineEndHyphensOnly() {
        #expect(PDFIndexer.cleaned("the informa-\ntion desk") == "the information desk")
        #expect(PDFIndexer.cleaned("PRE-TEST 2026") == "PRE-TEST 2026")
        #expect(PDFIndexer.cleaned("well-\nKnown") == "well-\nKnown")
    }

    @Test func detectsGarbledTextLayers() {
        #expect(PDFIndexer.looksGarbled(String(repeating: "\u{E011}\u{E02A}\u{FFFD} ", count: 20)))
        #expect(PDFIndexer.looksGarbled(String(repeating: "#$%&*@!~^ ", count: 10)))
        #expect(!PDFIndexer.looksGarbled("The shop opens at nine a.m. and closes at six p.m. every day."))
        #expect(!PDFIndexer.looksGarbled("1 AP26000001 90000000001 331 88900 2 AP26000002 90000000002 328 90900"))
    }

    @Test func sameNameDifferentPDFIsKeptBesideTheFirst() async throws {
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        let first = try await store.beginDocument(filename: "report.pdf", pageCount: 1, fingerprint: "aaa")
        try await store.appendPages([page(1, "Old report about trains.")], to: first)
        try await store.saveChat(question: "trains?", answer: .doesNotSay, documentFilename: "report.pdf")

        let other = try await store.beginDocument(filename: "report.pdf", pageCount: 1, fingerprint: "bbb")
        #expect(other.filename == "report (2).pdf" && !other.replacedExisting)
        try await store.appendPages([page(1, "New report about ships.")], to: other)

        let again = try await store.beginDocument(filename: "report.pdf", pageCount: 1, fingerprint: "aaa")
        #expect(again.filename == "report.pdf" && again.replacedExisting)
        try await store.appendPages([page(1, "Old report about trains.")], to: again)

        #expect(Set(try await store.listDocuments().map(\.filename)) == ["report.pdf", "report (2).pdf"])
        #expect(try await store.chatHistory(documentFilename: "report.pdf").count == 1)
        #expect(try await store.search("ships", filename: "report.pdf").isEmpty)
    }

    @Test func interruptedImportIsMarkedIncomplete() async throws {
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        let target = try await store.beginDocument(filename: "big.pdf", pageCount: 3, fingerprint: "ccc")
        try await store.appendPages([page(1, "Page one."), page(2, "Page two.")], to: target)
        let document = try #require(try await store.listDocuments().first)
        #expect(!document.isComplete && document.storedPageCount == 2)
    }

    @Test func deletingAPDFRemovesPagesSearchAndHistoryOnly() async throws {
        let directory = temporaryDirectory()
        let store = try await seededStore(directory)
        try await store.saveChat(question: "When?", answer: .doesNotSay, documentFilename: "text.pdf")
        try await store.saveChat(question: "Floor?", answer: .doesNotSay, documentFilename: "scan.pdf")
        try await store.deleteDocument(filename: "text.pdf")

        #expect(try await store.listDocuments().map(\.filename) == ["scan.pdf"])
        #expect(try await store.search("shop").isEmpty)
        #expect(try await store.chatHistory(documentFilename: "text.pdf").isEmpty)
        #expect(try await store.chatHistory(documentFilename: "scan.pdf").count == 1)
        // Still deleted after reopening the database.
        #expect(try await LocalDocumentStore(directory: directory).listDocuments().map(\.filename) == ["scan.pdf"])
    }
}

#if targetEnvironment(simulator)
private let isPhysicalDevice = false
#else
private let isPhysicalDevice = true
#endif

/// Runs on a physical Apple Intelligence iPhone (such as iPhone 17 Pro) with
/// the real on-device model. The simulator can report the model as available
/// while generation fails, so it is skipped there.
struct OnDeviceModelTests {
    @Test(.enabled(if: isPhysicalDevice && OnDeviceModelStatus.current().isAvailable))
    func realModelAnswersFromTheSelectedPDFOnly() async throws {
        let store = try await seededStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store)

        let answered = try await assistant.ask("What time does the shop open?", documentFilename: "text.pdf")
        print("On-device answer:", answered.answer.jsonString, answered.engine.rawValue)
        #expect(answered.engine == .appleFoundationModel)
        #expect(answered.answer.answer.lowercased().contains("nine"))
        #expect(answered.answer.citations.first?.pageNumber == 1)

        let refused = try await assistant.ask("What color is the shop floor?", documentFilename: "text.pdf")
        #expect(refused.answer == .doesNotSay)

        let summary = try await assistant.ask("Summarize this PDF", documentFilename: "text.pdf")
        print("On-device summary:", summary.answer.jsonString, summary.engine.rawValue)
        #expect(!summary.answer.citations.isEmpty)
    }
}

/// The study features with the real on-device model (physical iPhone only).
struct OnDeviceStudyTests {
    @Test(.enabled(if: isPhysicalDevice && OnDeviceModelStatus.current().isAvailable))
    func realModelWritesSummariesLinksAndQuestions() async throws {
        let store = try await studyStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store)

        let ravi = try await assistant.ask("Who is Ravi?", documentFilename: "story.pdf")
        print("On-device character summary (\(ravi.engine.rawValue)):\n\(ravi.answer.answer)")
        #expect(ravi.answer.answer.hasPrefix("Ravi"))
        #expect(!ravi.answer.citations.isEmpty)

        let strep = try await assistant.ask("Tell me about Streptococcus", documentFilename: "med.pdf")
        print("On-device medical summary (\(strep.engine.rawValue)):\n\(strep.answer.answer)")
        #expect(strep.answer.answer.contains("Not medical advice."))

        let link = try await assistant.ask("Is there any link between Ravi and Meena?", documentFilename: "story.pdf")
        print("On-device link (\(link.engine.rawValue)):\n\(link.answer.answer)")
        #expect(link.answer.answer.hasPrefix("Ravi and Meena:"))

        let questions = try await assistant.ask("Give me important questions", documentFilename: "med.pdf")
        print("On-device questions (\(questions.engine.rawValue)):\n\(questions.answer.answer)")
        #expect(!questions.answer.citations.isEmpty)

        let exam = try await assistant.ask("What does Streptococcus cause?", documentFilename: "med.pdf")
        print("On-device exam answer (\(exam.engine.rawValue)):\n\(exam.answer.answer)")
        #expect(exam.answer.answer.lowercased().contains("throat"))
    }
}

struct ScreenEdgeCaseTests {
    @Test func shareListIsKeptInHistory() async throws {
        let header = "RESULT S.No. Roll Number Score"
        let rows = (1...250).map { "\($0) \(80000000000 + $0) \($0 % 2 == 0 ? "ABSENT" : "100")" }
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "big.pdf", pages: [page(1, ([header] + rows).joined(separator: " "))])
        let assistant = DocumentAssistant(store: store, modelStatus: { .available })
        let response = try await assistant.ask("list the roll numbers of absentees", documentFilename: "big.pdf")

        let saved = try #require(try await assistant.history(documentFilename: "big.pdf").first)
        #expect(saved.export != nil && saved.export == response.export)
        #expect(!saved.isOutdated)
    }

    @Test func historyIsMarkedOutdatedWhenThePDFChanges() async throws {
        let store = try await seededStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        _ = try await assistant.ask("What time does the shop open?", documentFilename: "text.pdf")
        #expect(try await assistant.history(documentFilename: "text.pdf").first?.isOutdated == false)

        try await store.replaceDocument(filename: "text.pdf", pages: [page(1, "The shop opens at ten a.m.")])
        #expect(try await assistant.history(documentFilename: "text.pdf").first?.isOutdated == true)
    }

    @Test func askingSomethingNewClearsOldSearchResults() async throws {
        let store = try await seededStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let document = try #require(try await store.listDocuments().first { $0.filename == "text.pdf" })
        let viewModel = DocumentDetailViewModel(document: document, assistant: assistant)

        viewModel.query = "shop"
        await viewModel.search()
        #expect(!viewModel.results.isEmpty)
        await viewModel.ask()
        #expect(!viewModel.results.isEmpty)

        viewModel.query = "What colour are the walls?"
        await viewModel.ask()
        #expect(viewModel.results.isEmpty && !viewModel.hasSearched)
        #expect(viewModel.response != nil)
    }
}

// MARK: - Study features: topic summaries, links, practice questions

/// A made-up story and a made-up medical note.
private func studyStore(_ directory: URL) async throws -> LocalDocumentStore {
    let store = try LocalDocumentStore(directory: directory)
    try await store.replaceDocument(filename: "story.pdf", pages: [
        page(1, "Kalur is a small village by the river. Ravi is a farmer's son from Kalur. He runs his father's rice mill."),
        page(2, "Meena is Ravi's cousin. She lives in the town. Ravi visits Meena every Sunday."),
        page(3, "Vikram is a greedy landlord. He hated Ravi and burned the mill."),
        page(4, "Arun works at the post office in the town. Arun never left the town."),
        page(5, "At the end, Ravi saves Meena from the fire. Everyone calls Ravi the hero of Kalur."),
    ])
    try await store.replaceDocument(filename: "med.pdf", pages: [
        page(1, "Streptococcus is a bacteria that causes throat infection. It spreads through coughing. Symptoms include sore throat and fever."),
        page(2, "Streptococcus infection is treated with penicillin for ten days. Washing hands helps prevent the infection."),
    ])
    return store
}

/// Stands in for Apple's model in the study features.
private struct StubStudyModel: StudyGenerating {
    var facts = TopicFactDraft(kind: "", facts: [])
    var overview = ""
    var relationship = RelationshipDraft(kind: .unclear, explanation: "", evidence: [])
    var questions: [QuestionDraft] = []
    var story = StoryDraft(name: "", answer: "", evidence: [])

    func facts(topic: String, passages: [EvidencePassage]) async throws -> TopicFactDraft { facts }
    func overview(topic: String, kind: String, facts: [String]) async throws -> String { overview }
    func relationship(first: String, second: String, passages: [EvidencePassage]) async throws -> RelationshipDraft { relationship }
    func questions(passages: [EvidencePassage]) async throws -> [QuestionDraft] { questions }
    func storyAnswer(question: String, characters: String, passages: [EvidencePassage]) async throws -> StoryDraft { story }
}

struct StudyFeatureTests {
    @Test func recognisesTopicLinkAndPracticeQuestions() {
        #expect(TextRules.topicTerms("Who is Ravi?") == ["ravi"])
        #expect(TextRules.topicTerms("Tell me about Streptococcus") == ["streptococcus"])
        #expect(TextRules.topicTerms("What is malaria?") == ["malaria"])
        #expect(TextRules.topicTerms("What is a virus?") == ["virus"])
        #expect(TextRules.topicTerms("What is Ravi's character?") == ["ravi"])
        #expect(TextRules.topicTerms("Give me a character sketch of Ravi") == ["ravi"])
        #expect(TextRules.topicTerms("Character summary of Ravi") == ["ravi"])
        #expect(TextRules.topicTerms("Summary of round 1") == ["round", "1"])
        #expect(TextRules.topicTerms("What is the floor color?") == nil)
        #expect(TextRules.topicTerms("What time does the shop open?") == nil)
        #expect(TextRules.topicTerms("Who is the hero?") == nil)
        #expect(TextRules.topicTerms("Who is Ravi's cousin?") == nil)
        #expect(TextRules.topicTerms("Summarize this PDF") == nil)

        let pairs = [
            "Is there any link between Ravi and Meena?", "What is the relationship between Ravi and Meena",
            "How is Ravi related to Meena?", "Are Ravi and Meena friends?", "Did Ravi and Meena ever meet?",
        ]
        for question in pairs {
            let pair = TextRules.relationshipPair(question)
            #expect(pair?.first == ["ravi"] && pair?.second == ["meena"], "\(question)")
        }
        #expect(TextRules.relationshipPair("Who is Ravi?") == nil)

        #expect(TextRules.isPracticeQuestionRequest("What questions can I ask from this?"))
        #expect(TextRules.isPracticeQuestionRequest("Give me important questions"))
        #expect(!TextRules.isPracticeQuestionRequest("What time does the shop open?"))
    }

    @Test func characterSummaryWithoutTheModelGroupsEveryMention() async throws {
        let store = try await studyStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Who is Ravi?", documentFilename: "story.pdf")
        let text = response.answer.answer
        print("Character summary:\n\(text)")

        #expect(response.engine == .extractive)
        #expect(text.hasPrefix("Ravi"))
        #expect(text.contains("Who / what\n• Ravi is a farmer's son from Kalur (p. 1)"))
        #expect(text.contains("Work\n• He runs his father's rice mill (p. 1)"))
        #expect(text.contains("Relationships\n• Meena is Ravi's cousin (p. 2)"))
        #expect(text.contains("Role in the story\n• Everyone calls Ravi the hero of Kalur (p. 5)"))
        #expect(!text.contains("Arun"))
        #expect(Set(response.answer.citations.map(\.pageNumber)).isSubset(of: [1, 2, 3, 5]))
    }

    @Test func modelFactsAreKeptOnlyWhenThePDFSaysThem() async throws {
        let store = try await studyStore(temporaryDirectory())
        let model = StubStudyModel(
            facts: TopicFactDraft(kind: "character", facts: [
                .init(category: .relationships, fact: "Cousin of Meena", source: 2, quote: "Meena is Ravi's cousin."),
                .init(category: .work, fact: "Owns a red car", source: 1, quote: "Ravi owns a red car."),
                .init(category: .identity, fact: "A famous doctor in London", source: 1, quote: "Ravi is a farmer's son from Kalur."),
                .init(category: .role, fact: "The hero of the story", source: 9, quote: "Everyone calls Ravi the hero of Kalur."),
            ]),
            overview: "Ravi is Meena's cousin and the hero of Kalur."
        )
        let assistant = DocumentAssistant(store: store, topicEngine: model, modelStatus: { .available })
        let response = try await assistant.ask("Tell me about Ravi", documentFilename: "story.pdf")
        let text = response.answer.answer

        #expect(response.engine == .appleFoundationModel)
        #expect(text.hasPrefix("Ravi (character)\nRavi is Meena's cousin and the hero of Kalur."))
        #expect(text.contains("• Cousin of Meena (p. 2)"))
        #expect(text.contains("• The hero of the story (p. 5)"))
        #expect(!text.contains("red car") && !text.contains("London"))
    }

    @Test func medicalTopicListsCauseTreatmentAndPrevention() async throws {
        let store = try await studyStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let text = try await assistant.ask("Tell me about Streptococcus", documentFilename: "med.pdf").answer.answer
        print("Medical summary:\n\(text)")

        #expect(text.contains("Who / what\n• Streptococcus is a bacteria that causes throat infection (p. 1)"))
        #expect(text.contains("Signs and symptoms\n• Symptoms include sore throat and fever (p. 1)"))
        #expect(text.contains("Treatment in the PDF\n• Streptococcus infection is treated with penicillin for ten days (p. 2)"))
        #expect(text.contains("Prevention\n• Washing hands helps prevent the infection (p. 2)"))
        #expect(text.contains("Not medical advice."))
    }

    @Test func linksBetweenTwoCharacters() async throws {
        let store = try await studyStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })

        let cousins = try await assistant.ask("Is there any link between Ravi and Meena?", documentFilename: "story.pdf")
        #expect(cousins.answer.answer.hasPrefix("Ravi and Meena: Family"))
        #expect(cousins.answer.citations.first?.quote == "Meena is Ravi's cousin.")

        let enemies = try await assistant.ask("How is Ravi related to Vikram?", documentFilename: "story.pdf")
        #expect(enemies.answer.answer.hasPrefix("Ravi and Vikram: Enemies"))
        #expect(enemies.answer.citations.first?.pageNumber == 3)

        let strangers = try await assistant.ask("Did Ravi and Arun ever meet?", documentFilename: "story.pdf")
        #expect(strangers.answer.answer.contains("never appear together"))
        #expect(strangers.answer.answer.contains("Ravi appears on pages 1, 2, 3 and 5; Arun appears on page 4."))
        #expect(Set(strangers.answer.citations.map(\.pageNumber)) == [1, 4])

        let missing = try await assistant.ask("Are Ravi and Arjun friends?", documentFilename: "story.pdf")
        #expect(missing.answer == .doesNotSay)
        #expect(missing.note?.contains("\u{201C}Arjun\u{201D} is not mentioned anywhere in this PDF") == true)
    }

    @Test func modelLinkNeedsARealQuote() async throws {
        let store = try await studyStore(temporaryDirectory())
        let invented = StubStudyModel(relationship: RelationshipDraft(
            kind: .lovers, explanation: "They fell in love in Paris.", evidence: [.init(source: 1, quote: "Ravi married Meena in Paris.")]
        ))
        let assistant = DocumentAssistant(store: store, topicEngine: invented, modelStatus: { .available })
        let response = try await assistant.ask("Is there any link between Ravi and Meena?", documentFilename: "story.pdf")
        // The invented verdict is dropped; the keyword rules answer instead.
        #expect(response.engine == .extractive)
        #expect(response.answer.answer.hasPrefix("Ravi and Meena: Family"))
        #expect(!response.answer.answer.contains("Paris"))
    }

    @Test func practiceQuestionsComeFromThePDF() async throws {
        let store = try await studyStore(temporaryDirectory())
        let offline = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let rules = try await offline.ask("Give me important questions", documentFilename: "med.pdf")
        #expect(rules.answer.answer.contains("1. What is Streptococcus? (p. 1)"))

        let model = StubStudyModel(questions: [
            QuestionDraft(question: "What does Streptococcus cause?", source: 1, quote: "Streptococcus is a bacteria that causes throat infection."),
            QuestionDraft(question: "Which country found Streptococcus first?", source: 1, quote: "It was found in Vienna."),
        ])
        let withModel = DocumentAssistant(store: store, topicEngine: model, modelStatus: { .available })
        let response = try await withModel.ask("What questions can I ask?", documentFilename: "med.pdf")
        #expect(response.engine == .appleFoundationModel)
        #expect(response.answer.answer.contains("1. What does Streptococcus cause? (p. 1)"))
        #expect(!response.answer.answer.contains("Vienna") && !response.answer.answer.contains("country"))
    }

    @Test func questionAboutAnotherBookSaysWhatThisPDFIsAbout() async throws {
        let store = try await studyStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Who is Arjun?", documentFilename: "story.pdf")
        #expect(response.answer == .doesNotSay)
        let note = try #require(response.note)
        #expect(note.contains("is not mentioned anywhere in this PDF"))
        #expect(note.hasPrefix("\u{201C}Arjun\u{201D} is not mentioned"))
        #expect(note.contains("This PDF is mostly about Ravi,") && note.contains("Meena") && note.contains("Kalur"))
        #expect(note.contains("different book, story or chapter"))
    }

    @Test func plainTextRepliesAreParsedEvenWhenMessy() {
        let match = PageMatch(pageID: 1, filename: "med.pdf", pageNumber: 1, excerpt: "",
                              text: "Streptococcus is a bacteria that causes throat infection. It spreads through coughing.")
        let passages = [EvidencePassage(source: 1, match: match, prompt: match.text)]
        // The exact shape the iPhone's model produced once: one line, the placeholder echoed.
        let messy = "Answer: Streptococcus causes throat infection. Quote [<passage number>]: Streptococcus is a bacteria that causes throat infection. Write one Quote line for each passage used."
        let draft = FoundationModelAnswerEngine.parsePlainText(messy, passages: passages)
        #expect(draft.answer == "Streptococcus causes throat infection.")
        #expect(draft.citations.map(\.quote) == ["Streptococcus is a bacteria that causes throat infection."])
        #expect(draft.citations.first?.source == 1)

        let tidy = FoundationModelAnswerEngine.parsePlainText("Answer: It spreads through coughing.\nQuote 1: It spreads through coughing.", passages: passages)
        #expect(tidy.answer == "It spreads through coughing.")
        #expect(tidy.citations.first?.quote == "It spreads through coughing.")
    }

    @Test func examAnswerMustComeFromThePassages() async throws {
        let store = try await seededStore(temporaryDirectory())
        let model = StubModel(reply: DraftAnswer(
            answer: "The shop opens at nine a.m. Most shops in Europe open early because of tradition.",
            citations: [.init(source: 1, quote: "The shop opens at nine a.m.")]
        ))
        let assistant = DocumentAssistant(store: store, modelEngine: model, modelStatus: { .available })
        let response = try await assistant.ask("What time does the shop open?", documentFilename: "text.pdf")
        #expect(response.engine == .extractive)
        #expect(!response.answer.answer.contains("Europe"))
    }
}

// MARK: - Questions about the book itself (author, title, year, publisher)

/// A made-up novel with a cover, a title page and a copyright line.
private func novelStore(_ directory: URL) async throws -> LocalDocumentStore {
    let store = try await studyStore(directory)
    try await store.replaceDocument(filename: "novel.pdf", pages: [
        page(1, "\"A WONDERFUL READ.\" - DAILY NEWS THE RIVER SONG ASHA K. VARMA"),
        page(2, "THE RIVER SONG Book One of The Kalur Tales By Asha K. Varma Contents Prologue Chapter 1 Chapter 2"),
        page(3, "Copyright © 2004 by Asha K. Varma. All rights reserved. Published by Lotus Books."),
        page(4, "\u{201C}By whose authority?\u{201D} she asked. The authority of the river council was old."),
        page(5, "Ravi read the letter written by Meena Rao. Meena Rao wrote the letter by the river."),
    ])
    return store
}

struct BookInfoTests {
    @Test func recognisesQuestionsAboutTheBook() {
        #expect(TextRules.bookInfoRequest("Who is the author?")?.kind == .author)
        #expect(TextRules.bookInfoRequest("Who is the author of this pdf")?.extraTerms == [])
        #expect(TextRules.bookInfoRequest("Who wrote this book?")?.kind == .author)
        #expect(TextRules.bookInfoRequest("Who is the writer of this novel?")?.kind == .author)
        let named = TextRules.bookInfoRequest("Who wrote Game of Thrones?")
        #expect(named?.kind == .author && named?.extraTerms == ["game", "thrones"])
        #expect(TextRules.bookInfoRequest("What is the name of this book?")?.kind == .title)
        #expect(TextRules.bookInfoRequest("What is the title?")?.kind == .title)
        #expect(TextRules.bookInfoRequest("When was this book published?")?.kind == .year)
        #expect(TextRules.bookInfoRequest("Who is the publisher?")?.kind == .publisher)
        #expect(TextRules.bookInfoRequest("Who is Ravi?") == nil)
        #expect(TextRules.bookInfoRequest("What is the floor color?") == nil)
        #expect(TextRules.bookInfoRequest("What is the name of Ravi's cousin?") == nil)
        #expect(TextRules.topicTerms("Tell me the summary of this book") == nil)
    }

    @Test func wordFormsDoNotMatchDifferentWords() {
        #expect(!TextRules.isForm("authority", of: "author"))
        #expect(TextRules.isForm("authors", of: "author"))
        #expect(TextRules.isForm("shops", of: "shop"))
        #expect(TextRules.isForm("closing", of: "close"))
        #expect(TextRules.isForm("cities", of: "city"))
        #expect(!TextRules.pageContainsAllTerms("By whose authority?", terms: ["author"]))
    }

    @Test func authorComesFromTheTitlePageNotTheStory() async throws {
        let store = try await novelStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        for question in ["Who is the author?", "Who is the author of this book?", "Who wrote The River Song?", "who is the writer"] {
            let response = try await assistant.ask(question, documentFilename: "novel.pdf")
            #expect(response.answer.answer == "The author is Asha K. Varma.", "\(question)")
            #expect(response.answer.citations.contains { $0.pageNumber == 2 && $0.quote.hasSuffix("By Asha K. Varma") }, "\(question)")
            #expect(!response.answer.citations.contains { $0.quote.contains("authority") }, "\(question)")
        }
    }

    @Test func titleYearAndPublisher() async throws {
        let store = try await novelStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })

        let title = try await assistant.ask("What is the name of this book?", documentFilename: "novel.pdf")
        #expect(title.answer.answer == "The title page says \u{201C}THE RIVER SONG Book One of The Kalur Tales\u{201D}, by Asha K. Varma.")
        #expect(title.answer.citations.first?.pageNumber == 2)

        let year = try await assistant.ask("When was this book published?", documentFilename: "novel.pdf")
        #expect(year.answer.answer == "The year printed in this PDF is 2004.")

        let publisher = try await assistant.ask("Who is the publisher?", documentFilename: "novel.pdf")
        #expect(publisher.answer.answer == "The publisher is Lotus Books.")
    }

    @Test func aStoryQuestionWithWroteIsStillAStoryQuestion() async throws {
        let store = try await novelStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Who wrote the letter?", documentFilename: "novel.pdf")
        #expect(!response.answer.answer.hasPrefix("The author is"))
        #expect(response.answer.citations.first?.pageNumber == 5)
    }

    @Test func noTitlePageSaysSoInsteadOfGuessing() async throws {
        let store = try await novelStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Who is the author?", documentFilename: "story.pdf")
        #expect(response.answer == .doesNotSay)
        #expect(response.note?.contains("do not show the author's name") == true)
    }
}

struct FullNameTopicTests {
    @Test func whosAndFullNamesFollowTheFirstName() async throws {
        #expect(TextRules.topicTerms("Who\u{2019}s ned stark?") == ["ned", "stark"])
        #expect(TextRules.topicTerms("whos Ravi") == ["ravi"])

        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "family.pdf", pages: [
            page(1, "Ravi Kumar is a teacher in Kalur. Sita Kumar is his sister."),
            page(2, "Sita Kumar sold flowers at the market. She was cruel to the farmers."),
            page(3, "Ravi saved the school from the flood. He was brave."),
        ])
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let text = try await assistant.ask("Who's Ravi Kumar?", documentFilename: "family.pdf").answer.answer
        #expect(text.contains("Ravi Kumar is a teacher in Kalur (p. 1)"))
        // Page 3 says only "Ravi"; page 2 is about Sita Kumar, not Ravi.
        #expect(text.contains("Ravi saved the school from the flood (p. 3)"))
        #expect(!text.contains("flowers") && !text.contains("cruel"))
        #expect(!text.contains("Not medical advice"))
    }

    @Test func summaryKeepsOnlySentencesFromTheFacts() {
        let evidence = "Ravi is a teacher in Kalur. Ravi saved the school from the flood."
        let summary = TopicProfiler.supportedSentences("Ravi is a teacher in Kalur. He later became king of Rome. Ravi saved the school from the flood.", by: evidence)
        #expect(summary == "Ravi is a teacher in Kalur. Ravi saved the school from the flood.")
    }
}

struct ModelErrorTests {
    @Test func recognisesModelErrorsByCaseName() {
        let context = LanguageModelSession.GenerationError.Context(debugDescription: "blocked")
        let guardrail = LanguageModelSession.GenerationError.guardrailViolation(context)
        let tooLong = LanguageModelSession.GenerationError.exceededContextWindowSize(context)
        #expect(ModelErrors.isGuardrail(guardrail))
        #expect(!ModelErrors.isGuardrail(tooLong))
        #expect(ModelErrors.isContextTooLong(tooLong))
        #expect(ModelErrors.caseName(of: guardrail, isOneOf: ["guardrailViolation"]))
        #expect(!ModelErrors.caseName(of: guardrail, isOneOf: ["refusal"]))
    }

    @Test func ignoresOtherErrors() {
        let other = NSError(domain: "refusal", code: 1, userInfo: [NSLocalizedDescriptionKey: "guardrailViolation refusal"])
        #expect(!ModelErrors.isGuardrail(other))
        #expect(!ModelErrors.isContextTooLong(other))
    }
}

// MARK: - Questions about the whole story (hero, villain, start, end, moral)

/// A made-up fable with a title page and an "About the author" page.
private func fableStore(_ directory: URL) async throws -> LocalDocumentStore {
    let store = try await studyStore(directory)
    try await store.replaceDocument(filename: "fable.pdf", pages: [
        page(1, "THE GREEDY LANDLORD A Kalur Tale By Asha K. Varma"),
        page(2, "Ravi was a poor farmer in Kalur. Ravi lived with his mother near the river. Every morning Ravi worked in the rice fields."),
        page(3, "Vikram was the rich landlord of Kalur. Vikram was greedy and cruel. He took the farmers' rice and threatened to burn Ravi's house."),
        page(4, "Gopi was Ravi's funny friend. Gopi told jokes and made everyone laugh. Even Ravi laughed at Gopi's silly songs."),
        page(5, "One night Vikram burned the rice store. Ravi saved the village children from the fire. Ravi was brave and honest."),
        page(6, "At last the people of Kalur chose Ravi as their leader. Vikram lost his land and left the village. Moral: Honesty and courage win in the end."),
        page(7, "About the Author Asha K. Varma writes stories for children. She lives in Kalur with her family."),
    ])
    try await store.replaceDocument(filename: "kind.pdf", pages: [
        page(1, "Ravi lived by the river with his sister Meena. Ravi was a gardener. Meena was a teacher in the school."),
        page(2, "Ravi planted mango trees every spring. Meena helped Ravi water the trees. Ravi gave mangoes to the children."),
    ])
    return store
}

struct StoryQuestionTests {
    @Test func recognisesStoryQuestions() {
        #expect(TextRules.storyQuestionKinds("Who is the protagonist and antagonist?") == [.hero, .villain])
        #expect(TextRules.storyQuestionKinds("who is the villian") == [.villain])
        #expect(TextRules.storyQuestionKinds("Who is the hero of the story") == [.hero])
        #expect(TextRules.storyQuestionKinds("Who is the main character?") == [.hero])
        #expect(TextRules.storyQuestionKinds("Who is the comedian in this story?") == [.comic])
        #expect(TextRules.storyQuestionKinds("How does the story start?") == [.beginning])
        #expect(TextRules.storyQuestionKinds("What is the starting of the story") == [.beginning])
        #expect(TextRules.storyQuestionKinds("What is the ending of the story?") == [.ending])
        #expect(TextRules.storyQuestionKinds("What happens at the end?") == [.ending])
        #expect(TextRules.storyQuestionKinds("What is the moral of the story?") == [.moral])
        #expect(TextRules.storyQuestionKinds("What lesson do we learn from this story?") == [.moral])
        #expect(TextRules.storyQuestionKinds("What is the starting and ending of the story?") == [.beginning, .ending])
        for other in ["What time does the shop open?", "Who is Ravi?", "Who wrote this book?", "Summarize this PDF",
                      "How does chapter 3 end?", "What is lesson 2 about?", "Is there any link between Ravi and Meena?"] {
            #expect(TextRules.storyQuestionKinds(other).isEmpty, "\(other)")
        }
    }

    @Test func findsCharactersButNotPlaces() async throws {
        let store = try await fableStore(temporaryDirectory())
        let pages = StoryAnalyzer.storyPages(try await store.allPages(filename: "fable.pdf"))
        #expect(pages.map(\.pageNumber) == [2, 3, 4, 5, 6])
        let cast = StoryAnalyzer.characters(in: pages).map(\.name)
        #expect(cast.prefix(3) == ["Ravi", "Vikram", "Gopi"])
        #expect(!cast.contains("Kalur"))
    }

    @Test func heroAndVillainWithoutTheModel() async throws {
        let store = try await fableStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Who is the protagonist and antagonist?", documentFilename: "fable.pdf")
        let text = response.answer.answer
        print("Hero and villain:\n\(text)")
        #expect(response.engine == .extractive)
        #expect(text.contains("Hero (main character): Ravi"))
        #expect(text.contains("Villain (antagonist): Vikram"))
        #expect(response.answer.citations.contains { $0.quote == "Vikram was greedy and cruel." })
        #expect(response.note == StoryAnalyzer.workedOutNote)
    }

    @Test func funnyCharacter() async throws {
        let store = try await fableStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Who is the comedian in this story?", documentFilename: "fable.pdf")
        #expect(response.answer.answer.hasPrefix("Funny character (comedian): Gopi"))
        #expect(response.answer.citations.allSatisfy { $0.pageNumber == 4 })
    }

    @Test func startAndEndSkipTheTitleAndAuthorPages() async throws {
        let store = try await fableStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })

        let start = try await assistant.ask("How does the story start?", documentFilename: "fable.pdf")
        print("Start:\n\(start.answer.answer)")
        #expect(start.answer.answer.hasPrefix("How the story begins (pages 2–4):"))
        #expect(start.answer.citations.first?.quote == "Ravi was a poor farmer in Kalur.")

        let end = try await assistant.ask("What is the ending of the story?", documentFilename: "fable.pdf")
        print("End:\n\(end.answer.answer)")
        #expect(end.answer.answer.hasPrefix("How the story ends (pages 4–6):"))
        #expect(end.answer.citations.last?.pageNumber == 6)
        #expect(!end.answer.citations.contains { $0.pageNumber == 7 })
    }

    @Test func moralStatedOrShownByTheEnding() async throws {
        let store = try await fableStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })

        let stated = try await assistant.ask("What is the moral of the story?", documentFilename: "fable.pdf")
        #expect(stated.answer.answer == "Moral of the story: Honesty and courage win in the end.")
        #expect(stated.answer.citations.first?.pageNumber == 6)

        let shown = try await assistant.ask("What is the moral of the story?", documentFilename: "story.pdf")
        print("Moral without a stated one:\n\(shown.answer.answer)")
        #expect(shown.answer.answer.hasPrefix("The story does not state a moral in words."))
        #expect(shown.answer.citations.contains { $0.pageNumber == 5 })
    }

    @Test func noVillainIsInvented() async throws {
        let store = try await fableStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Who is the villain?", documentFilename: "kind.pdf")
        #expect(response.answer == .doesNotSay)
        #expect(response.note?.contains("can't name a villain") == true)
        #expect(response.note?.contains("The main character is Ravi.") == true)
    }

    @Test func modelPickMustBeACharacterInTheStory() async throws {
        let store = try await fableStore(temporaryDirectory())
        let invented = StubStudyModel(story: StoryDraft(
            name: "The Joker", answer: "The Joker is the villain.",
            evidence: [.init(source: 1, quote: "The Joker laughed at Gotham.")]
        ))
        var assistant = DocumentAssistant(store: store, topicEngine: invented, modelStatus: { .available })
        var response = try await assistant.ask("Who is the villain?", documentFilename: "fable.pdf")
        #expect(response.answer.answer.hasPrefix("Villain (antagonist): Vikram"))
        #expect(!response.answer.answer.contains("Joker"))
        #expect(response.engine == .extractive)

        let model = StubStudyModel(story: StoryDraft(
            name: "Vikram", answer: "Vikram is the villain because he is greedy and cruel and burned the rice store.",
            evidence: [.init(source: 1, quote: "Vikram was greedy and cruel.")]
        ))
        assistant = DocumentAssistant(store: store, topicEngine: model, modelStatus: { .available })
        response = try await assistant.ask("Who is the villain?", documentFilename: "fable.pdf")
        print("Villain with the model:\n\(response.answer.answer)")
        #expect(response.engine == .appleFoundationModel)
        #expect(response.answer.answer.contains("Vikram is the villain because he is greedy and cruel"))
        #expect(response.answer.citations.map(\.quote) == ["Vikram was greedy and cruel."])
    }

    @Test func plainTextStoryReplyIsRead() {
        let passages = [EvidencePassage(source: 1, match: PageMatch(pageID: 1, filename: "f.pdf", pageNumber: 3, excerpt: "", text: "Vikram was greedy and cruel."), prompt: "Vikram was greedy and cruel.")]
        let draft = FoundationModelTopicEngine.parseStoryText("Name: Vikram\nAnswer: Vikram is the villain.\nQuote 1: Vikram was greedy and cruel.", passages: passages)
        #expect(draft.name == "Vikram")
        #expect(draft.answer == "Vikram is the villain.")
        #expect(draft.evidence.first?.quote == "Vikram was greedy and cruel.")
        #expect(FoundationModelTopicEngine.parseStoryText("Name: None Answer: No one.", passages: passages).name == "")
    }
}

struct SpeechInputTests {
    @Test func spokenWordsFollowTypedWords() {
        #expect(SpeechInput.joined("", " who is the hero ") == "who is the hero")
        #expect(SpeechInput.joined("In chapter 2,", "who is the villain") == "In chapter 2, who is the villain")
        #expect(SpeechInput.joined("moral of the story", "") == "moral of the story")
    }
}

struct VoiceLevelTests {
    @Test func silenceIsZeroAndLoudIsNearOne() {
        let silence = [Float](repeating: 0, count: 512)
        let loud = (0..<512).map { Float(sin(Double($0) / 8)) }
        silence.withUnsafeBufferPointer { #expect(SpeechRecording.loudness(of: $0) == 0) }
        loud.withUnsafeBufferPointer { #expect(SpeechRecording.loudness(of: $0) > 0.9) }
    }

    @Test func levelRisesFastAndFallsSlowly() {
        let up = SpeechInput.smoothed(0, 1)
        let down = SpeechInput.smoothed(1, 0)
        #expect(up >= 0.7)
        #expect(down >= 0.7)
    }
}

struct TranscriptTests {
    /// The recogniser forgets the first sentence after a pause.
    @Test func keepsTheFirstSentenceWhenTheRecogniserStartsAgain() {
        var transcript = Transcript()
        _ = transcript.add("What's")
        _ = transcript.add("What's the time")
        _ = transcript.add("What's the time now?")
        _ = transcript.add("Is it")
        let text = transcript.add("Is it evening or morning?")
        #expect(text == "What's the time now? Is it evening or morning?")
    }

    @Test func keepsSentencesWhenThePauseIsReported() {
        var transcript = Transcript()
        _ = transcript.add("Who is the hero")
        _ = transcript.add("Who is the hero?", sentenceEnded: true)
        _ = transcript.add("Who")
        #expect(transcript.add("Who is the villain?") == "Who is the hero? Who is the villain?")
    }

    @Test func doesNotRepeatASentenceTheRecogniserSendsAgain() {
        var transcript = Transcript()
        _ = transcript.add("What's the time now?", sentenceEnded: true)
        #expect(transcript.add("What's the time now? Is it evening") == "What's the time now? Is it evening")
    }

    @Test func correctionsToTheSameSentenceReplaceIt() {
        var transcript = Transcript()
        _ = transcript.add("Who is the villain of the story or")
        #expect(transcript.add("Who is the villain of the story?") == "Who is the villain of the story?")
    }
}

struct AskFlowTests {
    @Test func theBoxIsClearedAndTheAnswerKeepsTheQuestion() async throws {
        let store = try await seededStore(temporaryDirectory())
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let document = try #require(try await store.listDocuments().first { $0.filename == "text.pdf" })
        let viewModel = DocumentDetailViewModel(document: document, assistant: assistant)

        viewModel.query = "What time does the shop open?"
        await viewModel.ask()
        #expect(viewModel.query.isEmpty)
        #expect(viewModel.response?.historyItem.question == "What time does the shop open?")
        #expect(viewModel.response?.answer.citations.isEmpty == false)
    }
}

struct FamilyQuestionTests {
    /// A made-up saga: story pages, then a character list at the back.
    private func sagaStore() async throws -> LocalDocumentStore {
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "saga.pdf", pages: [
            page(1, "Ravi rode home to Kalur in the rain. Ravi's closest friend, Bala, waited at the gate. Bala laughed at the wet horse. Jon Kumar sang by the fire."),
            page(2, "Lord Eddard Kumar dismounted and his ward Tarun Desai brought the sword. Ned Kumar watched the river. Bala and Ravi fished all day. Jon Kumar was tired. Ravi rode north with his men and fought the bandits at the river crossing."),
            page(3, "Ravi met Bala at the market. Divya counted the coins. Ned Kumar laughed. Jon Kumar slept. Ravi and Bala went home together. Eddard Kumar was old. Asha and Arjun played. Eddard Kumar slept. Tarun sharpened the blade."),
            page(4, "HOUSE VARMA The Varmas rule the hills of Kalur. RAVI VARMA, Lord of Kalur, \u{2014}his wife, LADY MEENA, of House Rao, \u{2014}their children: \u{2014}ARJUN, the heir to Kalur, \u{2014}DIVYA, the eldest daughter, \u{2014}his bastard son, KIRAN STONE, a boy of ten, \u{2014}his siblings: \u{2014}SITA, his younger sister, \u{2014}his wife, LALITHA, \u{2014}their son, GOPAL, \u{2014}MOHAN, his elder brother, \u{2014}his household: \u{2014}RAJU, the cook, \u{2014}his daughter, ASHA, Divya\u{2019}s closest friend, Principal houses sworn to Kalur are Rao and Desai."),
        ])
        return store
    }

    @Test func readsTheQuestionsPeopleAsk() {
        #expect(TextRules.relativeRequest("Who are the sons and daughters of Ned stark ?") == RelativeRequest(person: ["ned", "stark"], relations: [.children]))
        #expect(TextRules.relativeRequest("Who is Ned Stark's wife?") == RelativeRequest(person: ["ned", "stark"], relations: [.spouse]))
        #expect(TextRules.relativeRequest("Who are the close circle friends of Jon Snow?") == RelativeRequest(person: ["jon", "snow"], relations: [.friends]))
        #expect(TextRules.relativeRequest("Who are Ravi\u{2019}s cousins and lovers?") == RelativeRequest(person: ["ravi"], relations: [.cousins, .lovers]))
        #expect(TextRules.relativeRequest("Does Arya have any sisters?") == RelativeRequest(person: ["arya"], relations: [.siblings]))
        #expect(TextRules.relativeRequest("Who are the wards of Lord Eddard Stark?") == RelativeRequest(person: ["eddard", "stark"], relations: [.wards]))
        #expect(TextRules.relativeRequest("Are Ravi and Meena cousins?") == nil)
        #expect(TextRules.relativeRequest("Is Ravi Meena's cousin?") == nil)
        #expect(TextRules.relativeRequest("Who is Ravi?") == nil)
        #expect(TextRules.relativeRequest("What is the floor color?") == nil)
    }

    @Test func fixesANameSpeechSpelledTheEverydayWay() {
        let index = NameIndex(texts: ["Jon Kumar sang. Jon smiled. Jon slept. Joan waved."])
        #expect(index.correction(for: "john") == "jon")
        #expect(index.correction(for: "jon") == nil)
        #expect(index.correction(for: "river") == nil)
    }

    @Test func findsANicknameUsedForTheSamePerson() {
        let index = NameIndex(texts: ["Lord Eddard Kumar rode. Eddard Kumar slept. Eddard smiled. Ned Kumar laughed. Ned Kumar ate. Ned ran."])
        #expect(index.otherNames(first: "ned", surname: "kumar") == ["eddard"])
        #expect(NameIndex.sameFirstName("ned", "eddard"))
        #expect(!NameIndex.sameFirstName("ned", "ravi"))
    }

    @Test func listsChildrenFromTheCharacterList() async throws {
        let assistant = DocumentAssistant(store: try await sagaStore(), modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Who are the sons and daughters of Ravi Varma?", documentFilename: "saga.pdf")
        let text = response.answer.answer
        #expect(text.contains("Sons and daughters: Arjun, Divya (eldest daughter) and Kiran Stone (bastard son)"))
        #expect(response.answer.citations.contains { $0.quote == "his bastard son, KIRAN STONE, a boy of ten" && $0.pageNumber == 4 })
    }

    @Test func siblingsSkipTheirOwnFamilies() async throws {
        let assistant = DocumentAssistant(store: try await sagaStore(), modelStatus: { .unsupported("test") })
        let text = try await assistant.ask("Who are Ravi Varma's brothers and sisters?", documentFilename: "saga.pdf").answer.answer
        #expect(text.contains("Sita (younger sister)"))
        #expect(text.contains("Mohan (elder brother)"))
        #expect(!text.contains("Gopal") && !text.contains("Lalitha") && !text.contains("Raju"))
    }

    @Test func readsTheListBackwardsForParents() async throws {
        let assistant = DocumentAssistant(store: try await sagaStore(), modelStatus: { .unsupported("test") })
        let text = try await assistant.ask("Who is Divya's mother?", documentFilename: "saga.pdf").answer.answer
        #expect(text.contains("Father and mother: Ravi Varma and Lady Meena"))
        let bastard = try await assistant.ask("Who is Kiran Stone's father?", documentFilename: "saga.pdf").answer.answer
        #expect(bastard.contains("Ravi Varma") && !bastard.contains("Meena"))
    }

    @Test func readsStorySentencesAndNicknames() async throws {
        let assistant = DocumentAssistant(store: try await sagaStore(), modelStatus: { .unsupported("test") })
        let wards = try await assistant.ask("Who are the wards of Ned Kumar?", documentFilename: "saga.pdf")
        #expect(wards.answer.answer.contains("Wards: Tarun Desai"))
        #expect(wards.note?.contains("Eddard") == true)
        let friend = try await assistant.ask("Who is Ravi's closest friend?", documentFilename: "saga.pdf").answer.answer
        #expect(friend.contains("Friends: Bala"))
        let listFriend = try await assistant.ask("Who are Divya's friends?", documentFilename: "saga.pdf").answer.answer
        #expect(listFriend.contains("Asha"))
    }

    @Test func saysWhenTheBookNeverNamesThem() async throws {
        let assistant = DocumentAssistant(store: try await sagaStore(), modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Who are Arjun's cousins?", documentFilename: "saga.pdf")
        #expect(response.answer == .doesNotSay)
        #expect(response.note?.contains("never names their cousins") == true)
    }

    @Test func aWordThatIsNotANameIsAnsweredTheUsualWay() async throws {
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "eggs.pdf", pages: [page(1, "The dragons hatched at dawn. She was called the mother of dragons by the riders.")])
        let request = try #require(TextRules.relativeRequest("Who is the mother of dragons?"))
        #expect(try await RelativeFinder(store: store).find(request, documentFilename: "eggs.pdf") == nil)
    }

    @Test func misspeltNameStillFindsTheCharacter() async throws {
        let assistant = DocumentAssistant(store: try await sagaStore(), modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Who's John Kumar?", documentFilename: "saga.pdf")
        #expect(response.answer != .doesNotSay)
        #expect(response.note?.contains("\u{201C}Jon\u{201D}") == true)
        #expect(!response.answer.answer.contains("Not medical advice"))
    }

    @Test func greetingGetsAHelloNotAPassage() async throws {
        let assistant = DocumentAssistant(store: try await sagaStore(), modelStatus: { .unsupported("test") })
        let response = try await assistant.ask("Hi", documentFilename: "saga.pdf")
        #expect(response.answer.answer == DocumentAssistant.greetingReply)
        #expect(response.answer.citations.isEmpty)
        #expect(TextRules.isGreeting("Good morning"))
        #expect(!TextRules.isGreeting("Who is Ravi?"))
    }
}

struct CharacterCardTests {
    private func store(_ texts: [String]) async throws -> LocalDocumentStore {
        let store = try LocalDocumentStore(directory: temporaryDirectory())
        try await store.replaceDocument(filename: "book.pdf", pages: texts.enumerated().map { page($0.offset + 1, $0.element) })
        return store
    }

    @Test func whoIsGivesWhoFamilyCompanyAndMoments() async throws {
        let store = try await store([
            "Ravi rode home to Kalur in the rain. Ravi\u{2019}s closest friend, Bala, waited at the gate. Bala laughed at the wet horse.",
            "Bala and Ravi fished all day. Ravi rode north with his men and fought the bandits at the river crossing.",
            "Ravi met Bala at the market. Ravi and Bala went home together. Arjun slept. Divya sang.",
            "HOUSE VARMA The Varmas rule the hills. RAVI VARMA, Lord of Kalur, \u{2014}his wife, LADY MEENA, of House Rao, \u{2014}their children: \u{2014}ARJUN, the heir to Kalur, \u{2014}DIVYA, the eldest daughter, \u{2014}his household: \u{2014}RAJU, the cook, \u{2014}GOPAL, a guard, Principal houses sworn to Kalur are Rao.",
        ])
        let assistant = DocumentAssistant(store: store, modelStatus: { .unsupported("test") })
        let text = try await assistant.ask("Who is Ravi Varma?", documentFilename: "book.pdf").answer.answer
        #expect(text.hasPrefix("Ravi Varma (character)"))
        #expect(text.contains("Who\n• Lord of Kalur (p. 4)"))
        #expect(text.contains("• Wife or husband: Lady Meena"))
        #expect(text.contains("• Sons and daughters: Arjun and Divya (eldest daughter)"))
        #expect(text.contains("Often with\n• Bala"))
        #expect(text.contains("In the story\n• Ravi rode north with his men and fought the bandits at the river crossing. (p. 2)"))
        #expect(!text.contains("Raju"))
    }

    @Test func aBareFirstNameMeansThePersonUsuallyCalledThat() async throws {
        let store = try await store([
            "Jon Snow climbed the wall. Jon laughed. Jon ran to the gate. Jon slept by the fire.",
            "Jon Snow found a wolf pup. Jon named it Ghost. Jon fed it.",
            "Lord Jon Arryn was the Hand of the King. Jon Arryn died in the summer.",
            "Jon Arryn had served the king for years.",
        ])
        let pages = try await store.pagesForDocument(filename: "book.pdf")
        let index = NameIndex(pages: pages)
        let choice = try #require(CharacterProfiler.likelySurname(of: "jon", pages: pages, index: index, listed: [["jon", "arryn"]]))
        #expect(choice.surname == "snow")
        #expect(choice.others == ["arryn"])
        // Without a character list naming him, another surname may just be a byname.
        #expect(CharacterProfiler.likelySurname(of: "jon", pages: pages, index: index)?.others == [])
    }

    @Test func findsTheShortNameTheBookUsesMost() async throws {
        let store = try await store([
            "Daenerys sat up. Dany rode east. Dany smiled.",
            "Daenerys Targaryen woke. Dany ate. Dany slept.",
            "Daenerys watched the sea. Dany wept.",
            "Daniel the baker sold bread.",
        ])
        let pages = try await store.pagesForDocument(filename: "book.pdf")
        let index = NameIndex(pages: pages)
        #expect(CharacterProfiler.sameNameForms(of: "daenerys", pages: pages, index: index) == ["dany"])
        #expect(CharacterProfiler.sameNameForms(of: "daniel", pages: pages, index: index).isEmpty)
    }

    @Test func placesAndThingsStillGetTheTopicAnswer() async throws {
        let store = try await store(["Winterfell is cold. The walls of Winterfell are grey. Snow fell on Winterfell. They rode to Winterfell."])
        let profiler = CharacterProfiler(store: store, engine: nil)
        #expect(try await profiler.profile(terms: ["winterfell"], documentFilename: "book.pdf") == nil)
        #expect(try await profiler.profile(terms: ["walls"], documentFilename: "book.pdf") == nil)
    }
}
