"""Silent-call self-heal check (Nov 24 2026). Runs on a Mac with only the Swift
command-line tools: no Xcode, no iOS SDK, no phone, no network.

Part 1 runs SilentCallHealPolicy.swift (every decision) against cases.
Part 2 lifts the REAL plugin methods out of CapacitorTwilioVoicePlugin.swift,
compiles them against invented stand-ins for iOS (CallKit, AVAudioSession,
Twilio Call, a virtual clock and a manual dispatch queue) and drives whole
calls through them: healthy, never activated, healed by step 1, muted,
staffer holds during our hold, ended mid-repair, refusals.

SILENT_HEAL_FAULT=<name> applies one careless-author mutation to the source in
memory; the check must then FAIL. SILENT_HEAL_OUTPUT=<dir> is where the
generated Swift goes (default: work/silent-heal-check, git-ignored? no: pass a
scratch dir). Exit code is swift's.
"""
from pathlib import Path
import os, subprocess, sys

root = Path(__file__).resolve().parents[1]
src_dir = root / 'ios/Sources/CapacitorTwilioVoicePlugin'
plugin = (src_dir / 'CapacitorTwilioVoicePlugin.swift').read_text()
policy = (src_dir / 'SilentCallHealPolicy.swift').read_text()
recovery = (src_dir / 'AudioRecoveryState.swift').read_text()

FAULTS = {
    # policy
    'max-tries': ('policy', 'if s.tries >= maxTries { return .reportNoSound }', 'if s.tries > maxTries { return .reportNoSound }'),
    'mute-ignored': ('policy', '        if c.muted { return .none("muted") }\n', ''),
    'hold-ignored': ('policy', '        if c.held { return .none("on-hold") }\n', ''),
    'no-confirm': ('policy', 'let confirmed = s.tries > 0 || c.audioOff || (s.prevDead && stalled)', 'let confirmed = true'),
    'window': ('policy', 'callLive && !reported && sinceConnect < healWindow', 'callLive && !reported'),
    'stop-on-quiet': ('policy', 'callLive && !reported && sinceConnect < healWindow', 'callLive && !reported && sinceConnect < 3'),
    'grace': ('policy', 'callLive && !alreadyNudged && !sessionActive && sinceConnect >= activationGrace', 'callLive && !alreadyNudged && sinceConnect >= activationGrace'),
    'lift-user-hold': ('policy', 'callLive && heldNow && !userHoldSinceHeal', 'callLive && heldNow'),
    'in-flight': ('policy', '        if s.inFlight { return .none("try-in-flight") }\n', ''),
    'warning-window': ('policy', 'sinceConnect < healWindow && !newWarnings.isEmpty', '!newWarnings.isEmpty'),
    # plugin
    'heal-hold-told-app': ('plugin', '                emitCallKitEvent(action.isOnHold ? "hold" : "unhold", uuid: uuid,\n                                 extra: ["onHold": action.isOnHold, "byApp": true, "byHeal": true])\n                return',
                           '                emitCallKitEvent(action.isOnHold ? "hold" : "unhold", uuid: uuid,\n                                 extra: ["onHold": action.isOnHold, "byApp": true, "byHeal": true])\n                notifyListeners("callHoldChanged", data: ["callSid": uuid.uuidString, "onHold": action.isOnHold, "byApp": true])\n                return'),
    'user-hold-not-noted': ('plugin', '            if phase != nil, action.isOnHold { userHoldSinceHeal.insert(uuid) }', '            _ = phase'),
    'speaker-dropped': ('plugin', '!self.userHeld(call, uuid) else { return }\n            self.audioDevice.isEnabled = true\n            self.toggleAudioRoute(toSpeaker: speaker)', '!self.userHeld(call, uuid) else { return }\n            self.audioDevice.isEnabled = true\n            self.toggleAudioRoute(toSpeaker: false)'),
    'no-nudge-log': ('plugin', '        toggleAudioDevice(token: token, uuid: uuid)\n        data.merge(audioFacts(for: uuid)) { old, _ in old }\n        notifyListeners("audioWatchdog", data: data)',
                     '        toggleAudioDevice(token: token, uuid: uuid)'),
    'warning-ignored': ('plugin', 'takeAudioReading(token: token, uuid: uuid, round: -1, trigger: "sdk-warning", completion: nil)', '_ = token'),
    'try-not-counted': ('plugin', '        st.tries += 1\n        st.inFlight = true', '        st.inFlight = true'),
    'report-not-latched': ('plugin', '                    self.healState[uuid]?.reported = true\n', ''),
    'unhold-refusal-no-report': ('plugin', '                self.healState[uuid]?.reported = true\n                var data: [String: Any] = ["callSid": uuid.uuidString, "action": "no-sound-reported",', '                var data: [String: Any] = ["callSid": uuid.uuidString, "action": "unused",'),
    'sound-back-not-logged': ('plugin', '                        self.soundAfterNudgeLogged.insert(uuid)\n                        log = true', '                        self.soundAfterNudgeLogged.insert(uuid)'),
    'unhold-refusal-silent': ('plugin', '                self.notifyListeners("callHoldChanged", data: ["callSid": uuid.uuidString, "onHold": true, "byApp": false])\n', ''),
}
fault = os.environ.get('SILENT_HEAL_FAULT', '')
if fault:
    where, old, new = FAULTS[fault]
    target = policy if where == 'policy' else plugin
    assert target.count(old) == 1, f'fault {fault}: anchor not found exactly once'
    target = target.replace(old, new)
    if where == 'policy': policy = target
    else: plugin = target

def extract(marker):
    start = plugin.index(marker)
    i = plugin.index('{', start); j = i + 1; depth = 1
    while depth:
        if plugin[j] == '{': depth += 1
        elif plugin[j] == '}': depth -= 1
        j += 1
    body = plugin[start:j].replace('public func', 'func').replace('private func', 'func')
    return body.replace('Date()', 'VClock.now()')

MARKERS = ['    func currentTwilioSid(', '    func startAudioWatchdog(', '    func clearAudioWatchdog(',
           '    private func sinceConnect(', '    private func scheduleAudioWatchdogCheck(',
           '    private func liveWatchdogCall(', '    private func userHeld(', '    private func runAudioWatchdogCheck(',
           '    private func checkActivation(', '    private func reassertSessionCategory(',
           '    private func toggleAudioDevice(', '    private func takeAudioReading(', '    private func runHealStep(',
           '    private func healHoldThenUnhold(', '    private func liftHealHold(', '    private func emitHealHoldResult(',
           '    private func restartCallAudio(',
           '    public func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction)',
           '    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession)',
           '    public func callDidReceiveQualityWarnings(']
methods = '\n'.join(extract(m) for m in MARKERS)

stubs = r'''
// ---------- invented stand-ins for iOS (no real OS, call or network) ----------
enum VClock { static var t: Double = 0; static func now() -> Date { Date(timeIntervalSince1970: t) } }
struct QueueTime { let at: Double; static func now() -> QueueTime { QueueTime(at: VClock.t) }
  static func + (a: QueueTime, b: Double) -> QueueTime { QueueTime(at: a.at + b) } }
final class ManualQueue {
  static let main = ManualQueue(); var tasks: [(Double, Int, () -> Void)] = []; var seq = 0
  func async(execute: @escaping () -> Void) { seq += 1; tasks.append((VClock.t, seq, execute)) }
  func asyncAfter(deadline: QueueTime, execute: @escaping () -> Void) { seq += 1; tasks.append((deadline.at, seq, execute)) }
  func run(until end: Double) {
    while true {
      tasks.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
      guard let first = tasks.first, first.0 <= end else { break }
      tasks.removeFirst(); VClock.t = max(VClock.t, first.0); first.2()
    }
    VClock.t = max(VClock.t, end)
  }
}
typealias DispatchQueue = ManualQueue
func NSLog(_ s: String) {}
final class AVAudioSession {
  enum Category { case playAndRecord, other }; enum Mode { case voiceChat, other }
  struct Options: OptionSet { let rawValue: Int; static let allowBluetooth = Options(rawValue: 1); static let allowBluetoothA2DP = Options(rawValue: 2); static let allowAirPlay = Options(rawValue: 4) }
  static var shared = AVAudioSession(); static func sharedInstance() -> AVAudioSession { shared }
  var category: Category = .playAndRecord; var mode: Mode = .voiceChat
  var refuseActive: NSError?; var categorySets = 0; var activations = 0
  func setCategory(_ c: Category, mode: Mode, options: Options) throws { categorySets += 1; category = c; self.mode = mode }
  func setActive(_ a: Bool) throws { activations += 1; if let e = refuseActive { throw e } }
}
final class AudioDevice { var writes: [Bool] = []; var isEnabled = false { didSet { writes.append(isEnabled) } } }
struct LocalStats { var audioLevel: UInt; var packetsSent: UInt }
struct RemoteStats { var audioLevel: UInt; var packetsReceived: UInt }
struct StatsReport { var localAudioTrackStats: [LocalStats]; var remoteAudioTrackStats: [RemoteStats] }
final class Call {
  enum State { case connected, disconnected }
  struct QualityWarning { let rawValue: UInt; init?(rawValue: UInt) { self.rawValue = rawValue } }
  var uuid: UUID? = UUID(); var sid = "CA00000000000000000000000000000001"; var state: State = .connected
  var isOnHold = false; var isMuted = false
  var mic: UInt = 0; var spk: UInt = 0; var sent: UInt = 10; var statsCalls = 0; var noStats = false
  func getStats(_ done: @escaping ([StatsReport]) -> Void) {
    statsCalls += 1
    let r = noStats ? [] : [StatsReport(localAudioTrackStats: [LocalStats(audioLevel: mic, packetsSent: sent)], remoteAudioTrackStats: [RemoteStats(audioLevel: spk, packetsReceived: 50)])]
    ManualQueue.main.asyncAfter(deadline: .now() + 0.05) { done(r) }
  }
}
class CXProvider {}
class CXAction {}
final class CXSetHeldCallAction: CXAction { let callUUID: UUID; let isOnHold: Bool; var fulfilled = false; var failed = false
  init(call: UUID, onHold: Bool) { callUUID = call; isOnHold = onHold }; func fulfill() { fulfilled = true }; func fail() { failed = true } }
final class CXTransaction { let action: CXAction; init(action: CXAction) { self.action = action } }
final class CXCallController {
  weak var plugin: CapacitorTwilioVoicePlugin?; var requests: [(Bool, UUID)] = []; var refuseHold: NSError?; var refuseUnhold: NSError?
  func request(_ t: CXTransaction, completion: @escaping (Error?) -> Void) {
    guard let a = t.action as? CXSetHeldCallAction else { completion(nil); return }
    requests.append((a.isOnHold, a.callUUID))
    let refusal = a.isOnHold ? refuseHold : refuseUnhold
    ManualQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
      if refusal == nil { self?.plugin?.provider(CXProvider(), perform: a) }
      completion(refusal)
    }
  }
}
final class CapacitorTwilioVoicePlugin {
  static let stuckHoldWindow: TimeInterval = 1.5
  enum HealHoldPhase { case holding, held, unholding }
  var watchdogTokens: [UUID: Int] = [:]; var callConnectedAt: [UUID: Date] = [:]
  var healState: [UUID: SilentCallHealPolicy.State] = [:]; var activationNudged = Set<UUID>(); var readingInFlight = Set<UUID>(); var soundAfterNudgeLogged = Set<UUID>()
  var healHoldPhase: [UUID: HealHoldPhase] = [:]; var userHoldSinceHeal = Set<UUID>()
  var callKitHoldAt: [UUID: Date] = [:]; var answerRequestedAt: [UUID: Date] = [:]; var lastAudioActivateAt: Date?
  var heldByCallKit = false; var appHoldRequested = false; var activeCall: Call?; var activeCalls: [String: Call] = [:]
  var audioSessionActive = false; var audioLifecycleGeneration = 0; let audioDevice = AudioDevice(); var lastSpeakerChoice = false
  var routes: [Bool] = []; var events: [(String, [String: Any])] = []; var stuckReleases = 0
  let callKitCallController = CXCallController()
  init() { callKitCallController.plugin = self }
  func toggleAudioRoute(toSpeaker: Bool) { lastSpeakerChoice = toSpeaker; routes.append(toSpeaker) }
  func notifyListeners(_ name: String, data: [String: Any]?) { events.append((name, data ?? [:])) }
  func emitCallKitEvent(_ kind: String, uuid: UUID?, extra: [String: Any] = [:]) { var d = extra; d["kind"] = kind; events.append(("audioCallKitEvent", d)) }
  func audioFacts(for uuid: UUID?) -> [String: Any] { [:] }
  func audioRecoveryCounts(for uuid: UUID) -> [String: Any] { [:] }
  func callTimings(for uuid: UUID?) -> [String: Any] { [:] }
  func currentCallUUID() -> UUID? { activeCall?.uuid }
  func releaseStuckCallKitHold(callUUID: UUID, round: Int) { stuckReleases += 1 }
  func warningString(_ w: Call.QualityWarning) -> String { w.rawValue == 4 ? "constant-audio-input-level" : "unknown-warning-\(w.rawValue)" }
'''

tests = r'''
}

// ---------------------------- Part 1: the policy ----------------------------
typealias P = SilentCallHealPolicy
var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } }
let dead = P.Reading(micLevel: 0, speakerLevel: 0, packetsIn: 40, packetsSent: 10)
let sound = P.Reading(micLevel: 3000, speakerLevel: 0, packetsIn: 40, packetsSent: 11)
let noStats = P.Reading(micLevel: -1, speakerLevel: -1, packetsIn: 0, packetsSent: 0)
func ctx(_ t: Double = 5, muted: Bool = false, held: Bool = false, off: Bool = false, live: Bool = true) -> P.Context {
  P.Context(sinceConnect: t, callLive: live, muted: muted, held: held, audioOff: off) }
check(P.step(forTry: 0) == .deviceToggle && P.step(forTry: 1) == .sessionActivate && P.step(forTry: 2) == .holdUnhold, "ladder order")
check(P.step(forTry: 3) == nil && P.step(forTry: -1) == nil, "no fourth step")
check(P.decide(dead, ctx(off: true), P.State()) == .attempt(.deviceToggle), "audio off + dead -> step 1")
check(P.decide(dead, ctx(), P.State()) == .none("watching"), "one quiet reading is not proof")
var s2 = P.State(); s2.prevDead = true; s2.lastPacketsSent = 10
check(P.decide(dead, ctx(), s2) == .attempt(.deviceToggle), "second dead reading, mic stalled -> step 1")
s2.lastPacketsSent = 9
check(P.decide(dead, ctx(), s2) == .none("watching"), "mic still sending -> keep watching")
for (t, step) in [(1, P.Step.sessionActivate), (2, .holdUnhold)] { var s = P.State(); s.tries = t
  check(P.decide(dead, ctx(), s) == .attempt(step), "after try \(t) one dead reading goes on") }
var s3 = P.State(); s3.tries = 3
check(P.decide(dead, ctx(), s3) == .reportNoSound, "3 tries then report")
check(P.decide(sound, ctx(), s3) == .none("sound-ok"), "healed after 3 tries -> no report")
check(P.decide(dead, ctx(muted: true, off: true), P.State()) == .none("muted"), "muted never repaired")
check(P.decide(dead, ctx(held: true, off: true), P.State()) == .none("on-hold"), "staffer hold never repaired")
check(P.decide(dead, ctx(off: true, live: false), P.State()) == .none("call-gone"), "ended call")
var s4 = P.State(); s4.inFlight = true
check(P.decide(dead, ctx(off: true), s4) == .none("try-in-flight"), "one try at a time")
var s5 = P.State(); s5.reported = true
check(P.decide(dead, ctx(off: true), s5) == .none("already-reported"), "reported once")
check(P.decide(dead, ctx(61, off: true), P.State()) == .none("window-closed"), "no first try after 60 s")
var s6 = P.State(); s6.tries = 1
check(P.decide(dead, ctx(61), s6) == .reportNoSound, "window closes mid-ladder -> report")
check(P.decide(dead, ctx(60, off: true), P.State()) == .attempt(.deviceToggle), "60 s exactly is inside")
check(P.decide(noStats, ctx(off: true), P.State()) == .none("waiting-for-stats"), "no stats yet")
check(P.decide(nil, ctx(off: true), P.State()) == .none("no-reading"), "no reading")
check(P.isDead(P.Reading(micLevel: 0, speakerLevel: 0, packetsIn: 0, packetsSent: 0), muted: false, held: false) == false, "no packets is not dead")
check(P.needsActivationNudge(sinceConnect: 1.0, sessionActive: false, alreadyNudged: false, callLive: true), "nudge at 1 s")
check(!P.needsActivationNudge(sinceConnect: 0.9, sessionActive: false, alreadyNudged: false, callLive: true), "not before 1 s")
check(!P.needsActivationNudge(sinceConnect: 1.0, sessionActive: true, alreadyNudged: false, callLive: true), "activated -> no nudge")
check(!P.needsActivationNudge(sinceConnect: 1.0, sessionActive: false, alreadyNudged: true, callLive: true), "nudge once")
check(P.keepReading(sinceConnect: 59.9, callLive: true, reported: false) && !P.keepReading(sinceConnect: 60, callLive: true, reported: false), "read for 60 s")
check(P.keepReading(sinceConnect: 4, callLive: true, reported: false), "a quiet reading does not stop reading")
check(!P.keepReading(sinceConnect: 4, callLive: true, reported: true) && !P.keepReading(sinceConnect: 4, callLive: false, reported: false), "stop when reported or ended")
check(P.warningTriggersReading(newWarnings: ["unknown-warning-5"], sinceConnect: 8) && !P.warningTriggersReading(newWarnings: [], sinceConnect: 8) && !P.warningTriggersReading(newWarnings: ["constant-audio-input-level"], sinceConnect: 61), "warning -> reading, first minute only")
check(P.mayLiftHealHold(heldNow: true, userHoldSinceHeal: false, callLive: true) && !P.mayLiftHealHold(heldNow: true, userHoldSinceHeal: true, callLive: true) && !P.mayLiftHealHold(heldNow: false, userHoldSinceHeal: false, callLive: true), "lift only our own hold")
var o = P.observe(dead, ctx(), P.State()); check(o.prevDead && o.lastPacketsSent == 10, "observe records dead + sent")
o = P.observe(dead, ctx(muted: true), P.State()); check(!o.prevDead, "muted reading is not dead")

// ------------------------- Part 2: the real methods -------------------------
func newCall(_ p: CapacitorTwilioVoicePlugin) -> Call {
  VClock.t = 0; ManualQueue.main.tasks = []; AVAudioSession.shared = AVAudioSession()
  let c = Call(); p.activeCalls[c.uuid!.uuidString] = c; p.activeCall = c; p.startAudioWatchdog(for: c); return c }
func actions(_ p: CapacitorTwilioVoicePlugin) -> [String] { p.events.filter { $0.0 == "audioWatchdog" }.map { ($0.1["action"] as? String) ?? "?" } }
func steps(_ p: CapacitorTwilioVoicePlugin) -> [String] { p.events.filter { $0.0 == "audioWatchdog" && ($0.1["action"] as? String) == "heal-step" && $0.1["try"] != nil }.map { ($0.1["step"] as? String) ?? "?" } }
func holdEvents(_ p: CapacitorTwilioVoicePlugin) -> Int { p.events.filter { $0.0 == "callHoldChanged" }.count }

// A. Healthy call: CallKit activates at 0.4 s, sound flows. Nothing is repaired.
do { let p = CapacitorTwilioVoicePlugin(); let c = newCall(p); c.mic = 2000; c.spk = 1500
  ManualQueue.main.asyncAfter(deadline: .now() + 0.4) { p.provider(CXProvider(), didActivate: AVAudioSession.shared) }
  ManualQueue.main.run(until: 120)
  check(!actions(p).contains("activation-nudge"), "A: no nudge when CallKit activated")
  check(steps(p).isEmpty && !actions(p).contains("no-sound-reported"), "A: healthy call never repaired")
  check(actions(p) == ["audio-observed"], "A: one baseline log only, got \(actions(p))")
  check(c.statsCalls >= 28 && c.statsCalls <= 31, "A: reads every 2 s for 60 s then stops (\(c.statsCalls))") }

// B. The Nov 24 call: no activation ever, silent both ways for the whole call.
do { let p = CapacitorTwilioVoicePlugin(); let c = newCall(p); p.lastSpeakerChoice = true
  ManualQueue.main.run(until: 120)
  let a = actions(p)
  check(a.first == "activation-nudge", "B: nudge logged first, got \(a)")
  check(AVAudioSession.shared.categorySets >= 1, "B: category re-asserted")
  check(steps(p) == ["device-toggle", "session-activate", "hold-unhold"], "B: three tries in order, got \(steps(p))")
  check(a.filter { $0 == "no-sound-reported" }.count == 1, "B: no sound reported exactly once")
  let report = p.events.first { ($0.1["action"] as? String) == "no-sound-reported" }
  check(report?.1["twilioSid"] as? String == c.sid, "B: report carries the CA sid")
  check(!c.isMuted && !c.isOnHold && c.state == .connected, "B: never muted, held or ended the call")
  check(p.routes.allSatisfy { $0 == true } && !p.routes.isEmpty, "B: speaker choice kept (\(p.routes))")
  check(holdEvents(p) == 0, "B: the app was never told of our sub-second hold")
  check(p.callKitCallController.requests.map { $0.0 } == [true, false], "B: one hold, one unhold")
  let n = c.statsCalls; ManualQueue.main.run(until: 200); check(c.statsCalls == n, "B: readings stop after the report") }

// C. Step 1 brings the sound back: no more tries, no report.
do { let p = CapacitorTwilioVoicePlugin(); let c = newCall(p)
  ManualQueue.main.run(until: 2.2)
  check(steps(p) == ["device-toggle"], "C: step 1 ran, got \(steps(p))")
  c.mic = 900; c.spk = 700; ManualQueue.main.run(until: 120)
  check(steps(p) == ["device-toggle"] && !actions(p).contains("no-sound-reported"), "C: healed -> stop, got \(actions(p))") }

// D. The staffer muted: silence is theirs. Nothing repaired, mute untouched.
do { let p = CapacitorTwilioVoicePlugin(); let c = newCall(p); c.isMuted = true; p.audioSessionActive = true
  ManualQueue.main.run(until: 120)
  check(steps(p).isEmpty && !actions(p).contains("no-sound-reported") && c.isMuted, "D: muted call left alone") }

// E. The staffer presses Hold while our hold is in flight: theirs wins.
do { let p = CapacitorTwilioVoicePlugin(); let c = newCall(p)
  var t = 0.0; while t < 30 && p.healHoldPhase[c.uuid!] != .held { t += 0.01; ManualQueue.main.run(until: t) }
  check(p.healHoldPhase[c.uuid!] == .held && c.isOnHold, "E: our hold landed")
  p.provider(CXProvider(), perform: CXSetHeldCallAction(call: c.uuid!, onHold: true))  // iPhone screen Hold
  ManualQueue.main.run(until: 120)
  check(c.isOnHold, "E: staffer's hold kept")
  check(p.callKitCallController.requests.map { $0.0 } == [true], "E: our unhold never sent")
  check(p.events.contains { ($0.1["result"] as? String) == "kept-user-hold" }, "E: logged kept-user-hold") }

// F. Call ends mid-ladder: nothing more happens.
do { let p = CapacitorTwilioVoicePlugin(); let c = newCall(p)
  ManualQueue.main.run(until: 2.2); c.state = .disconnected; p.activeCalls = [:]; p.clearAudioWatchdog(for: c.uuid!)
  let before = p.events.count; ManualQueue.main.run(until: 120)
  check(p.events.count == before && p.callKitCallController.requests.isEmpty, "F: ended call untouched") }

// G. iOS refuses the activation (step 2) and the unhold (step 3).
do { let p = CapacitorTwilioVoicePlugin(); let c = newCall(p)
  AVAudioSession.shared.refuseActive = NSError(domain: "Invented", code: 561017449)
  p.callKitCallController.refuseUnhold = NSError(domain: "Invented", code: 7)
  ManualQueue.main.run(until: 120)
  check(steps(p) == ["device-toggle", "session-activate", "hold-unhold"], "G: refusal does not stop the ladder, got \(steps(p))")
  check(p.events.contains { ($0.1["step"] as? String) == "session-activate" && ($0.1["result"] as? String) == "refused" }, "G: refusal logged")
  check(p.events.contains { $0.0 == "callHoldChanged" && ($0.1["onHold"] as? Bool) == true }, "G: still held -> the app's Hold button is told")
  check(actions(p).contains("no-sound-reported"), "G: reported after refusals")
  _ = c }

// H. Sound dies later; the SDK warning gets a reading at once, not at the next tick.
do { let p = CapacitorTwilioVoicePlugin(); let c = newCall(p); c.mic = 800; c.spk = 800
  ManualQueue.main.asyncAfter(deadline: .now() + 0.3) { p.provider(CXProvider(), didActivate: AVAudioSession.shared) }
  ManualQueue.main.run(until: 8.9)
  c.mic = 0; c.spk = 0; p.audioDevice.isEnabled = false        // the graph died
  let n = c.statsCalls
  p.callDidReceiveQualityWarnings(call: c, currentWarnings: [NSNumber(value: 4), NSNumber(value: 5)], previousWarnings: [])
  ManualQueue.main.run(until: 8.96)
  check(c.statsCalls == n + 1, "H: warning read the sound immediately")
  check(steps(p) == ["device-toggle"], "H: dead + audio off -> step 1 at once, got \(steps(p))")
  let m = c.statsCalls; VClock.t = 61
  p.callDidReceiveQualityWarnings(call: c, currentWarnings: [NSNumber(value: 4)], previousWarnings: [])
  check(c.statsCalls == m, "H: no warning reading after the first minute") }

// I. Nudge, stats only arrive at the 2nd reading, then sound: "sound is back" is
//    logged even though it is not the first reading (the server is waiting on it).
do { let p = CapacitorTwilioVoicePlugin(); let c = newCall(p); c.noStats = true
  ManualQueue.main.run(until: 3.0); c.noStats = false; c.mic = 500; c.spk = 400
  ManualQueue.main.run(until: 120)
  check(actions(p).first == "activation-nudge" && actions(p).filter { $0 == "audio-observed" }.count == 1, "I: one audio-observed after the nudge, got \(actions(p))") }

print(failures == 0 ? "PASS silent-heal: policy cases + real plugin methods (healthy, never-activated, healed, muted, user hold, ended, refusals, late warning)" : "FAILED \(failures)")
exit(failures == 0 ? 0 : 1)
'''

out = Path(os.environ.get('SILENT_HEAL_OUTPUT', str(root / 'work/silent-heal-check')))
out.mkdir(parents=True, exist_ok=True)
harness = out / f'silent-heal-{fault or "green"}.swift'
harness.write_text('import Foundation\n' + recovery.replace('import Foundation', '') + policy.replace('import Foundation', '') + stubs + methods + tests)
r = subprocess.run(['swift', str(harness)], text=True, capture_output=True)
print(r.stdout, end=''); print(r.stderr, end='', file=sys.stderr)
raise SystemExit(r.returncode)
