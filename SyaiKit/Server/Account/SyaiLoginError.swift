//
//  SyaiLoginError.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

public enum SyaiLoginErrorCode: String, CaseIterable, Sendable {
    // Credential errors. The server uses a separate code per failure shape, but to the
    // user they all mean "wrong account or password", so they share one message.
    case invalidParams = "User_InvalidParams"
    case notExist = "User_NotExist"
    case blankParams = "User_BlankParams"
    case invalidPasswordLength = "User_InvalidPasswordLength"
    case invalidUsernameLength = "User_InvalidUsernameLength"
    case invalidApp = "User_Invalid_app"

    // Registered by phone number. SyaiKit has no SMS login, so this account can
    // never be reached from here — it needs its own message rather than the
    // "wrong password" one, which would send the user round in circles.
    case notExistByPhone = "User_NotExist_ByPhone"

    // Account errors
    case accountDeleted = "User_Deleted"
    case accountDisabled = "User_Disabled"

    // Retry cooldown
    case failedRetryTimes = "User_FAILED_RETRY_TIMES"
    case ipPhoneLimitExceeded = "User_IpPhoneLimitExceeded"

    // Device clock skew: the signed request timestamp is outside the server's window
    case timestampExpired = "User_TimestampExpired"

    /// True when the failure is just as likely to be the **wrong tenant** as a
    /// wrong password: the same email can exist on only one of the regional
    /// backends, and an unknown user is reported exactly like a bad password.
    public var suggestsRegionMismatch: Bool {
        switch self {
        case .invalidParams, .notExist:
            return true
        case .blankParams, .invalidPasswordLength, .invalidUsernameLength, .invalidApp,
             .notExistByPhone, .accountDeleted, .accountDisabled, .failedRetryTimes,
             .ipPhoneLimitExceeded, .timestampExpired:
            return false
        }
    }

    /// Shown after a failure that the selected region could explain.
    public static var regionMismatchHint: String {
        String(
            localized: "Make sure the selected region matches the Syai app you signed up with.",
            comment: "login error: hint that the region may be wrong"
        )
    }

    public var description: String {
        switch self {
        case .invalidParams, .notExist, .blankParams, .invalidPasswordLength, .invalidUsernameLength,
             .invalidApp:
            return String(
                localized: "incorrect username or password entered, please retry",
                comment: "login error: incorrect credentials"
            )
        case .notExistByPhone:
            return String(
                localized: "this account was registered with a phone number, which can't be used here; sign in with the email account from the Syai app you signed up with",
                comment: "login error: phone-number account"
            )
        case .timestampExpired:
            return String(
                localized: "check your device's date & time and retry",
                comment: "login error: request timestamp rejected by the server"
            )
        case .ipPhoneLimitExceeded:
            return String(
                localized: "too many attempts, please try again later",
                comment: "login error: too many attempts from this address"
            )
        case .accountDeleted:
            return String(localized: "your account has been deleted", comment: "login error: account deleted")
        case .accountDisabled:
            return String(localized: "your account has been disabled", comment: "login error: account disabled")
        case .failedRetryTimes:
            return String(
                localized: "too many attempts, please retry after 1 hour",
                comment: "login error: too many failed attempts"
            )
        }
    }
}

public extension SyaiEnvelopedClient {
    enum LoginError: Error, CustomStringConvertible {
        case noApiToken
        /// The response was HTTP 200 but response body was not correct.
        case malformedResponseBody(String)

        /// The server rejected the login with a business code
        case serverError(code: String, message: String?)

        /// The request never produced a business response and failed somewhere down the line
        case transportFailure(underlying: String)

        public var description: String {
            switch self {
            case .noApiToken:
                return String(
                    localized: "server returned no apiToken.",
                    comment: "login error: no api token"
                )
            case let .malformedResponseBody(m):
                return String(
                    localized: "server returned a malformed response body: \(m).",
                    comment: "login error: no malformed response body"
                )
            case let .serverError(code, message):
                guard let errorCode = SyaiLoginErrorCode(rawValue: code) else {
                    guard let message = message else {
                        // Server returned an error without a code or message.
                        return String(
                            localized: "please check your connection and try again.",
                            comment: "login error: generic failure"
                        )
                    }

                    // Use error message returned by server
                    return message
                }

                // Use our own localized error message. For the codes a wrong
                // region can produce, add the hint: it is always cheap, and a
                // region mismatch is the likeliest cause of a rejected login.
                guard errorCode.suggestsRegionMismatch else {
                    return errorCode.description
                }
                return errorCode.description + ". " + SyaiLoginErrorCode.regionMismatchHint
            case .transportFailure:
                return String(
                    localized: "please check your connection and try again.",
                    comment: "login error: connection failure"
                )
            }
        }
    }
}
