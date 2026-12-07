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
        let store = try await seededStore(temporaryDirectory())
        let model = StubModel(reply: DraftAnswer(answer: "The floor is oak.", citations: [.init(source: 1, quote: "The floor is made of oak planks.")]))
        let assistant = DocumentAssistant(store: store, modelEngine: model, modelStatus: { .available })
        #expect(try await assistant.ask("What is the floor?", documentFilename: "scan.pdf").answer == .doesNotSay)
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

/// Generates real PDFs on the device and runs them through PDFKit and Vision.
struct PDFIndexingTests {
    private enum Kind { case text, scanned }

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
                case .scanned:
                    // A color raster image with no text layer, like a phone scan.
                    let image = UIGraphicsImageRenderer(size: bounds.size).image { _ in
                        UIColor(red: 1, green: 0.96, blue: 0.85, alpha: 1).setFill()
                        UIRectFill(CGRect(origin: .zero, size: bounds.size))
                        (text as NSString).draw(in: bounds.insetBy(dx: 40, dy: 60), withAttributes: [
                            .font: UIFont.boldSystemFont(ofSize: 30), .foregroundColor: UIColor(red: 0.1, green: 0.2, blue: 0.6, alpha: 1),
                        ])
                    }
                    image.draw(in: bounds)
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
