//
//  AIDocumentAssistantOfflineTests.swift
//  AIDocumentAssistantOfflineTests
//
//  Offline behavior of the on-device storage, search, OCR and answer grounding.
//  None of these tests uses the network.
//

import Foundation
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
        #expect(round1.answer.citations.map(\.pageNumber) == [2])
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
