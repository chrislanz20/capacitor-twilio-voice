import Foundation

// Silent-call self-heal (24 Nov 2026). Jail calls transferred to a staffer's
// iPhone connected with no sound either way; iOS never gave the call its audio
// (CallKit didActivate) and the old watchdog gave up after one quiet reading.
//
// Every DECISION lives here, in plain Foundation, so it can be run and tested
// on a Mac (scripts/silent-heal-check.py). The plugin only carries the
// decisions out. Nothing here ends, mutes or holds a call on its own.
enum SilentCallHealPolicy {
    /// No CallKit activation this long after connect = the known silent-call
    /// signature. The audio is re-asserted at once (step a).
    static let activationGrace: TimeInterval = 1.0
    /// Self-heal only runs in the first minute of a call.
    static let healWindow: TimeInterval = 60
    /// At most this many repair tries per call, then "no sound" is reported.
    static let maxTries = 3
    /// After a try, wait this long, then read the sound again.
    static let recheckAfterTry: TimeInterval = 2.5
    /// Watchdog readings: every 2 s for the whole heal window.
    static let readingInterval: TimeInterval = 2.0
    /// A CallKit hold is lifted this long after it lands (step 3).
    static let holdDwell: TimeInterval = 0.6

    enum Step: String, CaseIterable {
        case deviceToggle = "device-toggle"       // what the 2:14 call's "audio device change" did
        case sessionActivate = "session-activate" // re-assert + setActive while CallKit owns the call
        case holdUnhold = "hold-unhold"           // CallKit hold then unhold: CallKit re-hands the audio
    }

    /// The step for try number `tries` (0-based), or nil once all are used.
    static func step(forTry tries: Int) -> Step? {
        guard tries >= 0, tries < Step.allCases.count, tries < maxTries else { return nil }
        return Step.allCases[tries]
    }

    /// One stats reading of the call's sound.
    struct Reading: Equatable {
        var micLevel: Int
        var speakerLevel: Int
        var packetsIn: Int
        var packetsSent: Int
    }

    /// Silent both ways while the network still delivers packets. A muted or
    /// held call is never "dead": the staffer chose that silence.
    static func isDead(_ r: Reading, muted: Bool, held: Bool) -> Bool {
        r.micLevel == 0 && r.speakerLevel == 0 && r.packetsIn > 0 && !muted && !held
    }

    /// Any sound either way.
    static func hasSound(_ r: Reading) -> Bool { r.micLevel > 0 || r.speakerLevel > 0 }

    /// Step (a): connected, the grace has passed, and iOS never activated audio.
    static func needsActivationNudge(sinceConnect: TimeInterval, sessionActive: Bool,
                                     alreadyNudged: Bool, callLive: Bool) -> Bool {
        callLive && !alreadyNudged && !sessionActive && sinceConnect >= activationGrace
    }

    struct State: Equatable {
        var tries = 0
        var inFlight = false
        var reported = false
        var prevDead = false
        var lastPacketsSent: Int?
    }

    struct Context {
        var sinceConnect: TimeInterval
        var callLive: Bool
        var muted: Bool
        var held: Bool
        /// The plugin's own state says audio is off (no activation / graph off).
        var audioOff: Bool
    }

    enum Decision: Equatable {
        case none(String)
        case attempt(Step)
        case reportNoSound
    }

    /// What to do with one reading. Pure: the caller updates `State` from the result.
    static func decide(_ r: Reading?, _ c: Context, _ s: State) -> Decision {
        if !c.callLive { return .none("call-gone") }
        if s.reported { return .none("already-reported") }
        if s.inFlight { return .none("try-in-flight") }
        if c.muted { return .none("muted") }
        if c.held { return .none("on-hold") }
        guard let r = r else { return .none("no-reading") }
        if !isDead(r, muted: c.muted, held: c.held) {
            return .none(hasSound(r) ? "sound-ok" : "waiting-for-stats")
        }
        // One quiet instant is not proof (a pause in speech). The first try
        // needs the plugin's own state to say audio is off, or a second dead
        // reading in a row with nothing new sent from the mic. After a try,
        // one dead reading is enough to go on.
        let stalled = s.lastPacketsSent.map { $0 == r.packetsSent } ?? false
        let confirmed = s.tries > 0 || c.audioOff || (s.prevDead && stalled)
        if !confirmed { return .none("watching") }
        if s.tries >= maxTries { return .reportNoSound }
        if c.sinceConnect > healWindow { return s.tries > 0 ? .reportNoSound : .none("window-closed") }
        guard let step = step(forTry: s.tries) else { return .reportNoSound }
        return .attempt(step)
    }

    /// The state after a reading, before any decision is carried out.
    static func observe(_ r: Reading?, _ c: Context, _ s: State) -> State {
        var n = s
        guard let r = r else { return n }
        n.prevDead = isDead(r, muted: c.muted, held: c.held)
        n.lastPacketsSent = r.packetsSent
        return n
    }

    /// Keep reading the sound? Readings stop when the call ends, after a
    /// report, or once the heal window is over. A quiet or "no stats yet"
    /// reading no longer stops them (the old watchdog stopped on one).
    static func keepReading(sinceConnect: TimeInterval, callLive: Bool, reported: Bool) -> Bool {
        callLive && !reported && sinceConnect < healWindow
    }

    /// Does an SDK quality warning call for an immediate reading? The
    /// constant-audio warnings (input, and output, which this SDK build may
    /// only name by number) also fire in ordinary pauses, so a NEW warning of
    /// any kind only ever triggers a READING; the reading decides.
    static func warningTriggersReading(newWarnings: [String], sinceConnect: TimeInterval) -> Bool {
        sinceConnect < healWindow && !newWarnings.isEmpty
    }

    /// Lift our own heal hold? Only while it is still OUR hold: a staffer who
    /// pressed Hold in the meantime keeps it.
    static func mayLiftHealHold(heldNow: Bool, userHoldSinceHeal: Bool, callLive: Bool) -> Bool {
        callLive && heldNow && !userHoldSinceHeal
    }
}
