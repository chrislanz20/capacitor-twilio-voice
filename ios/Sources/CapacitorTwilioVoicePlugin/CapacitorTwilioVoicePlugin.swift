import Foundation
import Capacitor
import PushKit
import CallKit
import TwilioVoice
import AVFoundation
import Intents
import UIKit

let kRegistrationTTLInDays = 365
let kCachedDeviceToken = "CachedDeviceToken"
let kCachedBindingDate = "CachedBindingDate"
let kCachedAccessToken = "CachedAccessToken"
let twimlParamTo = "to"
let twimlParamCallerId = "callerId"

public protocol PushKitEventDelegate: AnyObject {
    func credentialsUpdated(credentials: PKPushCredentials)
    func credentialsInvalidated()
    func incomingPushReceived(payload: PKPushPayload)
    func incomingPushReceived(payload: PKPushPayload, completion: @escaping () -> Void)
}

/**
 * Capacitor Twilio Voice Plugin
 *
 * Authentication via login() method with JWT access tokens.
 * Automatically validates token expiration and stores tokens persistently.
 */
@objc(CapacitorTwilioVoicePlugin)
public class CapacitorTwilioVoicePlugin: CAPPlugin, CAPBridgedPlugin, PushKitEventDelegate {
    private let pluginVersion: String = "8.2.12-eskew.1"

    public let identifier = "CapacitorTwilioVoicePlugin"
    public let jsName = "CapacitorTwilioVoice"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "login", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "logout", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "isLoggedIn", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "makeCall", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "acceptCall", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "rejectCall", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "endCall", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "muteCall", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "holdCall", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "sendDigits", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setSpeaker", returnType: CAPPluginReturnPromise),

        CAPPluginMethod(name: "getCallStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "checkMicrophonePermission", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestMicrophonePermission", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getPluginVersion", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getCapabilities", returnType: CAPPluginReturnPromise)
    ]

    // MARK: - Properties
    private var accessToken: String!
    private var incomingPushCompletionCallback: (() -> Void)?
    private var activeCallInvites: [String: CallInvite] = [:]
    private var activeCalls: [String: Call] = [:]
    private var activeCall: Call?
    private var callKitProvider: CXProvider?
    private let callKitCallController = CXCallController()
    private let callObserver = CXCallObserver()
    // True only while CallKit itself put the call on hold (an incoming cellular
    // call). A hold the STAFFER set via holdCall() must never be auto-released.
    private var heldByCallKit = false
    private var userInitiatedDisconnect: Bool = false
    // Set when iOS itself asks to end a call (CXEndCallAction we did not start).
    // Reported with callDisconnected so a dropped call says WHO ended it.
    private var systemEndRequested: Bool = false
    // Dec 5 2026 (logging only): WHICH call each end flag belongs to. Two
    // calls in a row ended at exactly 909 s with endedBy "app"; these let a
    // leftover flag from an earlier call be told apart from a real request
    // for this one. They never decide whether or how a call ends.
    private var endRequestedFor: UUID?
    private var systemEndFor: UUID?
    // A hold the APP asked for (not iOS for another call). Only a CallKit-imposed
    // hold may be lifted automatically when the other call ends.
    private var appHoldRequested: Bool = false
    private var audioDevice = DefaultAudioDevice()
    private var callKitCompletionCallback: ((Bool) -> Void)?
    private var playCustomRingback = false
    private var ringtonePlayer: AVAudioPlayer?
    private struct PendingOutgoingCall {
        let to: String
        let completion: (Bool) -> Void
        let isSystemInitiated: Bool
        let displayName: String?
        let callerId: String?
    }
    private var pendingOutgoingCalls: [UUID: PendingOutgoingCall] = [:]
    // Dec 5 2026: outgoing calls CallKit was told are CONNECTING but not yet
    // CONNECTED. Until reportOutgoingCall(with:connectedAt:) is sent, iOS keeps
    // the call at hasConnected == false for its whole life (measured: an
    // 18-minute call still read connected:false), so when a cellular call rang
    // iOS ended ours (end-requested, byApp false, endedBy "system") instead of
    // treating it as a live call it can hold.
    private var outgoingAwaitingConnect = Set<UUID>()
    // Dead-audio watchdog (Nov 3 2026). Calls answered on an iPhone connected with
    // the mic AND the speaker at exactly 0 for the whole call: 9 of one staffer's
    // 38 calls over two days. Audio here only starts when CallKit calls
    // didActivate, or when a CallKit hold is lifted; when neither happens the
    // call stays silent both ways and nothing recorded it. The watchdog reads the
    // call's own audio levels after it connects and turns the audio back on.
    private var audioSessionActive = false
    // Diagnostic only: count CallKit reset/activation/deactivation callbacks.
    // Never used to gate recovery or change its schedule.
    private var audioLifecycleGeneration = 0
    // Per call (CallKit UUID): a call ending must never cancel another call's checks.
    private var watchdogTokens: [UUID: Int] = [:]
    private var callConnectedAt: [UUID: Date] = [:]
    // Silent-call self-heal (Nov 24 2026). Decisions: SilentCallHealPolicy.swift.
    private var healState: [UUID: SilentCallHealPolicy.State] = [:]
    private var activationNudged = Set<UUID>()
    private var readingInFlight = Set<UUID>()
    // Sound seen after an activation nudge: logged once, so the server hears
    // "sound is back" whichever reading first sees it.
    private var soundAfterNudgeLogged = Set<UUID>()
    private enum HealHoldPhase { case holding, held, unholding }
    // A CallKit hold/unhold THIS plugin asked for to re-hand the audio (step 3).
    // Never shown to the app as a hold, never treated as a stuck iOS hold.
    private var healHoldPhase: [UUID: HealHoldPhase] = [:]
    // The staffer (app button, iPhone call screen) put the call on hold while
    // a heal hold was in flight: theirs wins, our unhold is skipped.
    private var userHoldSinceHeal = Set<UUID>()
    // Until when a route change is assumed to come from our own repair.
    private var repairQuietUntil: Date?
    // Our unhold was turned down because the staffer held the call: not a failure.
    private var healUnholdDeclined = Set<UUID>()
    // When iOS (not the app's button) put a call on hold. Only a hold that came
    // right at connect is the stuck-hold failure; a later one may be the staffer
    // tapping Hold on the iOS call screen, a Watch or CarPlay, and is never lifted.
    private var callKitHoldAt: [UUID: Date] = [:]
    // The speaker choice the app last asked for. A dead call's session route can't
    // be trusted to say what the staffer chose.
    private var lastSpeakerChoice = false
    // Every CallKit call this plugin reported, so a stale one of OURS that iOS
    // still thinks is live (it holds the next call) can be told apart from a
    // real cellular call, which must never be touched.
    private var reportedCallKitUUIDs = Set<UUID>()
    // E-017 (Nov 8 2026) diagnostics: when each call was answered, and when
    // CallKit last switched the sound on / off. Timings only, never ids.
    private var answerRequestedAt: [UUID: Date] = [:]
    private var lastAudioActivateAt: Date?
    private var lastAudioDeactivateAt: Date?
    // The "move to computer" ring (eskew-phone-system lib/move-to-computer.ts)
    // is for the staffer's computer. It reaches this phone too (one shared
    // identity), so it is reported to CallKit as iOS requires and ended at once,
    // and never declined: a decline can end the ring on every device.
    private static let computerOnlyParam = "SaveYaComputerOnly"

    deinit {
        // Remove observers
        NotificationCenter.default.removeObserver(self)

        // CallKit has an odd API contract where the developer must call invalidate or the CXProvider is leaked.
        if let provider = callKitProvider {
            provider.invalidate()
        }
    }

    override public func load() {
        super.load()

        // Try to load and validate stored access token
        if let storedToken = UserDefaults.standard.string(forKey: kCachedAccessToken),
           isTokenValid(storedToken) {
            self.accessToken = storedToken
            performRegistration()
        } else {
            NSLog("No valid access token found. Please call login() first.")
        }

        setupAudioSession()
        setupCallKit()
        setupAudioDevice()
        setupNotifications()
        callObserver.setDelegate(self, queue: nil)
    }

    private func setupCallKit() {
        let configuration = CXProviderConfiguration(localizedName: "Voice Call")
        configuration.maximumCallGroups = 2
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic, .phoneNumber]
        configuration.includesCallsInRecents = true
        callKitProvider = CXProvider(configuration: configuration)
        if let provider = callKitProvider {
            provider.setDelegate(self, queue: nil)
        }
    }

    private func setupAudioSession() {
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playAndRecord,
                                         mode: .voiceChat,
                                         options: [.allowBluetooth, .allowBluetoothA2DP, .allowAirPlay])
            NSLog("Audio session category configured")
        } catch {
            NSLog("Failed to configure audio session: \(error.localizedDescription)")
        }
    }

    private func setupAudioDevice() {
        TwilioVoiceSDK.audioDevice = audioDevice

        // Set default audio routing to earpiece (not speaker)
        toggleAudioRoute(toSpeaker: false)
    }

    private func setupNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMediaServicesReset),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioSessionInterruption),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )

        // The proximity sensor must follow the audio route, not just the call
        // state: a staffer who hits speaker, plugs in headphones or picks up a
        // Bluetooth headset mid-call is no longer holding the phone to their ear,
        // and a blanked screen there is a bug, not a feature.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    @objc private func handleAudioRouteChange(notification: Notification) {
        updateProximityMonitoring()
        // What iOS actually did to the sound, not what the app asked for. A
        // speaker that "turns itself off" mid-call shows up here with the
        // reason iOS gave (another app, a call, a headset, an override).
        let reasonValue = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }
        // activeCalls belongs to the main thread (CallKit changes it there) and
        // this notice arrives on a background one: read it on main, as
        // updateProximityMonitoring does, or two threads touch it at once.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            // The speaker choice follows the route the staffer picked anywhere
            // (iPhone call screen, Control Center, a headset), so a repair
            // re-applies what they have NOW, never an older choice.
            if !self.activeCalls.isEmpty {
                self.lastSpeakerChoice = SilentCallHealPolicy.speakerChoice(
                    outputs: outputs, reason: self.routeChangeReasonString(reasonValue),
                    current: self.lastSpeakerChoice,
                    duringRepair: (self.repairQuietUntil.map { Date() < $0 } ?? false))
            }
            self.notifyListeners("audioRouteChanged", data: [
                "reason": self.routeChangeReasonString(reasonValue),
                "outputs": outputs.joined(separator: ","),
                "hasActiveCall": !self.activeCalls.isEmpty
            ])
        }
    }

    private func routeChangeReasonString(_ value: UInt) -> String {
        switch AVAudioSession.RouteChangeReason(rawValue: value) {
        case .newDeviceAvailable: return "new-device"
        case .oldDeviceUnavailable: return "device-gone"
        case .categoryChange: return "category-change"
        case .override: return "override"
        case .wakeFromSleep: return "wake"
        case .noSuitableRouteForCategory: return "no-route"
        case .routeConfigurationChange: return "config-change"
        default: return "unknown-\(value)"
        }
    }

    /// True only when audio is coming out of the earpiece the user holds to their
    /// head. Speaker, wired headphones, Bluetooth and CarPlay all read false.
    private func isRoutedToEarpiece() -> Bool {
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .builtInReceiver
        }
    }

    /// Blank the screen while the phone is at the ear, exactly as the native
    /// Phone app does. Deliberately derived from state rather than toggled at
    /// call-start/call-end: every path that ends a call, changes the route or
    /// resumes audio calls this one function, so there is no path that can leave
    /// monitoring latched on after the call. A phone whose screen keeps going
    /// black outside a call is worse than no proximity handling at all.
    private func updateProximityMonitoring() {
        // Hop to main BEFORE reading activeCalls, not after. Route-change
        // notifications arrive on a background thread, and activeCalls is
        // mutated on main by the CallKit delegates -- the same confinement the
        // interruption handler above relies on. UIDevice is UIKit state and must
        // only be touched on main regardless.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let shouldMonitor = !self.activeCalls.isEmpty && self.isRoutedToEarpiece()
            let device = UIDevice.current
            guard device.isProximityMonitoringEnabled != shouldMonitor else { return }
            device.isProximityMonitoringEnabled = shouldMonitor

            // iOS silently refuses on hardware with no sensor (iPad rides this
            // same build). Reading it back is the only way to know, and it is
            // not an error -- the app simply behaves as it did before.
            if shouldMonitor && !device.isProximityMonitoringEnabled {
                NSLog("Proximity monitoring unavailable on this device")
            } else {
                NSLog("Proximity monitoring \(shouldMonitor ? "enabled" : "disabled")")
            }
        }
    }

    @objc private func handleMediaServicesReset() {
        NSLog("Media services were reset, reconfiguring audio session")
        setupAudioSession()

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let call = self.getActiveCall(), !call.isOnHold {
                self.audioDevice.isEnabled = true
            }
        }

        notifyListeners("audioSessionReset", data: nil)
    }

    @objc private func handleAudioSessionInterruption(notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }

        switch type {
        case .began:
            NSLog("Audio session interruption began")
            let reason = userInfo[AVAudioSessionInterruptionReasonKey] as? UInt
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                var began: [String: Any] = ["type": "began", "hasActiveCall": !self.activeCalls.isEmpty]
                if let reason = reason { began["reason"] = reason }
                self.notifyListeners("audioSessionInterruptionDetail", data: began)
            }
            // activeCalls / activeCallInvites are mutated on main by the CallKit
            // delegates and Swift dictionaries are not thread-safe; this
            // notification arrives on an arbitrary thread.
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if self.activeCalls.isEmpty && self.activeCallInvites.isEmpty {
                    self.audioDevice.isEnabled = false
                }
            }
            notifyListeners("audioSessionInterrupted", data: ["type": "began"])

        case .ended:
            NSLog("Audio session interruption ended")
            let opts = (userInfo[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: opts).contains(.shouldResume)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.notifyListeners("audioSessionInterruptionDetail", data: [
                    "type": "ended",
                    "shouldResume": shouldResume,
                    "hasActiveCall": !self.activeCalls.isEmpty
                ])
            }
            notifyListeners("audioSessionInterrupted", data: ["type": "ended"])

        @unknown default:
            break
        }
    }

    private func isTokenValid(_ token: String) -> Bool {
        guard let payload = decodeJWTPayload(token) else {
            NSLog("Failed to decode JWT payload")
            return false
        }

        guard let exp = payload["exp"] as? TimeInterval else {
            NSLog("JWT does not contain exp claim")
            return false
        }

        let currentTime = Date().timeIntervalSince1970
        let isValid = exp > currentTime

        if !isValid {
            NSLog("JWT token has expired. Exp: \(exp), Current: \(currentTime)")
        }

        return isValid
    }

    private func decodeJWTPayload(_ token: String) -> [String: Any]? {
        let parts = token.components(separatedBy: ".")
        guard parts.count == 3 else {
            NSLog("Invalid JWT format")
            return nil
        }

        var base64 = parts[1]
        // Add padding if needed
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 = base64.padding(toLength: base64.count + 4 - remainder, withPad: "=", startingAt: 0)
        }

        guard let data = Data(base64Encoded: base64) else {
            NSLog("Failed to decode base64 JWT payload")
            return nil
        }

        do {
            let json = try JSONSerialization.jsonObject(with: data, options: [])
            return json as? [String: Any]
        } catch {
            NSLog("Failed to parse JWT payload JSON: \(error)")
            return nil
        }
    }

    private func performRegistration() {
        guard let accessToken = self.accessToken else {
            NSLog("No access token available. Cannot perform registration.")
            return
        }

        guard isTokenValid(accessToken) else {
            NSLog("Access token has expired. Cannot perform registration.")
            notifyListeners("registrationFailure", data: ["error": "Access token has expired"])
            return
        }

        guard let deviceToken = UserDefaults.standard.data(forKey: kCachedDeviceToken) else {
            NSLog("No device token available. Registration will be performed when push credentials are received.")
            return
        }

        TwilioVoiceSDK.register(accessToken: accessToken, deviceToken: deviceToken) { [weak self] error in
            DispatchQueue.main.async {
                if let error = error {
                    NSLog("Registration failed: \(error.localizedDescription)")
                    self?.notifyListeners("registrationFailure", data: ["error": error.localizedDescription])
                } else {
                    NSLog("Successfully registered for VoIP push notifications.")
                    UserDefaults.standard.set(Date(), forKey: kCachedBindingDate)
                    self?.notifyListeners("registrationSuccess", data: nil)
                }
            }
        }
    }

    // MARK: - Plugin Methods

    @objc func login(_ call: CAPPluginCall) {
        guard let accessToken = call.getString("accessToken") else {
            call.reject("accessToken is required")
            return
        }

        // Validate the JWT token
        guard isTokenValid(accessToken) else {
            call.reject("Invalid or expired access token")
            return
        }

        // Store the token persistently
        UserDefaults.standard.set(accessToken, forKey: kCachedAccessToken)
        self.accessToken = accessToken

        NSLog("Access token stored and validated successfully")

        // Perform registration with the new token
        performRegistration()

        call.resolve(["success": true])
    }

    @objc func logout(_ call: CAPPluginCall) {
        NSLog("Logging out and clearing stored credentials")

        // Unregister from VoIP if we have a device token and access token
        if let accessToken = self.accessToken,
           let deviceToken = UserDefaults.standard.data(forKey: kCachedDeviceToken) {
            TwilioVoiceSDK.unregister(accessToken: accessToken, deviceToken: deviceToken) { error in
                if let error = error {
                    NSLog("Error during unregistration: \(error.localizedDescription)")
                } else {
                    NSLog("Successfully unregistered from VoIP push notifications")
                }
            }
        }

        // Clear stored credentials
        UserDefaults.standard.removeObject(forKey: kCachedAccessToken)
        UserDefaults.standard.removeObject(forKey: kCachedBindingDate)

        // Clear instance variables
        self.accessToken = nil

        // End any active calls
        for (_, call) in activeCalls {
            call.disconnect()
        }
        activeCalls.removeAll()
        activeCallInvites.removeAll()
        activeCall = nil
        // Signing out mid-call must not leave the screen blanking afterwards.
        updateProximityMonitoring()

        NSLog("Logout completed successfully")
        call.resolve(["success": true])
    }

    @objc func isLoggedIn(_ call: CAPPluginCall) {
        var isLoggedIn = false
        var identity: String?

        if let storedToken = UserDefaults.standard.string(forKey: kCachedAccessToken) {
            isLoggedIn = isTokenValid(storedToken)

            if isLoggedIn, let payload = decodeJWTPayload(storedToken) {
                // Extract identity from grants.identity
                if let grants = payload["grants"] as? [String: Any] {
                    identity = grants["identity"] as? String
                }
            }
        }

        var response: [String: Any] = [
            "isLoggedIn": isLoggedIn,
            "hasValidToken": isLoggedIn
        ]

        if let identity = identity {
            response["identity"] = identity
        }

        call.resolve(response)
    }

    @objc func makeCall(_ call: CAPPluginCall) {
        guard let accessToken = self.accessToken else {
            call.reject("No access token available. Please call login() first.")
            return
        }

        guard isTokenValid(accessToken) else {
            call.reject("Access token has expired. Please call login() with a new token.")
            return
        }

        guard let to = call.getString("to") else {
            call.reject("to parameter is required")
            return
        }

        let displayName = call.getString("displayName")
        let callerId = call.getString("callerId")

        checkRecordPermission { [weak self] permissionGranted in
            guard permissionGranted else {
                call.reject("Microphone permission not granted")
                return
            }

            let uuid = UUID()
            self?.performStartCallAction(uuid: uuid,
                                         handle: to,
                                         to: to,
                                         isSystemInitiated: false,
                                         displayName: displayName,
                                         callerId: callerId,
                                         completion: { success in
                                            if success {
                                                call.resolve(["success": true, "callSid": uuid.uuidString])
                                            } else {
                                                call.reject("Failed to start call")
                                            }
                                         })
        }
    }

    @available(iOS 10.0, *)
    public func handleStartCallIntent(intent: INIntent) {
        if #available(iOS 13.0, *), let callIntent = intent as? INStartCallIntent {
            processStartCallIntent(contact: callIntent.contacts?.first,
                                   intentType: "INStartCallIntent")
            return
        }

        if let audioIntent = intent as? INStartAudioCallIntent {
            processStartCallIntent(contact: audioIntent.contacts?.first,
                                   intentType: "INStartAudioCallIntent")
            return
        }

        NSLog("Unsupported call intent type: \(type(of: intent))")
        emitOutgoingCallFailed(to: "", displayName: nil, reason: "unsupported_intent")
    }

    @available(iOS 10.0, *)
    private func processStartCallIntent(contact: INPerson?, intentType: String) {
        guard let contact = contact else {
            NSLog("\(intentType) received without contact information")
            emitOutgoingCallFailed(to: "", displayName: nil, reason: "invalid_contact")
            return
        }

        guard let handleValue = contact.personHandle?.value, !handleValue.isEmpty else {
            let displayName = resolveDisplayName(from: contact)
            NSLog("\(intentType) contact missing handle value")
            emitOutgoingCallFailed(to: displayName ?? "", displayName: displayName, reason: "invalid_contact")
            return
        }

        let displayName = resolveDisplayName(from: contact)
        NSLog("Processing \(intentType) for handle: \(handleValue)")

        checkRecordPermission { [weak self] permissionGranted in
            guard let self = self else { return }

            guard permissionGranted else {
                NSLog("Microphone permission denied while processing \(intentType)")
                self.emitOutgoingCallFailed(to: handleValue,
                                            displayName: displayName,
                                            reason: "microphone_permission_denied")
                return
            }

            NSLog("Initiating CallKit start call action for intent target: \(handleValue)")
            self.performStartCallAction(uuid: UUID(),
                                        handle: handleValue,
                                        to: handleValue,
                                        isSystemInitiated: true,
                                        displayName: displayName,
                                        callerId: nil,
                                        completion: { _ in })
        }
    }

    @objc func acceptCall(_ call: CAPPluginCall) {
        guard let callSid = call.getString("callSid") else {
            call.reject("callSid is required")
            return
        }

        guard let callInvite = activeCallInvites[callSid] else {
            call.reject("No pending call invite found")
            return
        }

        // Create CallKit answer action to properly handle the system UI
        let answerAction = CXAnswerCallAction(call: callInvite.uuid)
        let transaction = CXTransaction(action: answerAction)

        callKitCallController.request(transaction) { [weak self] error in
            DispatchQueue.main.async {
                if let error = error {
                    NSLog("AnswerCallAction transaction request failed: \(error.localizedDescription)")
                    call.reject("Failed to answer call: \(error.localizedDescription)")
                } else {
                    NSLog("AnswerCallAction transaction request successful")
                    // The actual call answering will be handled in the CXProviderDelegate method
                    call.resolve(["success": true])
                }
            }
        }
    }

    @objc func rejectCall(_ call: CAPPluginCall) {
        guard let callSid = call.getString("callSid") else {
            call.reject("callSid is required")
            return
        }

        guard let callInvite = activeCallInvites[callSid] else {
            call.reject("No pending call invite found")
            return
        }

        // Create CallKit end call action to properly handle the system UI
        let endCallAction = CXEndCallAction(call: callInvite.uuid)
        let transaction = CXTransaction(action: endCallAction)

        callKitCallController.request(transaction) { [weak self] error in
            DispatchQueue.main.async {
                if let error = error {
                    NSLog("EndCallAction transaction request failed: \(error.localizedDescription)")
                    call.reject("Failed to reject call: \(error.localizedDescription)")
                } else {
                    NSLog("EndCallAction transaction request successful")
                    // The actual call rejection will be handled in the CXProviderDelegate method
                    call.resolve(["success": true])
                }
            }
        }
    }

    @objc func endCall(_ call: CAPPluginCall) {
        let callSid = call.getString("callSid")

        if let callSid = callSid, let activeCall = activeCalls[callSid] {
            userInitiatedDisconnect = true
            endRequestedFor = activeCall.uuid
            performEndCallAction(uuid: activeCall.uuid!)
        } else if let activeCall = getActiveCall() {
            userInitiatedDisconnect = true
            endRequestedFor = activeCall.uuid
            performEndCallAction(uuid: activeCall.uuid!)
        } else {
            call.reject("No active call found")
            return
        }

        call.resolve(["success": true])
    }

    @objc func muteCall(_ call: CAPPluginCall) {
        guard let muted = call.getBool("muted") else {
            call.reject("muted parameter is required")
            return
        }

        let callSid = call.getString("callSid")
        var targetCall: Call?

        if let callSid = callSid {
            targetCall = activeCalls[callSid]
        } else {
            targetCall = getActiveCall()
        }

        guard let activeCall = targetCall, let uuid = activeCall.uuid else {
            call.reject("No active call found")
            return
        }

        // Through CallKit, not straight onto the call: then the iPhone's own call
        // screen, AirPods and the Watch all agree with the app, and the ONE place
        // mute changes (the CXSetMutedCallAction delegate) tells the app. Setting
        // it directly left the system screen saying the opposite.
        let transaction = CXTransaction(action: CXSetMutedCallAction(call: uuid, muted: muted))
        callKitCallController.request(transaction) { [weak self] error in
            if let error = error {
                NSLog("CXSetMutedCallAction failed, setting directly: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    activeCall.isMuted = muted
                    self?.notifyListeners("callMuteChanged", data: ["callSid": uuid.uuidString, "muted": muted])
                }
            }
        }
        call.resolve(["success": true])
    }

    @objc func holdCall(_ call: CAPPluginCall) {
        guard let held = call.getBool("hold") else {
            call.reject("hold parameter is required")
            return
        }

        let callSid = call.getString("callSid")
        var targetCall: Call?

        if let callSid = callSid {
            targetCall = activeCalls[callSid]
        } else {
            targetCall = getActiveCall()
        }

        guard let activeCall = targetCall, let uuid = activeCall.uuid else {
            call.reject("No active call found")
            return
        }

        // Through CallKit for the same reason as mute. Marked as the app's own
        // hold so an ending cellular call never lifts a hold the staffer chose.
        appHoldRequested = true
        // A staffer's own Hold beats a self-heal hold that is in flight.
        if held, healHoldPhase[uuid] != nil { userHoldSinceHeal.insert(uuid) }
        let transaction = CXTransaction(action: CXSetHeldCallAction(call: uuid, onHold: held))
        callKitCallController.request(transaction) { [weak self] error in
            if let error = error {
                NSLog("CXSetHeldCallAction failed, setting directly: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self?.appHoldRequested = false
                    self?.heldByCallKit = false
                    activeCall.isOnHold = held
                    if !held { self?.audioDevice.isEnabled = true }
                    self?.notifyListeners("callHoldChanged", data: ["callSid": uuid.uuidString, "onHold": held, "byApp": true])
                }
            }
        }
        call.resolve(["success": true])
    }

    @objc func sendDigits(_ call: CAPPluginCall) {
        guard let digits = call.getString("digits"), !digits.isEmpty else {
            call.reject("digits parameter is required")
            return
        }

        let callSid = call.getString("callSid")

        // On main: Capacitor calls plugin methods on a background queue, while
        // activeCalls and the Twilio call belong to the main thread.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                call.reject(KeypadPress.Refusal.noCall.message)
                return
            }
            let targetCall: Call?
            if let callSid = callSid {
                targetCall = self.activeCalls[callSid]
            } else {
                targetCall = self.getActiveCall()
            }
            if let refusal = self.sendKeypadDigits(digits, on: targetCall) {
                call.reject(refusal.message, refusal.rawValue)
            } else {
                call.resolve(["success": true])
            }
        }
    }

    /// Sends the digits on this call, or says why it cannot. Nil = handed to
    /// Twilio on a connected call (Twilio gives no receipt from the far end).
    private func sendKeypadDigits(_ digits: String, on target: Call?) -> KeypadPress.Refusal? {
        switch KeypadPress.decide(digits: digits, hasCall: target != nil, isConnected: target?.state == .connected) {
        case .refuse(let refusal):
            return refusal
        case .send(let clean):
            target?.sendDigits(clean)
            return nil
        }
    }

    @objc func setSpeaker(_ call: CAPPluginCall) {
        guard let enabled = call.getBool("enabled") else {
            call.reject("enabled parameter is required")
            return
        }

        toggleAudioRoute(toSpeaker: enabled)
        call.resolve(["success": true])
    }

    @objc func getCallStatus(_ call: CAPPluginCall) {
        let activeCall = getActiveCall()
        let hasActiveCall = activeCall != nil
        let isOnHold = activeCall?.isOnHold ?? false
        let isMuted = activeCall?.isMuted ?? false
        let callSid = activeCall?.uuid?.uuidString

        var callState = "idle"
        if let call = activeCall {
            switch call.state {
            case .connecting:
                callState = "connecting"
            case .ringing:
                callState = "ringing"
            case .connected:
                callState = "connected"
            case .reconnecting:
                callState = "reconnecting"
            case .disconnected:
                callState = "disconnected"
            @unknown default:
                callState = "unknown"
            }
        }

        // Build array of pending invites with same structure as callInviteReceived
        var pendingInvitesArray: [[String: Any]] = []
        for (callSid, callInvite) in activeCallInvites {
            let from = (callInvite.from ?? "Unknown").replacingOccurrences(of: "client:", with: "")
            let niceName = callInvite.customParameters?["CapacitorTwilioCallerName"] ?? from

            // `from` stays the real From; the display name rides separately
            // (same shape as callInviteReceived). Swapping the name into `from`
            // lost the number to JS the moment a name was sent.
            pendingInvitesArray.append([
                "callSid": callSid,
                "from": from,
                "callerName": niceName,
                "to": callInvite.to,
                "customParams": callInvite.customParameters ?? [:]
            ])
        }

        call.resolve([
            "hasActiveCall": hasActiveCall,
            "isOnHold": isOnHold,
            "isMuted": isMuted,
            "twilioCallSid": activeCall?.sid ?? "",
            // Where the sound really goes right now, so a screen that restarted
            // mid-call shows the true speaker state instead of guessing "off".
            "isSpeaker": AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker },
            "callSid": callSid as Any,
            "callState": callState,
            "pendingInvites": pendingInvitesArray,
            "activeCallsCount": activeCalls.count
        ])
    }

    @objc func checkMicrophonePermission(_ call: CAPPluginCall) {
        let permissionStatus = AVAudioSession.sharedInstance().recordPermission
        let granted = permissionStatus == .granted
        call.resolve(["granted": granted])
    }

    @objc func requestMicrophonePermission(_ call: CAPPluginCall) {
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            DispatchQueue.main.async {
                call.resolve(["granted": granted])
            }
        }
    }

    // MARK: - Helper Methods

    private func getActiveCall() -> Call? {
        if let activeCall = activeCall {
            return activeCall
        } else if activeCalls.count == 1 {
            return activeCalls.first?.value
        } else {
            return nil
        }
    }

    private func checkRecordPermission(completion: @escaping (_ permissionGranted: Bool) -> Void) {
        let permissionStatus = AVAudioSession.sharedInstance().recordPermission

        switch permissionStatus {
        case .granted:
            completion(true)
        case .denied:
            completion(false)
        case .undetermined:
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                DispatchQueue.main.async {
                    completion(granted)
                }
            }
        default:
            completion(false)
        }
    }

    private func emitOutgoingCallFailed(uuid: UUID = UUID(),
                                        to: String,
                                        displayName: String?,
                                        reason: String) {
        var data: [String: Any] = [
            "callSid": uuid.uuidString,
            "to": to,
            "reason": reason
        ]

        if let displayName = displayName {
            data["displayName"] = displayName
        }

        DispatchQueue.main.async { [weak self] in
            self?.notifyListeners("outgoingCallFailed", data: data)
        }
    }

    @available(iOS 10.0, *)
    private func resolveDisplayName(from contact: INPerson) -> String? {
        if !contact.displayName.isEmpty {
            return contact.displayName
        }

        let displayName = contact.displayName

        if let nameComponents = contact.nameComponents {
            let formatter = PersonNameComponentsFormatter()
            let formattedName = formatter.string(from: nameComponents)
            if !formattedName.isEmpty {
                return formattedName
            }
        }

        return contact.personHandle?.value
    }

    private func toggleAudioRoute(toSpeaker: Bool) {
        lastSpeakerChoice = toSpeaker
        audioDevice.block = {
            do {
                if toSpeaker {
                    try AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
                } else {
                    try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
                }
                NSLog("Audio route changed to: \(toSpeaker ? "speaker" : "earpiece")")
            } catch {
                NSLog("Failed to change audio route: \(error.localizedDescription)")
            }
        }
        audioDevice.block()
    }

    private func registrationRequired() -> Bool {
        guard let lastBindingCreated = UserDefaults.standard.object(forKey: kCachedBindingDate) else {
            return true
        }

        let date = Date()
        var components = DateComponents()
        components.setValue(kRegistrationTTLInDays/2, for: .day)
        let expirationDate = Calendar.current.date(byAdding: components, to: lastBindingCreated as! Date)!

        if expirationDate.compare(date) == ComparisonResult.orderedDescending {
            return false
        }
        return true
    }

    // MARK: - PushKitEventDelegate

    public func credentialsUpdated(credentials: PKPushCredentials) {
        guard registrationRequired() || UserDefaults.standard.data(forKey: kCachedDeviceToken) != credentials.token else {
            return
        }

        UserDefaults.standard.set(credentials.token, forKey: kCachedDeviceToken)

        // Only perform registration if we have a valid access token
        guard let accessToken = self.accessToken, isTokenValid(accessToken) else {
            NSLog("No valid access token available. Skipping registration.")
            return
        }

        // Perform registration with new credentials
        TwilioVoiceSDK.register(accessToken: accessToken, deviceToken: credentials.token) { [weak self] error in
            DispatchQueue.main.async {
                if let error = error {
                    NSLog("Registration failed: \(error.localizedDescription)")
                    self?.notifyListeners("registrationFailure", data: ["error": error.localizedDescription])
                } else {
                    NSLog("Successfully registered for VoIP push notifications.")
                    UserDefaults.standard.set(Date(), forKey: kCachedBindingDate)
                    self?.notifyListeners("registrationSuccess", data: nil)
                }
            }
        }
    }

    public func credentialsInvalidated() {
        guard let deviceToken = UserDefaults.standard.data(forKey: kCachedDeviceToken) else { return }

        // Only attempt unregistration if we have an access token
        if let accessToken = self.accessToken {
            TwilioVoiceSDK.unregister(accessToken: accessToken, deviceToken: deviceToken) { error in
                if let error = error {
                    NSLog("An error occurred while unregistering: \(error.localizedDescription)")
                } else {
                    NSLog("Successfully unregistered from VoIP push notifications.")
                }
            }
        }

        UserDefaults.standard.removeObject(forKey: kCachedDeviceToken)
        UserDefaults.standard.removeObject(forKey: kCachedBindingDate)
    }

    public func incomingPushReceived(payload: PKPushPayload) {
        TwilioVoiceSDK.handleNotification(payload.dictionaryPayload, delegate: self, delegateQueue: nil)
    }

    public func incomingPushReceived(payload: PKPushPayload, completion: @escaping () -> Void) {
        TwilioVoiceSDK.handleNotification(payload.dictionaryPayload, delegate: self, delegateQueue: nil)

        if let version = Float(UIDevice.current.systemVersion), version < 13.0 {
            incomingPushCompletionCallback = completion
        }
    }

    private func incomingPushHandled() {
        guard let completion = incomingPushCompletionCallback else { return }
        incomingPushCompletionCallback = nil
        completion()
    }

    // MARK: - CallKit Actions

    private func performStartCallAction(uuid: UUID,
                                        handle: String,
                                        to: String,
                                        isSystemInitiated: Bool,
                                        displayName: String? = nil,
                                        callerId: String? = nil,
                                        completion: @escaping (Bool) -> Void) {
        guard let provider = callKitProvider else {
            completion(false)
            return
        }

        pendingOutgoingCalls[uuid] = PendingOutgoingCall(to: to,
                                                         completion: completion,
                                                         isSystemInitiated: isSystemInitiated,
                                                         displayName: displayName,
                                                         callerId: callerId)

        let handleValue = (displayName?.isEmpty == false ? displayName! : handle)
        let callHandle = CXHandle(type: .generic, value: handleValue)
        let startCallAction = CXStartCallAction(call: uuid, handle: callHandle)
        let transaction = CXTransaction(action: startCallAction)

        callKitCallController.request(transaction) { [weak self] error in
            if let error = error {
                NSLog("StartCallAction transaction request failed: \(error.localizedDescription)")
                self?.pendingOutgoingCalls.removeValue(forKey: uuid)
                completion(false)

                self?.emitOutgoingCallFailed(uuid: uuid,
                                             to: to,
                                             displayName: displayName,
                                             reason: "callkit_request_failed")
                return
            }

            let callUpdate = CXCallUpdate()
            callUpdate.remoteHandle = callHandle
            callUpdate.supportsDTMF = true
            callUpdate.supportsHolding = true
            callUpdate.supportsGrouping = false
            callUpdate.supportsUngrouping = false
            callUpdate.hasVideo = false

            provider.reportCall(with: uuid, updated: callUpdate)
        }
    }

    private func reportIncomingCall(from: String, niceName: String, uuid: UUID) {
        guard let provider = callKitProvider else { return }

        let handleValue = niceName.isEmpty ? from : niceName
        let callHandle = CXHandle(type: .generic, value: handleValue)
        let callUpdate = CXCallUpdate()

        callUpdate.remoteHandle = callHandle
        callUpdate.supportsDTMF = true
        callUpdate.supportsHolding = true
        callUpdate.supportsGrouping = false
        callUpdate.supportsUngrouping = false
        callUpdate.hasVideo = false
        callUpdate.localizedCallerName = niceName

        reportedCallKitUUIDs.insert(uuid)
        provider.reportNewIncomingCall(with: uuid, update: callUpdate) { error in
            if let error = error {
                NSLog("Failed to report incoming call: \(error.localizedDescription)")
            }
        }
    }

    private func performEndCallAction(uuid: UUID) {
        let endCallAction = CXEndCallAction(call: uuid)
        let transaction = CXTransaction(action: endCallAction)

        callKitCallController.request(transaction) { error in
            if let error = error {
                NSLog("EndCallAction transaction request failed: \(error.localizedDescription)")
            }
        }
    }

    private func performVoiceCall(uuid: UUID, to: String, callerId: String?, completionHandler: @escaping (Bool) -> Void) {
        let connectOptions = ConnectOptions(accessToken: accessToken) { builder in
            var params = [twimlParamTo: to]
            if let callerId = callerId, !callerId.isEmpty {
                params[twimlParamCallerId] = callerId
            }
            builder.params = params
            builder.uuid = uuid
        }

        let call = TwilioVoiceSDK.connect(options: connectOptions, delegate: self)
        activeCall = call
        activeCalls[call.uuid!.uuidString] = call
        updateProximityMonitoring()
        callKitCompletionCallback = completionHandler
    }

    private func performAnswerVoiceCall(uuid: UUID, completionHandler: @escaping (Bool) -> Void) {
        guard let callInvite = activeCallInvites[uuid.uuidString] else {
            completionHandler(false)
            return
        }

        let acceptOptions = AcceptOptions(callInvite: callInvite) { builder in
            builder.uuid = callInvite.uuid
        }

        let call = callInvite.accept(options: acceptOptions, delegate: self)
        activeCall = call
        activeCalls[call.uuid!.uuidString] = call
        updateProximityMonitoring()
        callKitCompletionCallback = completionHandler

        activeCallInvites.removeValue(forKey: uuid.uuidString)

        guard #available(iOS 13, *) else {
            incomingPushHandled()
            return
        }
    }

    // MARK: - Ringtone

    private func playRingback() {
        guard let ringtonePath = Bundle.main.path(forResource: "ringtone", ofType: "wav") else { return }
        let ringtoneURL = URL(fileURLWithPath: ringtonePath)

        do {
            ringtonePlayer = try AVAudioPlayer(contentsOf: ringtoneURL)
            ringtonePlayer?.delegate = self
            ringtonePlayer?.numberOfLoops = -1
            ringtonePlayer?.volume = 1.0
            ringtonePlayer?.play()
        } catch {
            NSLog("Failed to initialize audio player")
        }
    }

    private func stopRingback() {
        guard let ringtonePlayer = ringtonePlayer, ringtonePlayer.isPlaying else { return }
        ringtonePlayer.stop()
    }

    private func warningString(_ warning: Call.QualityWarning) -> String {
        switch warning {
        case .highRtt: return "high-rtt"
        case .highJitter: return "high-jitter"
        case .highPacketsLostFraction: return "high-packets-lost-fraction"
        case .lowMos: return "low-mos"
        case .constantAudioInputLevel: return "constant-audio-input-level"
        default: return "unknown-warning-\(warning.rawValue)"
        }
    }
}

// MARK: - NotificationDelegate

extension CapacitorTwilioVoicePlugin: NotificationDelegate {
    public func callInviteReceived(callInvite: CallInvite) {
        UserDefaults.standard.set(Date(), forKey: kCachedBindingDate)

        if callInvite.customParameters?[CapacitorTwilioVoicePlugin.computerOnlyParam] == "1" {
            ignoreComputerOnlyInvite(callInvite)
            return
        }

        let from = (callInvite.from ?? "Unknown").replacingOccurrences(of: "client:", with: "")
        let niceName = callInvite.customParameters?["CapacitorTwilioCallerName"] ?? from
        reportIncomingCall(from: from, niceName: niceName, uuid: callInvite.uuid)
        activeCallInvites[callInvite.uuid.uuidString] = callInvite

        notifyListeners("callInviteReceived", data: [
            "callSid": callInvite.uuid.uuidString,
            "from": from,
            "callerName": niceName,
            "to": callInvite.to,
            "customParams": callInvite.customParameters ?? [:]
        ])
    }

    // iOS ends an app that receives a VoIP push and reports no call, so the
    // computer's ring is reported, then ended once CallKit has it. It is never
    // stored as an invite and never rejected, and the web app never sees it.
    private func ignoreComputerOnlyInvite(_ callInvite: CallInvite) {
        guard let provider = callKitProvider else { return }
        let uuid = callInvite.uuid
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: "Computer")
        update.localizedCallerName = "Moving to your computer"
        update.hasVideo = false
        provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.callKitProvider?.reportCall(with: uuid, endedAt: Date(), reason: .answeredElsewhere)
                var data: [String: Any] = ["kind": "computer-only-ignored"]
                if let sid = self.currentTwilioSid() { data["twilioSid"] = sid }
                self.notifyListeners("audioCallKitEvent", data: data)
            }
        }
    }

    public func cancelledCallInviteReceived(cancelledCallInvite: CancelledCallInvite, error: Error) {
        guard !activeCallInvites.isEmpty else { return }

        let callInvite = activeCallInvites.values.first { invite in
            invite.callSid == cancelledCallInvite.callSid
        }

        if let callInvite = callInvite {
            performEndCallAction(uuid: callInvite.uuid)
            activeCallInvites.removeValue(forKey: callInvite.uuid.uuidString)

            notifyListeners("callInviteCancelled", data: [
                "callSid": callInvite.uuid.uuidString,
                "reason": "remote_cancelled"
            ])
        }
    }
}

// MARK: - CallDelegate

extension CapacitorTwilioVoicePlugin: CallDelegate {
    public func callDidStartRinging(call: Call) {
        notifyListeners("callRinging", data: ["callSid": call.uuid!.uuidString])

        // Ensure audio is routed to earpiece during ringing (not speaker)
        toggleAudioRoute(toSpeaker: false)

        if playCustomRingback {
            playRingback()
        }
    }

    public func callDidConnect(call: Call) {
        // Dec 5 2026: an end flag left by ANOTHER call must not label this one.
        // Only a flag that belongs to a different call is cleared, so an End
        // pressed while this call was still connecting keeps working as before.
        let staleApp = userInitiatedDisconnect && endRequestedFor != call.uuid
        let staleSystem = systemEndRequested && systemEndFor != call.uuid
        if staleApp || staleSystem {
            emitCallKitEvent("end-flag-cleared", uuid: call.uuid,
                             extra: ["staleApp": staleApp, "staleSystem": staleSystem])
            if staleApp { userInitiatedDisconnect = false; endRequestedFor = nil }
            if staleSystem { systemEndRequested = false; systemEndFor = nil }
        }
        if playCustomRingback {
            stopRingback()
        }

        // Tell CallKit our outgoing call is now CONNECTED (Apple:
        // CXProvider.reportOutgoingCall(with:connectedAt:)). Without this the
        // system treats it as still dialing for its whole life. Incoming calls
        // need nothing: fulfilling CXAnswerCallAction marks them connected.
        if let uuid = call.uuid, outgoingAwaitingConnect.remove(uuid) != nil {
            callKitProvider?.reportOutgoingCall(with: uuid, connectedAt: Date())
            emitCallKitEvent("outgoing-connected", uuid: uuid)
        }

        if let completion = callKitCompletionCallback {
            completion(true)
        }

        // Don't force speaker on - maintain current audio routing preference
        // toggleAudioRoute(toSpeaker: true) // Removed - this was forcing speaker on
        updateProximityMonitoring()
        // twilioSid: the CA… id the server knows. callSid stays the CallKit UUID
        // the rest of the plugin API expects. Without it the server could not
        // tell which call a phone meant (Transfer/Park took the newest one).
        notifyListeners("callConnected", data: ["callSid": call.uuid!.uuidString, "twilioSid": call.sid])
        startAudioWatchdog(for: call)
    }

    public func callIsReconnecting(call: Call, error: Error) {
        notifyListeners("callReconnecting", data: [
            "callSid": call.uuid!.uuidString,
            "error": error.localizedDescription
        ])
    }

    public func callDidReconnect(call: Call) {
        updateProximityMonitoring()
        notifyListeners("callReconnected", data: ["callSid": call.uuid!.uuidString])
    }

    public func callDidFailToConnect(call: Call, error: Error) {
        if let completion = callKitCompletionCallback {
            completion(false)
        }

        if let provider = callKitProvider {
            provider.reportCall(with: call.uuid!, endedAt: Date(), reason: CXCallEndedReason.failed)
        }

        callDisconnected(call: call, error: error)
    }

    public func callDidDisconnect(call: Call, error: Error?) {
        if !userInitiatedDisconnect {
            var reason = CXCallEndedReason.remoteEnded
            if error != nil {
                reason = .failed
            }

            if let provider = callKitProvider {
                provider.reportCall(with: call.uuid!, endedAt: Date(), reason: reason)
            }
        }

        callDisconnected(call: call, error: error)
    }

    private func callDisconnected(call: Call, error: Error? = nil) {
        if call == activeCall {
            activeCall = nil
        }

        activeCalls.removeValue(forKey: call.uuid!.uuidString)
        // Pending watchdog checks for THIS call stop; other calls keep theirs.
        if let gone = call.uuid { clearAudioWatchdog(for: gone) }
        // Who ended it: the app's End button, iOS / the system call screen, or
        // the far side / the network (neither of ours asked).
        let endedBy = userInitiatedDisconnect ? "app" : (systemEndRequested ? "system" : "remote-or-network")
        userInitiatedDisconnect = false
        systemEndRequested = false
        endRequestedFor = nil
        systemEndFor = nil
        if let gone = call.uuid { outgoingAwaitingConnect.remove(gone) }
        heldByCallKit = false
        appHoldRequested = false

        if playCustomRingback {
            stopRingback()
        }

        // activeCalls no longer holds this call, so this turns monitoring off
        // whenever it was the last one.
        updateProximityMonitoring()

        notifyListeners("callDisconnected", data: [
            "callSid": call.uuid!.uuidString,
            "twilioSid": call.sid,
            "error": error?.localizedDescription as Any,
            "endedBy": endedBy
        ])
    }

    public func callDidReceiveQualityWarnings(call: Call, currentWarnings: Set<NSNumber>, previousWarnings: Set<NSNumber>) {
        let currentWarningStrings = currentWarnings.map { warningString(Call.QualityWarning(rawValue: $0.uintValue)!) }
        let previousWarningStrings = previousWarnings.map { warningString(Call.QualityWarning(rawValue: $0.uintValue)!) }

        notifyListeners("callQualityWarningsChanged", data: [
            "callSid": call.uuid!.uuidString,
            "currentWarnings": currentWarningStrings,
            "previousWarnings": previousWarningStrings
        ])

        // Silent-call self-heal: a NEW warning (constant audio in or out, in
        // the first minute) asks for a sound reading right now. The warning
        // alone never repairs anything: it also fires in ordinary pauses.
        let newWarnings = currentWarningStrings.filter { !previousWarningStrings.contains($0) }
        if let uuid = call.uuid, let token = watchdogTokens[uuid],
           SilentCallHealPolicy.warningTriggersReading(newWarnings: newWarnings,
                                                       sinceConnect: sinceConnect(uuid)) {
            takeAudioReading(token: token, uuid: uuid, round: -1, trigger: "sdk-warning", completion: nil)
        }
    }
}

// MARK: - Dead-audio watchdog + silent-call self-heal

extension CapacitorTwilioVoicePlugin {
    // The stuck holds seen were 0.7s after connect; a person cannot tap Hold that fast.
    private static let stuckHoldWindow: TimeInterval = 1.5

    func currentTwilioSid() -> String? {
        if let call = activeCall { return call.sid }
        if activeCalls.count == 1 { return activeCalls.first?.value.sid }
        return nil
    }

    func startAudioWatchdog(for call: Call) {
        guard let uuid = call.uuid else { return }
        let token = (watchdogTokens[uuid] ?? 0) + 1
        watchdogTokens[uuid] = token
        healState[uuid] = SilentCallHealPolicy.State()
        activationNudged.remove(uuid)
        healUnholdDeclined.remove(uuid)
        soundAfterNudgeLogged.remove(uuid)
        readingInFlight.remove(uuid)
        healHoldPhase.removeValue(forKey: uuid)
        userHoldSinceHeal.remove(uuid)
        callConnectedAt[uuid] = Date()
        // Step (a): did iOS hand this call its audio within the grace?
        DispatchQueue.main.asyncAfter(deadline: .now() + SilentCallHealPolicy.activationGrace) { [weak self] in
            self?.checkActivation(token: token, uuid: uuid)
        }
        scheduleAudioWatchdogCheck(token: token, uuid: uuid, round: 0)
    }

    func clearAudioWatchdog(for uuid: UUID) {
        watchdogTokens.removeValue(forKey: uuid)
        healState.removeValue(forKey: uuid)
        activationNudged.remove(uuid)
        healUnholdDeclined.remove(uuid)
        soundAfterNudgeLogged.remove(uuid)
        readingInFlight.remove(uuid)
        healHoldPhase.removeValue(forKey: uuid)
        userHoldSinceHeal.remove(uuid)
        callConnectedAt.removeValue(forKey: uuid)
        callKitHoldAt.removeValue(forKey: uuid)
        answerRequestedAt.removeValue(forKey: uuid)
    }

    private func sinceConnect(_ uuid: UUID) -> TimeInterval {
        guard let at = callConnectedAt[uuid] else { return 0 }
        return Date().timeIntervalSince(at)
    }

    private func scheduleAudioWatchdogCheck(token: Int, uuid: UUID, round: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + SilentCallHealPolicy.readingInterval) { [weak self] in
            self?.runAudioWatchdogCheck(token: token, uuid: uuid, round: round)
        }
    }

    // The call this check belongs to, only while it is still that same live call.
    private func liveWatchdogCall(token: Int, uuid: UUID) -> Call? {
        guard watchdogTokens[uuid] == token,
              let call = activeCalls[uuid.uuidString],
              call.state == .connected else { return nil }
        return call
    }

    // A hold the STAFFER chose (not our own heal hold).
    private func userHeld(_ call: Call, _ uuid: UUID) -> Bool {
        call.isOnHold && healHoldPhase[uuid] == nil
    }

    private func runAudioWatchdogCheck(token: Int, uuid: UUID, round: Int) {
        guard let call = liveWatchdogCall(token: token, uuid: uuid) else { return }
        let keepGoing = { [weak self] in
            guard let self = self else { return }
            let reported = self.healState[uuid]?.reported ?? false
            guard self.liveWatchdogCall(token: token, uuid: uuid) != nil,
                  SilentCallHealPolicy.keepReading(sinceConnect: self.sinceConnect(uuid), callLive: true, reported: reported)
            else { return }
            self.scheduleAudioWatchdogCheck(token: token, uuid: uuid, round: round + 1)
        }

        if userHeld(call, uuid) {
            // A hold the staffer chose is never touched (heldByCallKit is false
            // for the app's own button; the time window excludes a person
            // tapping Hold on the iOS screen). Only a hold iOS imposed right at
            // connect is the stuck-hold failure.
            if heldByCallKit, let holdAt = callKitHoldAt[uuid] {
                let connectedAt = callConnectedAt[uuid] ?? holdAt
                if holdAt.timeIntervalSince(connectedAt) <= CapacitorTwilioVoicePlugin.stuckHoldWindow {
                    releaseStuckCallKitHold(callUUID: uuid, round: round)
                }
            }
            keepGoing()
            return
        }
        takeAudioReading(token: token, uuid: uuid, round: round, trigger: "watchdog", completion: keepGoing)
    }

    // Step (a): connected, and CallKit never activated the audio within the
    // grace. Re-assert the session's category and mode and switch the audio
    // device off and on: the same thing the "audio device change" did on the
    // 2:14 PM call that worked. Logged FIRST so the server learns of the risk
    // while a transfer's hand-off is still undecided.
    private func checkActivation(token: Int, uuid: UUID) {
        guard let call = liveWatchdogCall(token: token, uuid: uuid),
              SilentCallHealPolicy.needsActivationNudge(sinceConnect: sinceConnect(uuid),
                                                        sessionActive: audioSessionActive,
                                                        alreadyNudged: activationNudged.contains(uuid),
                                                        callLive: true),
              !userHeld(call, uuid) else { return }
        activationNudged.insert(uuid)
        var data: [String: Any] = ["callSid": uuid.uuidString, "twilioSid": call.sid,
                                   "action": "activation-nudge", "phase": "observed",
                                   "sessionActive": audioSessionActive,
                                   "audioEnabled": audioDevice.isEnabled,
                                   "lifecycleGeneration": audioLifecycleGeneration]
        data.merge(reassertSessionCategory()) { _, new in new }
        toggleAudioDevice(token: token, uuid: uuid)
        data.merge(audioFacts(for: uuid)) { old, _ in old }
        notifyListeners("audioWatchdog", data: data)
    }

    // Category + mode, set even when they already read right: on a call that
    // iOS never activated, re-asserting them is part of what wakes the route.
    private func reassertSessionCategory() -> [String: Any] {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord,
                                                            mode: .voiceChat,
                                                            options: [.allowBluetooth, .allowBluetoothA2DP, .allowAirPlay])
            return ["categoryResult": "ok"]
        } catch {
            return ["categoryResult": "refused",
                    "errorDomain": String((error as NSError).domain.prefix(96)),
                    "errorCode": (error as NSError).code]
        }
    }

    // Stop and restart the audio graph, then re-apply the speaker choice the
    // staffer made. Mute is a separate switch on the call and is never touched.
    private func toggleAudioDevice(token: Int, uuid: UUID) {
        markRepairInProgress()
        audioDevice.isEnabled = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self,
                  let call = self.liveWatchdogCall(token: token, uuid: uuid),
                  !self.userHeld(call, uuid) else { return }
            self.audioDevice.isEnabled = true
            // The CURRENT choice, read now: the staffer may have changed the
            // route (iPhone call screen, Control Center) since the repair began.
            self.toggleAudioRoute(toSpeaker: self.lastSpeakerChoice)
        }
    }

    // Route changes during a repair (and just after) are ours, not the
    // staffer's choosing; they never overwrite the speaker choice.
    private func markRepairInProgress() {
        repairQuietUntil = Date().addingTimeInterval(SilentCallHealPolicy.repairRouteQuiet)
    }

    // One reading of the call's sound, then the policy's decision carried out.
    // Readings never overlap for one call (a warning and a timer can coincide).
    private func takeAudioReading(token: Int, uuid: UUID, round: Int, trigger: String, completion: (() -> Void)?) {
        guard let call = liveWatchdogCall(token: token, uuid: uuid), !readingInFlight.contains(uuid) else {
            completion?()
            return
        }
        readingInFlight.insert(uuid)
        call.getStats { [weak self] reports in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.readingInFlight.remove(uuid)
                guard let live = self.liveWatchdogCall(token: token, uuid: uuid) else { return }
                let local = reports.flatMap { $0.localAudioTrackStats }
                let remote = reports.flatMap { $0.remoteAudioTrackStats }
                let reading = SilentCallHealPolicy.Reading(
                    micLevel: local.map { Int($0.audioLevel) }.max() ?? -1,
                    speakerLevel: remote.map { Int($0.audioLevel) }.max() ?? -1,
                    packetsIn: remote.reduce(0) { $0 + Int($1.packetsReceived) },
                    packetsSent: local.reduce(0) { $0 + Int($1.packetsSent) })
                let ctx = SilentCallHealPolicy.Context(
                    sinceConnect: self.sinceConnect(uuid), callLive: true,
                    muted: live.isMuted, held: self.userHeld(live, uuid),
                    otherLiveCall: self.callObserver.calls.contains { $0.uuid != uuid && !$0.hasEnded })
                let before = self.healState[uuid] ?? SilentCallHealPolicy.State()
                let after = SilentCallHealPolicy.observe(reading, ctx, before)
                self.healState[uuid] = after
                let decision = SilentCallHealPolicy.decide(reading, ctx, after)
                let deadNow = SilentCallHealPolicy.isDead(reading, muted: ctx.muted, held: ctx.held)

                var data: [String: Any] = [
                    "callSid": uuid.uuidString, "twilioSid": live.sid,
                    "round": max(round, 0), "trigger": trigger,
                    "micLevel": reading.micLevel, "speakerLevel": reading.speakerLevel,
                    "packetsIn": reading.packetsIn, "packetsSent": reading.packetsSent,
                    "sessionActive": self.audioSessionActive, "audioEnabled": self.audioDevice.isEnabled,
                    "lifecycleGeneration": self.audioLifecycleGeneration,
                    "tries": before.tries, "phase": "observed"
                ]
                data.merge(self.audioRecoveryCounts(for: uuid)) { _, new in new }
                var log = round == 0 || deadNow || trigger == "recheck"
                switch decision {
                case .attempt(let step):
                    data["action"] = "heal-step"
                    data["step"] = step.rawValue
                    data.merge(self.runHealStep(step, token: token, uuid: uuid)) { _, new in new }
                    log = true
                case .reportNoSound:
                    data["action"] = "no-sound-reported"
                    self.healState[uuid]?.reported = true
                    log = true
                case .none(let reason):
                    data["reason"] = reason
                    if reason == "sound-ok", self.activationNudged.contains(uuid),
                       !self.soundAfterNudgeLogged.contains(uuid) {
                        self.soundAfterNudgeLogged.insert(uuid)
                        log = true
                    }
                    switch reason {
                    case "sound-ok": data["action"] = "audio-observed"
                    case "waiting-for-stats": data["action"] = "waiting-for-stats"
                    case "watching": data["action"] = "watching"
                    default: data["action"] = "deferred-other-state"
                    }
                }
                if log {
                    data.merge(self.audioFacts(for: uuid)) { old, _ in old }
                    self.notifyListeners("audioWatchdog", data: data)
                }
                completion?()
            }
        }
    }

    // Carry out one repair try. Every try is counted BEFORE it runs, so a try
    // that throws or is refused still uses up its turn (at most maxTries).
    // Returns the try's own result for the log; the sound is read again after
    // recheckAfterTry and the policy decides what comes next.
    private func runHealStep(_ step: SilentCallHealPolicy.Step, token: Int, uuid: UUID) -> [String: Any] {
        let st = SilentCallHealPolicy.afterTry(healState[uuid] ?? SilentCallHealPolicy.State())
        healState[uuid] = st
        markRepairInProgress()
        var out: [String: Any] = ["try": st.tries]
        switch step {
        case .deviceToggle:
            out.merge(reassertSessionCategory()) { _, new in new }
            toggleAudioDevice(token: token, uuid: uuid)
            out["result"] = "requested"
        case .sessionActivate:
            // Session re-activation while CallKit owns the call. iOS may refuse
            // it; a refusal is logged and the ladder moves on to the CallKit
            // hold, which is how CallKit itself hands the audio back.
            let r = restartCallAudio(token: token, uuid: uuid)
            out.merge(r) { _, new in new }
            out["result"] = (r["action"] as? String) == "activation-failed" ? "refused" : "requested"
            out["action"] = "heal-step"
        case .holdUnhold:
            out["result"] = healHoldThenUnhold(token: token, uuid: uuid)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + SilentCallHealPolicy.recheckAfterTry) { [weak self] in
            guard let self = self, self.liveWatchdogCall(token: token, uuid: uuid) != nil else { return }
            self.healState[uuid]?.inFlight = false
            self.takeAudioReading(token: token, uuid: uuid, round: -1, trigger: "recheck", completion: nil)
        }
        return out
    }

    // Step 3: a CallKit hold, then unhold. Lifting a CallKit hold is the other
    // path on which iOS hands a call its audio. Never on a call already held,
    // and our unhold is skipped if the staffer put the call on hold meanwhile.
    private func healHoldThenUnhold(token: Int, uuid: UUID) -> String {
        guard let call = liveWatchdogCall(token: token, uuid: uuid), !call.isOnHold else { return "skipped-held" }
        healHoldPhase[uuid] = .holding
        userHoldSinceHeal.remove(uuid)
        let hold = CXTransaction(action: CXSetHeldCallAction(call: uuid, onHold: true))
        callKitCallController.request(hold) { [weak self] error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let error = error {
                    self.healHoldPhase.removeValue(forKey: uuid)
                    self.emitHealHoldResult(uuid: uuid, result: "hold-refused", error: error)
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + SilentCallHealPolicy.holdDwell) { [weak self] in
                    self?.liftHealHold(token: token, uuid: uuid)
                }
            }
        }
        return "requested"
    }

    private func liftHealHold(token: Int, uuid: UUID) {
        let live = liveWatchdogCall(token: token, uuid: uuid)
        guard SilentCallHealPolicy.mayLiftHealHold(heldNow: live?.isOnHold ?? false,
                                                   userHoldSinceHeal: userHoldSinceHeal.contains(uuid),
                                                   callLive: live != nil) else {
            let keptUserHold = userHoldSinceHeal.contains(uuid)
            healHoldPhase.removeValue(forKey: uuid)
            userHoldSinceHeal.remove(uuid)
            if live != nil { emitHealHoldResult(uuid: uuid, result: keptUserHold ? "kept-user-hold" : "not-held", error: nil) }
            return
        }
        healHoldPhase[uuid] = .unholding
        let unhold = CXTransaction(action: CXSetHeldCallAction(call: uuid, onHold: false))
        callKitCallController.request(unhold) { [weak self] error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                // Turned down for the staffer's own hold: already handled.
                if self.healUnholdDeclined.remove(uuid) != nil { return }
                guard let error = error else { return }
                self.healHoldPhase.removeValue(forKey: uuid)
                // The call is still held: the app's Hold button must say so.
                self.notifyListeners("callHoldChanged", data: ["callSid": uuid.uuidString, "onHold": true, "byApp": false])
                self.emitHealHoldResult(uuid: uuid, result: "unhold-refused", error: error)
                // The ladder cannot go on from a hold it could not lift: say
                // "no sound" now, so the staffer and the server know at once.
                guard self.liveWatchdogCall(token: token, uuid: uuid) != nil,
                      self.healState[uuid]?.reported == false,
                      self.healState[uuid]?.healed == false else { return }
                self.healState[uuid]?.reported = true
                var data: [String: Any] = ["callSid": uuid.uuidString, "action": "no-sound-reported",
                                           "reason": "unhold-refused", "phase": "callback",
                                           "tries": self.healState[uuid]?.tries ?? 0]
                if let sid = self.activeCalls[uuid.uuidString]?.sid { data["twilioSid"] = sid }
                self.notifyListeners("audioWatchdog", data: data)
            }
        }
    }

    private func emitHealHoldResult(uuid: UUID, result: String, error: Error?) {
        var data: [String: Any] = ["callSid": uuid.uuidString, "action": "heal-step",
                                   "step": SilentCallHealPolicy.Step.holdUnhold.rawValue,
                                   "result": result, "phase": "callback"]
        if let sid = activeCalls[uuid.uuidString]?.sid { data["twilioSid"] = sid }
        if let error = error as NSError? {
            data["errorDomain"] = String(error.domain.prefix(96))
            data["errorCode"] = error.code
        }
        notifyListeners("audioWatchdog", data: data)
    }
    // Turn the call's audio back on: make sure the session is active (CallKit
    // normally does this in didActivate; on a dead call it never did), then stop
    // and restart the audio graph and re-apply the staffer's speaker choice.
    private func audioRecoveryCounts(for uuid: UUID) -> [String: Any] {
        let others = callObserver.calls.filter { $0.uuid != uuid && !$0.hasEnded }
        let own = others.filter { reportedCallKitUUIDs.contains($0.uuid) }.count
        let pluginUUIDs = Set(activeCalls.values.filter { $0.state != .disconnected }.compactMap { $0.uuid })
            .union(activeCallInvites.values.compactMap { $0.uuid })
            .union(pendingOutgoingCalls.keys)
        return ["otherOwnCalls": own, "otherExternalCalls": others.count - own,
                "otherLiveCalls": others.count,
                "otherPluginCalls": pluginUUIDs.filter { $0 != uuid }.count]
    }

    // MARK: E-017 diagnostics (structural only: Apple constant names, booleans,
    // counts and milliseconds; never a number, a name or a call id).

    private func pluginKnownUUIDs() -> Set<UUID> {
        Set(activeCalls.values.filter { $0.state != .disconnected }.compactMap { $0.uuid })
            .union(activeCallInvites.values.map { $0.uuid })
            .union(pendingOutgoingCalls.keys)
    }

    private func currentCallUUID() -> UUID? {
        if let uuid = activeCall?.uuid { return uuid }
        if activeCalls.count == 1 { return activeCalls.first?.value.uuid }
        return nil
    }

    // iOS's own call list: ours vs other apps', connected, held, ended.
    private func callListSnapshot(current: UUID?) -> [[String: Any]] {
        let known = pluginKnownUUIDs()
        return callObserver.calls.prefix(8).map { c -> [String: Any] in
            ["mine": reportedCallKitUUIDs.contains(c.uuid),
             "current": c.uuid == current,
             "known": known.contains(c.uuid),
             "connected": c.hasConnected,
             "onHold": c.isOnHold,
             "outgoing": c.isOutgoing,
             "ended": c.hasEnded]
        }
    }

    // The audio session right now. Port TYPES only: port names can carry a
    // person's name ("Evelise's AirPods").
    private func audioSessionSnapshot() -> [String: Any] {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        return ["category": session.category.rawValue,
                "mode": session.mode.rawValue,
                "outputs": route.outputs.prefix(4).map { $0.portType.rawValue },
                "inputs": route.inputs.prefix(4).map { $0.portType.rawValue },
                "otherAudioPlaying": session.isOtherAudioPlaying,
                "secondarySilenced": session.secondaryAudioShouldBeSilencedHint]
    }

    // Milliseconds since this call's answer / connect / iOS-imposed hold, and
    // since CallKit last switched the sound on or off.
    private func callTimings(for uuid: UUID?) -> [String: Any] {
        let now = Date()
        var t: [String: Any] = [:]
        func put(_ key: String, _ when: Date?) {
            guard let when = when else { return }
            let ms = (now.timeIntervalSince(when) * 1000).rounded()
            t[key] = Int(max(-600_000, min(86_400_000, ms)))
        }
        if let uuid = uuid {
            put("msSinceAnswer", answerRequestedAt[uuid])
            put("msSinceConnect", callConnectedAt[uuid])
            put("msSinceHold", callKitHoldAt[uuid])
        }
        put("msSinceActivate", lastAudioActivateAt)
        put("msSinceDeactivate", lastAudioDeactivateAt)
        return t
    }

    private func audioFacts(for uuid: UUID?) -> [String: Any] {
        var facts = callTimings(for: uuid)
        facts["calls"] = callListSnapshot(current: uuid)
        facts["session"] = audioSessionSnapshot()
        return facts
    }

    private func emitCallKitEvent(_ kind: String, uuid: UUID?, extra: [String: Any] = [:]) {
        var data = audioFacts(for: uuid)
        data["kind"] = kind
        data["lifecycleGeneration"] = audioLifecycleGeneration
        if let uuid = uuid, let sid = activeCalls[uuid.uuidString]?.sid ?? activeCallInvites[uuid.uuidString]?.callSid {
            data["twilioSid"] = sid
        } else if let sid = currentTwilioSid() {
            data["twilioSid"] = sid
        }
        data.merge(extra) { _, new in new }
        notifyListeners("audioCallKitEvent", data: data)
    }

    // E-017 recovery: before answering, end any call of OURS that iOS still
    // lists as live but this plugin no longer tracks (a call that ended in
    // Twilio and never in CallKit). iOS gives the sound to such a call instead
    // of the new one. Another app's call (cell, FaceTime, WhatsApp) is never
    // touched, and nothing this plugin is tracking is touched either.
    private func endStaleOwnCalls(except keep: UUID) -> Int {
        let known = pluginKnownUUIDs()
        let stale = callObserver.calls.filter { c in
            c.uuid != keep && !c.hasEnded
                && reportedCallKitUUIDs.contains(c.uuid)
                && !known.contains(c.uuid)
        }
        for c in stale {
            callKitProvider?.reportCall(with: c.uuid, endedAt: Date(), reason: .failed)
        }
        return stale.count
    }

    private func restartCallAudio(token: Int, uuid: UUID) -> [String: Any] {
        let session = AVAudioSession.sharedInstance()
        var phase = "set-category"
        do {
            if session.category != .playAndRecord || session.mode != .voiceChat {
                try session.setCategory(.playAndRecord,
                                        mode: .voiceChat,
                                        options: [.allowBluetooth, .allowBluetoothA2DP, .allowAirPlay])
            }
            phase = "set-active"
            try session.setActive(true)
            audioSessionActive = true
        } catch {
            // Proven safety boundary: a refused activation never toggles the graph.
            return AudioRecoveryFailure(phase: phase, error: error as NSError).diagnostic
        }
        markRepairInProgress()
        audioDevice.isEnabled = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            // Only the same call, still live and not on hold, gets its audio back.
            guard let self = self,
                  let call = self.liveWatchdogCall(token: token, uuid: uuid),
                  !call.isOnHold else { return }
            self.audioDevice.isEnabled = true
            self.toggleAudioRoute(toSpeaker: self.lastSpeakerChoice)
        }
        // An accepted request is not proof of audible two-way audio.
        return ["action": "restart-requested", "phase": "activation-accepted"]
    }

    // iOS held our call right at connect (it does that when it believes another
    // call is live). If the only other live call is a stale one of OURS, end it;
    // if nothing else is live, lift the hold. A real call is never touched.
    private func releaseStuckCallKitHold(callUUID: UUID, round: Int) {
        let others = callObserver.calls.filter { $0.uuid != callUUID && !$0.hasEnded }
        let ghosts = others.filter { other in
            reportedCallKitUUIDs.contains(other.uuid)
                && activeCalls[other.uuid.uuidString] == nil
                && activeCallInvites[other.uuid.uuidString] == nil
                && pendingOutgoingCalls[other.uuid] == nil
        }
        for ghost in ghosts {
            callKitProvider?.reportCall(with: ghost.uuid, endedAt: Date(), reason: .failed)
        }
        let realOthers = others.count - ghosts.count
        var data: [String: Any] = [
            "callSid": callUUID.uuidString,
            "round": round,
            "action": realOthers > 0 ? "hold-kept-other-call" : "release-hold",
            "staleCallsEnded": ghosts.count,
            "otherLiveCalls": realOthers
        ]
        if let sid = activeCalls[callUUID.uuidString]?.sid { data["twilioSid"] = sid }
        data.merge(audioFacts(for: callUUID)) { old, _ in old }
        notifyListeners("audioWatchdog", data: data)
        guard realOthers == 0 else { return }
        // Released once; a second release is never attempted for the same hold.
        callKitHoldAt.removeValue(forKey: callUUID)
        let transaction = CXTransaction(action: CXSetHeldCallAction(call: callUUID, onHold: false))
        callKitCallController.request(transaction) { error in
            if let error = error {
                NSLog("Audio watchdog: unhold failed: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - CXProviderDelegate

extension CapacitorTwilioVoicePlugin: CXProviderDelegate {
    public func providerDidReset(_ provider: CXProvider) {
        audioLifecycleGeneration &+= 1
        audioDevice.isEnabled = false
        audioSessionActive = false
        lastAudioDeactivateAt = Date()
        emitCallKitEvent("reset", uuid: currentCallUUID())
        notifyListeners("audioSessionChanged", data: (["state": "reset", "hasActiveCall": !activeCalls.isEmpty, "lifecycleGeneration": audioLifecycleGeneration, "phase": "callback", "twilioSid": currentTwilioSid() as Any] as [String: Any]).merging(callTimings(for: currentCallUUID())) { old, _ in old })
        // CallKit has torn everything down; nothing is at anyone's ear.
        updateProximityMonitoring()
    }

    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        audioLifecycleGeneration &+= 1
        // The one place audio genuinely comes back after an interruption. Upstream
        // PR #66 removed the old emitter along with the .shouldResume branch, which
        // left `audioSessionResumed` declared, listened for, and never fired.
        notifyListeners("audioSessionResumed", data: nil)
        NSLog("CallKit activated audio session")

        do {
            try audioSession.setCategory(.playAndRecord,
                                         mode: .voiceChat,
                                         options: [.allowBluetooth, .allowBluetoothA2DP, .allowAirPlay])
        } catch {
            NSLog("Failed to configure audio session during activation: \(error.localizedDescription)")
        }

        audioDevice.isEnabled = true
        audioSessionActive = true
        lastAudioActivateAt = Date()
        emitCallKitEvent("activated", uuid: currentCallUUID())
        NSLog("Audio device enabled after CallKit activation")
        // Logged so a silent call shows whether iOS ever handed us the audio.
        notifyListeners("audioSessionChanged", data: (["state": "activated", "hasActiveCall": !activeCalls.isEmpty, "lifecycleGeneration": audioLifecycleGeneration, "phase": "callback", "twilioSid": currentTwilioSid() as Any] as [String: Any]).merging(callTimings(for: currentCallUUID())) { old, _ in old })
    }

    public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        audioLifecycleGeneration &+= 1
        audioDevice.isEnabled = false
        audioSessionActive = false
        lastAudioDeactivateAt = Date()
        emitCallKitEvent("deactivated", uuid: currentCallUUID())
        notifyListeners("audioSessionChanged", data: (["state": "deactivated", "hasActiveCall": !activeCalls.isEmpty, "lifecycleGeneration": audioLifecycleGeneration, "phase": "callback", "twilioSid": currentTwilioSid() as Any] as [String: Any]).merging(callTimings(for: currentCallUUID())) { old, _ in old })
    }

    public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        let uuid = action.callUUID
        reportedCallKitUUIDs.insert(uuid)
        let handleValue = action.handle.value

        var pendingCall = pendingOutgoingCalls[uuid]
        if pendingCall == nil {
            let fallback = PendingOutgoingCall(to: handleValue,
                                               completion: { _ in },
                                               isSystemInitiated: true,
                                               displayName: nil,
                                               callerId: nil)
            pendingOutgoingCalls[uuid] = fallback
            pendingCall = fallback
        }

        guard let callDetails = pendingCall else {
            provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
            emitOutgoingCallFailed(uuid: uuid,
                                   to: handleValue,
                                   displayName: nil,
                                   reason: "no_call_details")
            action.fail()
            return
        }

        let to = callDetails.to
        let source = callDetails.isSystemInitiated ? "system" : "app"

        var initiatedData: [String: Any] = [
            "callSid": uuid.uuidString,
            "to": to,
            "source": source
        ]

        if let displayName = callDetails.displayName {
            initiatedData["displayName"] = displayName
        }

        notifyListeners("outgoingCallInitiated", data: initiatedData)

        guard let accessToken = accessToken, isTokenValid(accessToken) else {
            pendingOutgoingCalls.removeValue(forKey: uuid)
            provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
            callDetails.completion(false)
            emitOutgoingCallFailed(uuid: uuid,
                                   to: to,
                                   displayName: callDetails.displayName,
                                   reason: "missing_access_token")
            action.fail()
            return
        }

        provider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
        outgoingAwaitingConnect.insert(uuid)

        performVoiceCall(uuid: uuid, to: to, callerId: callDetails.callerId) { [weak self] success in
            callDetails.completion(success)
            if !success {
                self?.emitOutgoingCallFailed(uuid: uuid,
                                             to: to,
                                             displayName: callDetails.displayName,
                                             reason: "connection_failed")
            }
        }

        pendingOutgoingCalls.removeValue(forKey: uuid)
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        // E-017: the state iOS is in at the moment of answer, then clear any
        // stale call of ours so iOS gives the sound to THIS call.
        let callsBefore = callListSnapshot(current: action.callUUID)
        let staleEnded = endStaleOwnCalls(except: action.callUUID)
        answerRequestedAt[action.callUUID] = Date()
        emitCallKitEvent("answer", uuid: action.callUUID, extra: ["calls": callsBefore, "staleCallsEnded": staleEnded])
        performAnswerVoiceCall(uuid: action.callUUID) { _ in
            // Call completion is handled in the delegate methods
        }
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        if let invite = activeCallInvites[action.callUUID.uuidString] {
            invite.reject()
            activeCallInvites.removeValue(forKey: action.callUUID.uuidString)

            notifyListeners("callInviteCancelled", data: [
                "callSid": action.callUUID.uuidString,
                "reason": "user_declined"
            ])
        } else if let call = activeCalls[action.callUUID.uuidString] {
            // Not started by endCall() from the app: iOS itself (or the user on
            // the system call screen / a headset button) asked to end it.
            // Logged BEFORE the disconnect (Dec 5 2026): byApp is true only when
            // our own endCall() asked to end THIS call; endFlag is the raw flag,
            // so a leftover flag from another call shows as endFlag && !byApp.
            // A car, Bluetooth, side-button or system-screen hang-up = byApp false.
            emitCallKitEvent("end-requested", uuid: action.callUUID,
                             extra: ["byApp": endRequestedFor == action.callUUID,
                                     "endFlag": userInitiatedDisconnect])
            if !userInitiatedDisconnect {
                systemEndRequested = true
                systemEndFor = action.callUUID
            }
            call.disconnect()
        }
        action.fulfill()
    }

    // Dec 2 2026: a key pressed on Apple's own call screen (lock screen, CarPlay)
    // arrives here. With no handler the press was dropped without a word.
    // Dec 24 2026: fulfilled only when it was handed to a connected call, on the
    // call iOS named (never "the other one" when two are up). Both outcomes are
    // reported to the app, never with the digit (it can be a PIN).
    public func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        let call = activeCalls[action.callUUID.uuidString]
        let onHold = call?.isOnHold ?? false
        if let refusal = sendKeypadDigits(action.digits, on: call) {
            action.fail()
            emitCallKitEvent("keypad-not-sent", uuid: action.callUUID, extra: ["reason": refusal.rawValue, "onHold": onHold])
        } else {
            action.fulfill()
            emitCallKitEvent("keypad-sent", uuid: action.callUUID, extra: ["onHold": onHold])
        }
    }

    public func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        if let call = activeCalls[action.callUUID.uuidString] {
            let uuid = action.callUUID
            // Our own self-heal hold/unhold (step 3): the call's state follows
            // it, but the app is not told of a hold that lasts under a second,
            // and it is never mistaken for a hold iOS imposed.
            let phase = healHoldPhase[uuid]
            let byHeal = (phase == .holding && action.isOnHold) || (phase == .unholding && !action.isOnHold)
            if byHeal, !action.isOnHold, userHoldSinceHeal.contains(uuid) {
                // The staffer held the call after we asked to lift our hold:
                // theirs wins, the call stays held and the app is told so.
                healHoldPhase.removeValue(forKey: uuid)
                userHoldSinceHeal.remove(uuid)
                healUnholdDeclined.insert(uuid)
                action.fail()
                notifyListeners("callHoldChanged", data: ["callSid": uuid.uuidString, "onHold": true, "byApp": true])
                emitHealHoldResult(uuid: uuid, result: "kept-user-hold", error: nil)
                return
            }
            if byHeal {
                if action.isOnHold { healHoldPhase[uuid] = .held } else { healHoldPhase.removeValue(forKey: uuid) }
                call.isOnHold = action.isOnHold
                if !call.isOnHold {
                    audioDevice.isEnabled = true
                    toggleAudioRoute(toSpeaker: lastSpeakerChoice)
                    activeCall = call
                }
                action.fulfill()
                emitCallKitEvent(action.isOnHold ? "hold" : "unhold", uuid: uuid,
                                 extra: ["onHold": action.isOnHold, "byApp": true, "byHeal": true])
                return
            }
            // Anyone else holding the call while a heal hold is in flight wins.
            if phase != nil, action.isOnHold { userHoldSinceHeal.insert(uuid) }
            let byApp = appHoldRequested
            appHoldRequested = false
            // Only a hold iOS imposed on a call that was NOT already held may be
            // lifted automatically later. A call the staffer held first, then
            // "Hold & Accept" on a cell call, must stay held when that call ends.
            let wasHeld = call.isOnHold
            heldByCallKit = action.isOnHold && !byApp && !wasHeld
            if heldByCallKit {
                callKitHoldAt[action.callUUID] = Date()
            } else if !action.isOnHold {
                callKitHoldAt.removeValue(forKey: action.callUUID)
            }
            call.isOnHold = action.isOnHold
            if !call.isOnHold {
                audioDevice.isEnabled = true
                activeCall = call
            }
            action.fulfill()
            emitCallKitEvent(action.isOnHold ? "hold" : "unhold", uuid: action.callUUID,
                             extra: ["onHold": action.isOnHold, "byApp": byApp])
            // The one place hold changes, whoever asked (app button, iOS for a
            // second call, the system call screen): the app's button follows it.
            notifyListeners("callHoldChanged", data: ["callSid": action.callUUID.uuidString, "onHold": action.isOnHold, "byApp": byApp])
        } else {
            appHoldRequested = false
            action.fail()
        }
    }

    public func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        if let call = activeCalls[action.callUUID.uuidString] {
            call.isMuted = action.isMuted
            action.fulfill()
            // Whoever muted (app, system call screen, AirPods, Watch), the app's
            // Mute button follows the call's real state.
            notifyListeners("callMuteChanged", data: ["callSid": action.callUUID.uuidString, "muted": action.isMuted])
        } else {
            action.fail()
        }
    }

    public func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        NSLog("Provider timed out performing action: \(action)")
    }
}


// MARK: - CXCallObserverDelegate

extension CapacitorTwilioVoicePlugin: CXCallObserverDelegate {
    public func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        guard let voipCall = getActiveCall(),
              let voipCallUuid = voipCall.uuid,
              activeCalls[voipCallUuid.uuidString] != nil,
              call.hasEnded,
              call.uuid != voipCallUuid,
              callObserver.calls.count == 1,
              voipCall.isOnHold,
              // Only undo a hold CallKit imposed. A staffer who tapped Hold
              // must stay on hold — releasing it would put a client back
              // through while they believe the line is parked.
              heldByCallKit,
              callObserver.calls.first?.uuid == voipCallUuid else {
            return
        }

        NSLog("External call ended, scheduling VoIP call unhold")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self,
                  let call = self.getActiveCall(),
                  call.isOnHold,
                  let uuid = call.uuid else {
                return
            }

            let unholdAction = CXSetHeldCallAction(call: uuid, onHold: false)
            let transaction = CXTransaction(action: unholdAction)

            self.callKitCallController.request(transaction) { error in
                if let error = error {
                    NSLog("Failed to unhold VoIP call after external call ended: \(error.localizedDescription)")
                } else {
                    self.heldByCallKit = false
                    NSLog("Successfully unheld VoIP call after external call ended")
                }
            }
        }
    }
}

// MARK: - AVAudioPlayerDelegate

extension CapacitorTwilioVoicePlugin: AVAudioPlayerDelegate {
    public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        NSLog("Audio player finished playing successfully: \(flag)")
    }

    public func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        if let error = error {
            NSLog("Audio player decode error: \(error.localizedDescription)")
        }
    }

    @objc func getPluginVersion(_ call: CAPPluginCall) {
        call.resolve(["version": self.pluginVersion])
    }

    /// E-017: what this native build can do, so the app only offers a feature
    /// the installed build really has. Older builds have no such method, the
    /// call rejects, and the app treats every capability as missing.
    /// `moveToComputer`: an invite carrying SaveYaComputerOnly=1 is reported to
    /// CallKit and ended at once, never stored and never rejected, so the
    /// staffer's computer keeps ringing.
    @objc func getCapabilities(_ call: CAPPluginCall) {
        call.resolve(["moveToComputer": true])
    }

}
