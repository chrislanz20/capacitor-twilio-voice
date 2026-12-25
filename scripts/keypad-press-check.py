"""Keypad press check (Dec 24 2026). Mac + Swift command-line tools only.

Part 1 runs KeypadPress.swift (every decision). Part 2 lifts the REAL
sendDigits, sendKeypadDigits and CXPlayDTMFCallAction handler out of the plugin
and runs them against stand-ins for Twilio, CallKit and Capacitor.
Usage: python3 -I scripts/keypad-press-check.py <scratch dir>
KEYPAD_FAULT=<name> breaks the source in memory; the check must then fail.
"""
from pathlib import Path
import os, subprocess, sys

root = Path(__file__).resolve().parents[1]
src = root / 'ios/Sources/CapacitorTwilioVoicePlugin'
plugin = (src / 'CapacitorTwilioVoicePlugin.swift').read_text()
policy = (src / 'KeypadPress.swift').read_text()
out = Path(sys.argv[1])

FAULTS = {
    'send-unconnected': ('policy', '        guard isConnected else { return .refuse(.notConnected) }\n', ''),
    'bad-digits-dropped': ('policy', 'default: return nil', 'default: continue'),
    'always-fulfil': ('plugin', '            action.fail()\n            emitCallKitEvent("keypad-not-sent"', '            action.fulfill()\n            emitCallKitEvent("keypad-not-sent"'),
    'wrong-call': ('plugin', 'let call = activeCalls[action.callUUID.uuidString]\n        let onHold', 'let call = getActiveCall()\n        let onHold'),
    'never-sent': ('plugin', '            target?.sendDigits(clean)\n', ''),
}
fault = os.environ.get('KEYPAD_FAULT')
if fault:
    where, a, b = FAULTS[fault]
    text = policy if where == 'policy' else plugin
    assert text.count(a) == 1, f'{fault}: anchor found {text.count(a)} times'
    if where == 'policy': policy = text.replace(a, b)
    else: plugin = text.replace(a, b)


def lift(signature):
    assert plugin.count(signature) == 1, signature
    start = plugin.index(signature)
    end = plugin.index('\n    }\n', start) + 7
    return plugin[start:end].replace('@objc ', '').replace('public ', '')


harness = '''
import Foundation
final class Call {
    enum State { case connecting, ringing, connected, reconnecting, disconnected }
    var state: State; var isOnHold = false; var sent: [String] = []
    init(_ s: State) { state = s }
    func sendDigits(_ d: String) { sent.append(d) }
}
final class CXProvider {}
final class CXPlayDTMFCallAction {
    let callUUID: UUID; let digits: String; var result = ""
    init(_ u: UUID, _ d: String) { callUUID = u; digits = d }
    func fulfill() { result += "fulfilled" }
    func fail() { result += "failed" }
}
final class CAPPluginCall {
    let data: [String: String]; var result = ""
    init(_ d: [String: String]) { data = d }
    func getString(_ k: String) -> String? { data[k] }
    func resolve(_ d: [String: Any]) { result += "resolved" }
    func reject(_ m: String, _ code: String? = nil) { result += "rejected:" + (code ?? m) }
}
final class Plugin {
    var activeCalls: [String: Call] = [:]
    var activeCall: Call?
    var events: [(String, [String: Any])] = []
    func getActiveCall() -> Call? { activeCall ?? (activeCalls.count == 1 ? activeCalls.first?.value : nil) }
    func emitCallKitEvent(_ kind: String, uuid: UUID?, extra: [String: Any] = [:]) { events.append((kind, extra)) }
''' + '\n'.join(lift(s) for s in (
    '    @objc func sendDigits(_ call: CAPPluginCall) {',
    '    private func sendKeypadDigits(',
    '    public func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {',
)) + '''
}
var failures = 0
func check(_ name: String, _ ok: Bool) { print(ok ? "ok   \\(name)" : "FAIL \\(name)"); if !ok { failures += 1 } }
func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }

check("plain digits", KeypadPress.twilioDigits("0123456789*#") == "0123456789*#")
check("2 s pause", KeypadPress.twilioDigits("1,2") == "1wwww2")
check("letter refused", KeypadPress.twilioDigits("1A") == nil)
check("empty refused", KeypadPress.twilioDigits("") == nil)

for (state, sends) in [(Call.State.connected, true), (.connecting, false), (.ringing, false), (.reconnecting, false), (.disconnected, false)] {
    let p = Plugin(), u = UUID(), c = Call(state); p.activeCalls[u.uuidString] = c; p.activeCall = c
    let a = CXPlayDTMFCallAction(u, "1"); p.provider(CXProvider(), perform: a)
    check("Apple keypad \\(state)", a.result == (sends ? "fulfilled" : "failed") && c.sent == (sends ? ["1"] : []) && p.events.count == 1 && p.events[0].0 == (sends ? "keypad-sent" : "keypad-not-sent"))
    check("no digit in the record \\(state)", !p.events[0].1.values.contains { "\\($0)" == "1" })
    let j = CAPPluginCall(["digits": "1", "callSid": u.uuidString]); c.sent = []; p.sendDigits(j); drain()
    check("app keypad \\(state)", j.result == (sends ? "resolved" : "rejected:not-connected") && c.sent == (sends ? ["1"] : []))
}
do {
    let p = Plugin(), u1 = UUID(), u2 = UUID(), one = Call(.connected), two = Call(.connected)
    p.activeCalls = [u1.uuidString: one, u2.uuidString: two]; p.activeCall = two
    p.provider(CXProvider(), perform: CXPlayDTMFCallAction(u1, "5"))
    check("two calls: Apple press goes to the call iOS named", one.sent == ["5"] && two.sent.isEmpty)
    p.sendDigits(CAPPluginCall(["digits": "6", "callSid": u1.uuidString])); drain()
    check("two calls: app press goes to the call it named", one.sent == ["5", "6"] && two.sent.isEmpty)
    let gone = CXPlayDTMFCallAction(UUID(), "7"); p.provider(CXProvider(), perform: gone)
    check("unknown call fails", gone.result == "failed" && one.sent.count == 2 && two.sent.isEmpty)
    let j = CAPPluginCall(["digits": "7", "callSid": "x"]); p.sendDigits(j); drain()
    check("app press on an unknown call is refused", j.result == "rejected:no-call")
}
print(failures == 0 ? "ALL PASS" : "\\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
'''
(out / 'main.swift').write_text(harness)
(out / 'KeypadPress.swift').write_text(policy)
subprocess.run(['swiftc', '-o', str(out / 'keypad-check'), str(out / 'main.swift'), str(out / 'KeypadPress.swift')], check=True)
sys.exit(subprocess.run([str(out / 'keypad-check')]).returncode)
