import Foundation

// Dec 24 2026: decides whether a keypad press can be sent, in one place, for both
// the app's own keypad (sendDigits) and Apple's (CXPlayDTMFCallAction: the system
// call screen, the lock screen, CarPlay, a car or headset keypad).
//
// Twilio Voice iOS 6.13 TVOCall.h, sendDigits:
//  - on a call that is not Connected it "has no effect" and says nothing;
//  - while Reconnecting it is "undefined behavior";
//  - valid characters are 0-9, *, # and w (a 500 ms pause).
// Without this check such a press was reported as sent and simply vanished.
// Pure (no CallKit, no Twilio) so scripts/keypad-press-check.py can run it on a Mac.
enum KeypadPress {
    enum Refusal: String {
        case noCall = "no-call"
        case notConnected = "not-connected"
        case badDigits = "bad-digits"

        var message: String {
            switch self {
            case .noCall: return "No active call found"
            case .notConnected: return "The call is not connected"
            case .badDigits: return "digits can only be 0-9, *, # and pauses"
            }
        }
    }

    enum Decision: Equatable {
        case send(String)
        case refuse(Refusal)
    }

    /// The string Twilio accepts, or nil when any character cannot be sent.
    /// A comma is the iPhone's 2 second pause, so it becomes four "w".
    static func twilioDigits(_ raw: String) -> String? {
        var out = ""
        for character in raw {
            switch character {
            case "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "#": out.append(character)
            case "w", "W": out.append("w")
            case ",": out.append("wwww")
            default: return nil
            }
        }
        return out.isEmpty ? nil : out
    }

    static func decide(digits: String, hasCall: Bool, isConnected: Bool) -> Decision {
        guard hasCall else { return .refuse(.noCall) }
        guard isConnected else { return .refuse(.notConnected) }
        guard let clean = twilioDigits(digits) else { return .refuse(.badDigits) }
        return .send(clean)
    }
}
