import XCTest
@testable import VishPrompt

/// Unwanted sessions 2: a tap-started session always ends in the preview card; nothing it heard
/// is typed into an app without Return.
final class TapSessionPreviewTests: XCTestCase {
    func testATapStartedSessionAlwaysPreviewsAndAKeyStartedOneFollowsTheDestination() {
        XCTAssertTrue(DictationController.needsPreview(destinationRequires: false, startedByTap: true, technical: false), "Safari, from a tap: the card")
        XCTAssertTrue(DictationController.needsPreview(destinationRequires: true, startedByTap: true, technical: false))
        XCTAssertTrue(DictationController.needsPreview(destinationRequires: true, startedByTap: false, technical: false), "Claude Code, from fn: the card, as before")
        XCTAssertFalse(DictationController.needsPreview(destinationRequires: false, startedByTap: false, technical: false), "Safari, from fn: inserted straight away, as before")
    }

    func testEveryPalmStartCountsAsATapStartAndNoKeyStartDoes() {
        for source in StartSource.allCases {
            XCTAssertEqual(DictationController.needsPreview(destinationRequires: false, startedByTap: source.isPalm, technical: false), source.isPalm, source.rawValue)
        }
    }

    func testTheDestinationsThatInsertStraightAwayAreTheOnesATapMustNotReachUnseen() {
        // These are the destinations Vish's unwanted sessions landed in without a card.
        XCTAssertFalse(Destination.document.requiresPreview)
        XCTAssertFalse(Destination.chat.requiresPreview)
        XCTAssertFalse(Destination.message.requiresPreview)
        XCTAssertTrue(Destination.claudeCode.requiresPreview)
    }

    func testAnUnansweredCardSaysItWasNotInsertedAndTheTextWasKept() {
        for isPaste in [false, true] {
            let message = HUDCopy.previewExpired(isPaste: isPaste)
            XCTAssertFalse(message.lowercased().contains("inserted into"), message)
            XCTAssertTrue(message.lowercased().contains("copied") || message.lowercased().contains("clipboard") || message.lowercased().contains("history") || isPaste, message)
        }
    }
}
