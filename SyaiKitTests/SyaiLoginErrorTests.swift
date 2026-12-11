//
//  SyaiLoginErrorTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

@testable import SyaiKit
import XCTest

/// Login business-code mapping: known codes, their messages, and which carry the region
/// hint. An account on another tenant returns the same codes as a bad password.
final class SyaiLoginErrorTests: XCTestCase {
    /// Every server code that means "that account/password pair is wrong" and so
    /// shares one message, whatever the server's reason for saying it.
    private let credentialCodes: [SyaiLoginErrorCode] = [
        .invalidParams,
        .notExist,
        .blankParams,
        .invalidPasswordLength,
        .invalidUsernameLength,
        .invalidApp
    ]

    /// The exact message the official app shows for a credential failure.
    private let credentialText = "incorrect username or password entered, please retry"

    // MARK: - Server codes

    /// The raw values are the wire contract; a typo here silently disables the
    /// mapping and falls back to the server's own (English, unlocalized) `msg`.
    func testRawValuesMatchServerCodes() {
        XCTAssertEqual(SyaiLoginErrorCode.invalidParams.rawValue, "User_InvalidParams")
        XCTAssertEqual(SyaiLoginErrorCode.notExist.rawValue, "User_NotExist")
        XCTAssertEqual(SyaiLoginErrorCode.blankParams.rawValue, "User_BlankParams")
        XCTAssertEqual(SyaiLoginErrorCode.invalidPasswordLength.rawValue, "User_InvalidPasswordLength")
        XCTAssertEqual(SyaiLoginErrorCode.invalidUsernameLength.rawValue, "User_InvalidUsernameLength")
        XCTAssertEqual(SyaiLoginErrorCode.invalidApp.rawValue, "User_Invalid_app")
        XCTAssertEqual(SyaiLoginErrorCode.notExistByPhone.rawValue, "User_NotExist_ByPhone")
        XCTAssertEqual(SyaiLoginErrorCode.accountDeleted.rawValue, "User_Deleted")
        XCTAssertEqual(SyaiLoginErrorCode.accountDisabled.rawValue, "User_Disabled")
        XCTAssertEqual(SyaiLoginErrorCode.failedRetryTimes.rawValue, "User_FAILED_RETRY_TIMES")
        XCTAssertEqual(SyaiLoginErrorCode.ipPhoneLimitExceeded.rawValue, "User_IpPhoneLimitExceeded")
        XCTAssertEqual(SyaiLoginErrorCode.timestampExpired.rawValue, "User_TimestampExpired")
    }

    func testEveryCodeRoundTripsThroughItsRawValue() {
        for code in SyaiLoginErrorCode.allCases {
            XCTAssertEqual(SyaiLoginErrorCode(rawValue: code.rawValue), code, "\(code)")
        }
    }

    // MARK: - Messages

    /// The six credential codes are indistinguishable to the user, which is also
    /// what keeps them from enumerating which emails have accounts.
    func testCredentialCodesShareTheIncorrectCredentialsText() {
        for code in credentialCodes {
            XCTAssertEqual(code.description, credentialText, "\(code)")
        }
    }

    /// No case may fall through to an empty message — that would surface as a
    /// blank error box.
    func testEveryCodeHasANonEmptyMessage() {
        for code in SyaiLoginErrorCode.allCases {
            XCTAssertFalse(code.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(code)")
        }
    }

    /// A phone-registered account cannot log in through SyaiKit at all (no SMS
    /// login), so telling that user "incorrect username or password" would loop
    /// them forever. It gets its own message, mentioning the email account.
    func testPhoneAccountHasItsOwnMessage() {
        let text = SyaiLoginErrorCode.notExistByPhone.description
        XCTAssertNotEqual(text, credentialText)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("phone"), text)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("email"), text)
        // And no other code borrows it.
        for code in SyaiLoginErrorCode.allCases where code != .notExistByPhone {
            XCTAssertNotEqual(code.description, text, "\(code)")
        }
    }

    /// A rejected request timestamp is a clock-skew problem, not a credential one.
    func testTimestampExpiredPointsAtTheDeviceClock() {
        let text = SyaiLoginErrorCode.timestampExpired.description
        XCTAssertNotEqual(text, credentialText)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("date"), text)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("time"), text)
    }

    func testIpPhoneLimitExceededAsksToTryLater() {
        let text = SyaiLoginErrorCode.ipPhoneLimitExceeded.description
        XCTAssertNotEqual(text, credentialText)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("too many attempts"), text)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("later"), text)
    }

    func testExistingMessagesAreUnchanged() {
        XCTAssertEqual(SyaiLoginErrorCode.accountDeleted.description, "your account has been deleted")
        XCTAssertEqual(SyaiLoginErrorCode.accountDisabled.description, "your account has been disabled")
        XCTAssertEqual(
            SyaiLoginErrorCode.failedRetryTimes.description,
            "too many attempts, please retry after 1 hour"
        )
    }

    // MARK: - Region hint

    /// Only the two codes a wrong tenant can produce suggest a region mismatch.
    /// An unknown user is the important one: it is exactly what a Russian account
    /// looks like on the global backend.
    func testSuggestsRegionMismatchOnlyForTheTwoAmbiguousCodes() {
        XCTAssertEqual(
            Set(SyaiLoginErrorCode.allCases.filter(\.suggestsRegionMismatch)),
            [.invalidParams, .notExist]
        )
    }

    func testRegionMismatchHintIsNotBare() {
        let hint = SyaiLoginErrorCode.regionMismatchHint
        XCTAssertFalse(hint.isEmpty)
        XCTAssertTrue(hint.hasSuffix("."), hint)
        XCTAssertTrue(hint.localizedCaseInsensitiveContains("region"), hint)
    }

    /// A credential failure reaches the login screen through
    /// `LoginError.description`, so that is where the hint has to be: the view
    /// model shows the description verbatim.
    func testAmbiguousServerErrorsAppendTheRegionHint() {
        for code in [SyaiLoginErrorCode.invalidParams, .notExist] {
            let error = SyaiEnvelopedClient.LoginError.serverError(code: code.rawValue, message: nil)
            XCTAssertEqual(
                error.description,
                code.description + ". " + SyaiLoginErrorCode.regionMismatchHint,
                "\(code)"
            )
            XCTAssertTrue(error.description.hasPrefix(credentialText), "\(code)")
            XCTAssertTrue(error.description.hasSuffix(SyaiLoginErrorCode.regionMismatchHint), "\(code)")
        }
    }

    /// The hint is for the region hypothesis only: a deleted account or a phone
    /// account is a different problem and must not be muddied by it.
    func testUnambiguousServerErrorsDoNotAppendTheRegionHint() {
        let codes = SyaiLoginErrorCode.allCases.filter { !$0.suggestsRegionMismatch }
        XCTAssertFalse(codes.isEmpty)
        for code in codes {
            let error = SyaiEnvelopedClient.LoginError.serverError(code: code.rawValue, message: nil)
            XCTAssertEqual(error.description, code.description, "\(code)")
            XCTAssertFalse(error.description.contains(SyaiLoginErrorCode.regionMismatchHint), "\(code)")
        }
    }

    /// An unmapped code still prefers the server's own message over anything we
    /// would invent, and never gets the hint (we do not know what it means).
    func testUnmappedServerErrorKeepsTheServerMessageWithoutHint() {
        let error = SyaiEnvelopedClient.LoginError.serverError(
            code: "User_SomethingNew",
            message: "Some new failure the app doesn't map."
        )
        XCTAssertEqual(error.description, "Some new failure the app doesn't map.")
        XCTAssertFalse(error.description.contains(SyaiLoginErrorCode.regionMismatchHint))
    }

    func testUnmappedServerErrorWithoutMessageIsGeneric() {
        let error = SyaiEnvelopedClient.LoginError.serverError(code: "User_SomethingNew", message: nil)
        XCTAssertEqual(error.description, "please check your connection and try again.")
    }
}
