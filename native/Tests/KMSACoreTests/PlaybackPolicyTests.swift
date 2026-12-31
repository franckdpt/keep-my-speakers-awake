import Foundation
import CoreAudio
import IOKit.audio
import KMSACore

private var checkCount = 0
private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #file, line: UInt = #line) {
    checkCount += 1
    guard actual == expected else { fatalError("Expected \(expected), got \(actual)", file: file, line: line) }
}
private func expectNil<T>(_ actual: T?, file: StaticString = #file, line: UInt = #line) {
    checkCount += 1
    guard actual == nil else { fatalError("Expected nil, got \(String(describing: actual))", file: file, line: line) }
}

final class PlaybackPolicyTests {
    func block(enabled: Bool = true, test: Bool = false, session: Bool = true, screen: Bool = true,
               output: String? = "external-a", filter: OutputFilter = OutputFilter(), smart: Bool = true,
               known: Bool = true, busy: Bool = false,
               capture: CaptureState = .clear,
               idle: TimeInterval? = 0,
               trigger: PlaybackTrigger? = nil) -> PlaybackBlock? {
        PlaybackPolicy.block(enabled: enabled, trigger: trigger ?? (test ? .manualTest : .automatic), sessionAvailable: session, screenAvailable: screen,
                             externalOutputUID: output, outputFilter: filter, smartMode: smart,
                             activityKnown: known, audioBusy: busy,
                             captureState: capture, idleSeconds: idle)
    }

    func testAudioKeepsAutomaticSignalsEligible() {
        for screen in [true, false] {
            for idle: TimeInterval? in [0, 3600, nil, .nan] {
                expectNil(block(screen: screen, busy: true, idle: idle))
                expectEqual(block(screen: screen, busy: true, capture: .microphone, idle: idle), .microphoneInUse)
                expectEqual(block(screen: screen, busy: true, capture: .unknown, idle: idle), .unknownCapture)
                expectEqual(block(session: false, screen: screen, busy: true, idle: idle), .unavailableSession)
                expectEqual(block(screen: screen, output: nil, busy: true, idle: idle), .wrongOutput)
            }
        }
        expectEqual(block(screen: false), .unavailableSession)
        expectEqual(block(screen: false, smart: false, busy: true), .unavailableSession)
        expectEqual(block(screen: false, known: false, busy: true), .unavailableSession)
        expectEqual(block(test: true, screen: false, busy: true), .unavailableSession)
        expectEqual(block(enabled: false, screen: false, busy: true), .paused)
        expectEqual(block(known: false, busy: true), .unknownActivity)
    }

    func testAutomaticPlaybackNeedsAllProtections() {
        expectNil(block())
        expectEqual(block(enabled: false), .paused)
        expectEqual(block(session: false), .unavailableSession)
        expectEqual(block(output: nil), .wrongOutput)
        expectEqual(block(output: ""), .wrongOutput)
        expectEqual(block(known: false), .unknownActivity)
        expectNil(block(busy: true))
    }

    func testManualTestCannotEscapeThePhysicalOutputAndSessionGate() {
        expectNil(block(enabled: false, test: true, known: false, busy: true))
        expectEqual(block(test: true, session: false), .unavailableSession)
        expectEqual(block(test: true, output: nil), .wrongOutput)
    }

    func testSmartToggleCannotDisableTheOutputProtection() {
        expectNil(block(smart: false, known: false, busy: true))
        expectEqual(block(output: nil, smart: false), .wrongOutput)
        expectEqual(block(session: false, smart: false), .unavailableSession)
    }

    func testMicrophoneProtectionAlwaysBlocksSignals() {
        for test in [false, true] {
            for smart in [false, true] {
                expectEqual(block(test: test, smart: smart, capture: .microphone), .microphoneInUse)
                expectEqual(block(test: test, smart: smart, capture: .unknown), .unknownCapture)
                expectNil(block(test: test, smart: smart, capture: .clear))
            }
        }
        expectEqual(block(test: true, session: false, capture: .microphone), .unavailableSession)
        expectEqual(block(test: true, output: nil, capture: .microphone), .wrongOutput)
    }

    func testIdleRequiresBothNoInputAndNoAudio() {
        expectNil(block(idle: 299.999))
        expectEqual(block(idle: 300), .inactive)
        expectEqual(block(idle: 3600), .inactive)
        expectNil(block(busy: true, idle: 3600))
        expectEqual(block(capture: .microphone, idle: 0), .microphoneInUse)
        for idle: TimeInterval? in [nil, .nan, .infinity, -1] {
            expectEqual(block(idle: idle), .unknownActivity)
            expectNil(block(busy: true, idle: idle))
        }
        expectNil(block(smart: false, idle: 3600))
        expectNil(block(test: true, idle: 3600))
    }

    func testPresenceReturnIsOneEventAfterFiveMinutes() {
        var tracker = PresenceTracker()
        for idle in [0.0, 1, 60, 299.999, 300, 900] {
            expectEqual(tracker.update(idleSeconds: idle), false)
        }
        expectEqual(tracker.update(idleSeconds: 0), true)
        expectEqual(tracker.update(idleSeconds: 1), false)
        expectEqual(tracker.update(idleSeconds: 0), false)
        expectEqual(tracker.update(idleSeconds: 300), false)
        expectEqual(tracker.update(idleSeconds: 0), true)
        for unknown: TimeInterval? in [nil, .nan, .infinity, -1] {
            _ = tracker.update(idleSeconds: 300)
            expectEqual(tracker.update(idleSeconds: unknown), false)
            expectEqual(tracker.update(idleSeconds: 0), false)
        }
        _ = tracker.update(idleSeconds: 300)
        tracker.reset()
        expectEqual(tracker.update(idleSeconds: 0), false)
    }

    func testPresenceSurvivesSessionSuspension() {
        let start = Date(timeIntervalSince1970: 1000)
        var tracker = PresenceTracker()
        _ = tracker.update(idleSeconds: 900, at: start)
        tracker.suspend(at: start)
        expectEqual(tracker.update(idleSeconds: 0, at: start.addingTimeInterval(1)), true)
        expectEqual(tracker.update(idleSeconds: 0, at: start.addingTimeInterval(2)), false)
        tracker.suspend(at: start)
        tracker.suspend(at: start.addingTimeInterval(299))
        expectEqual(tracker.update(idleSeconds: 0, at: start.addingTimeInterval(300)), true)
        tracker.suspend(at: start)
        expectEqual(tracker.update(idleSeconds: 0, at: start.addingTimeInterval(299.999)), false)
        tracker.suspend(at: start)
        expectEqual(tracker.update(idleSeconds: 3600, at: start.addingTimeInterval(3600)), false)
        expectEqual(tracker.update(idleSeconds: 0, at: start.addingTimeInterval(3601)), true)
        tracker.suspend(at: start)
        expectEqual(tracker.update(idleSeconds: nil, at: start.addingTimeInterval(3600)), false)
        expectEqual(tracker.update(idleSeconds: 0, at: start.addingTimeInterval(3601)), false)
        tracker.suspend(at: start)
        expectEqual(tracker.update(idleSeconds: 0, at: start.addingTimeInterval(-1)), false)
    }

    func testLanguageUsesOnlyThePrimaryPreference() {
        for languages in [["fr"], ["fr-FR"], ["fr-CA", "en-US"], ["fr_CH"], ["FR-fr"]] {
            expectEqual(AppLanguage.resolve(languages), .french)
        }
        for languages in [[], ["en"], ["en-FR"], ["de-DE", "fr-FR"], ["es-ES", "fr"], ["ja-JP"], ["zh-Hans"], ["", "fr"]] {
            expectEqual(AppLanguage.resolve(languages), .english)
        }
        for key in AppText.allCases {
            for language in AppLanguage.allCases {
                expectEqual(key.localized(in: language).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, false)
            }
        }
        expectEqual(AppText.testWake.localized(in: .french), "Tester le réveil")
        expectEqual(AppText.testWake.localized(in: .english), "Test wake-up")
        expectEqual(AppText.noExternalOutput.localized(in: .french), "Aucune sortie audio externe utilisable")
        expectEqual(AppText.noExternalOutput.localized(in: .english), "No usable external audio output")
        expectEqual(AppText.smartHelp.localized(in: .french).components(separatedBy: "\n").count, 6)
        expectEqual(AppText.smartHelp.localized(in: .english).components(separatedBy: "\n").count, 6)
    }

    func testMicrophoneDetection() {
        expectEqual(CaptureState.detect(audioKnown: true, microphoneBusy: false), .clear)
        expectEqual(CaptureState.detect(audioKnown: true, microphoneBusy: true), .microphone)
        expectEqual(CaptureState.detect(audioKnown: false, microphoneBusy: false), .unknown)
        expectEqual(CaptureState.detect(audioKnown: false, microphoneBusy: true), .microphone)
    }

    func testOutputFilterModes() {
        let all = OutputFilter()
        expectEqual(all.mode, .all)
        expectEqual(all.outputs.isEmpty, true)
        expectEqual(all.allows("a"), true)
        expectEqual(all.allows(""), false)
        expectEqual(OutputFilter(mode: .all, outputs: ["a": "A"]).allows("b"), true)

        let onlyEmpty = OutputFilter(mode: .only)
        expectEqual(onlyEmpty.allows("a"), false)
        expectEqual(onlyEmpty.allows(""), false)
        let onlyA = OutputFilter(mode: .only, outputs: ["a": "Speaker A"])
        expectEqual(onlyA.allows("a"), true)
        expectEqual(onlyA.allows("b"), false)

        let exceptEmpty = OutputFilter(mode: .except)
        expectEqual(exceptEmpty.allows("a"), true)
        let exceptA = OutputFilter(mode: .except, outputs: ["a": "Speaker A"])
        expectEqual(exceptA.allows("a"), false)
        expectEqual(exceptA.allows("b"), true)

        let data = try! JSONEncoder().encode(onlyA)
        expectEqual(try! JSONDecoder().decode(OutputFilter.self, from: data), onlyA)
        expectEqual(OutputFilterMode.allCases.map(\.rawValue), ["all", "only", "except"])

        // Display UIDs gain a stream suffix after re-enumeration; the base UID is stable.
        let displayBase = "1E6D0677-0000-0000-081C-0103803C2278"
        let displaySuffixed = displayBase + "_0C80D020"
        expectEqual(OutputFilter.canonicalUID(displaySuffixed), displayBase)
        expectEqual(OutputFilter.canonicalUID(displayBase), displayBase)
        expectEqual(OutputFilter.canonicalUID(displaySuffixed + "_1A2B3C4D"), displayBase)
        expectEqual(OutputFilter.canonicalUID("device_1234567"), "device_1234567")
        expectEqual(OutputFilter.canonicalUID("device_123456789"), "device_123456789")
        expectEqual(OutputFilter.canonicalUID("device_ZZZZZZZZ"), "device_ZZZZZZZZ")
        expectEqual(OutputFilter.canonicalUID("  " + displaySuffixed + " "), displayBase)
        expectEqual(OutputFilter.canonicalUID(""), "")
        let usbUID = "AppleUSBAudioEngine:Samson Technologies:Samson Q2U Microphone:160000:2,1"
        expectEqual(OutputFilter.canonicalUID(usbUID), usbUID)

        let tickedBase = OutputFilter(mode: .only, outputs: [displayBase: "LG HDR 4K"])
        expectEqual(tickedBase.allows(displaySuffixed), true)
        expectEqual(tickedBase.allows(displayBase), true)
        let tickedSuffixed = OutputFilter(mode: .only, outputs: [displaySuffixed: "LG HDR 4K"])
        expectEqual(tickedSuffixed.outputs, [displayBase: "LG HDR 4K"])
        expectEqual(tickedSuffixed.allows(displayBase), true)
        let legacyJSON = Data(#"{"mode":"only","outputs":{"1E6D0677-0000-0000-081C-0103803C2278_0C80D020":"LG HDR 4K"}}"#.utf8)
        expectEqual(try! JSONDecoder().decode(OutputFilter.self, from: legacyJSON), tickedBase)
        let exceptSuffixed = OutputFilter(mode: .except, outputs: [displaySuffixed: "LG HDR 4K"])
        expectEqual(exceptSuffixed.allows(displayBase), false)
        expectEqual(exceptSuffixed.allows(displaySuffixed), false)
        expectEqual(exceptSuffixed.allows("5A63346B-0000-0000-0C1E-0104B53C2278_0C80E020"), true)
        expectEqual(OutputFilterMode.all.text.localized(in: .english), "All external outputs")
        expectEqual(OutputFilterMode.only.text.localized(in: .english), "Selected outputs only")
        expectEqual(OutputFilterMode.except.text.localized(in: .french), "Toutes sauf les sélectionnées")
    }

    func testOutputFilterBlocksSignals() {
        let onlyA = OutputFilter(mode: .only, outputs: ["external-a": "A"])
        expectNil(block(output: "external-a", filter: onlyA))
        expectNil(block(test: true, output: "external-a", filter: onlyA))
        expectEqual(block(output: "external-b", filter: onlyA), .outputNotActive)
        expectEqual(block(test: true, output: "external-b", filter: onlyA), .outputNotActive)
        expectEqual(block(output: nil, filter: onlyA), .wrongOutput)
        expectEqual(block(test: true, output: "external-b", filter: onlyA, smart: false), .outputNotActive)
        expectEqual(block(output: "external-a", filter: onlyA, capture: .microphone), .microphoneInUse)

        let onlyEmpty = OutputFilter(mode: .only)
        expectEqual(block(output: "external-a", filter: onlyEmpty), .outputNotActive)
        expectEqual(block(test: true, output: "external-a", filter: onlyEmpty), .outputNotActive)
        expectEqual(block(enabled: false, filter: onlyEmpty), .paused) // Existing Auto-off label stays first.

        let exceptA = OutputFilter(mode: .except, outputs: ["external-a": "A"])
        expectEqual(block(output: "external-a", filter: exceptA), .outputNotActive)
        expectEqual(block(test: true, output: "external-a", filter: exceptA), .outputNotActive)
        expectNil(block(output: "external-b", filter: exceptA))
        expectNil(block(test: true, output: "external-b", filter: exceptA))

        let exceptEmpty = OutputFilter(mode: .except)
        expectNil(block(output: "external-a", filter: exceptEmpty))
        expectNil(block(test: true, output: "external-b", filter: exceptEmpty))

        // A selection saved before the display re-enumerated still matches the suffixed UID.
        let displayBase = "1E6D0677-0000-0000-081C-0103803C2278"
        let displaySuffixed = displayBase + "_0C80D020"
        let savedBefore = OutputFilter(mode: .only, outputs: [displayBase: "LG HDR 4K"])
        expectNil(block(output: displaySuffixed, filter: savedBefore))
        expectNil(block(test: true, output: displaySuffixed, filter: savedBefore))
        let excluded = OutputFilter(mode: .except, outputs: [displayBase: "LG HDR 4K"])
        expectEqual(block(output: displaySuffixed, filter: excluded), .outputNotActive)
        expectEqual(block(test: true, output: displaySuffixed, filter: excluded), .outputNotActive)
    }
}

@main
enum PolicyChecks {
    static func main() {
        let policy = PlaybackPolicyTests()
        policy.testAutomaticPlaybackNeedsAllProtections()
        policy.testAudioKeepsAutomaticSignalsEligible()
        policy.testManualTestCannotEscapeThePhysicalOutputAndSessionGate()
        policy.testSmartToggleCannotDisableTheOutputProtection()
        policy.testMicrophoneProtectionAlwaysBlocksSignals()
        policy.testMicrophoneDetection()
        policy.testLanguageUsesOnlyThePrimaryPreference()
        policy.testPresenceReturnIsOneEventAfterFiveMinutes()
        policy.testPresenceSurvivesSessionSuspension()
        policy.testIdleRequiresBothNoInputAndNoAudio()
        policy.testOutputFilterModes()
        policy.testOutputFilterBlocksSignals()
        func classify(_ transport: UInt32 = kAudioDeviceTransportTypeBuiltIn,
                      _ terminals: [UInt32] = [], sources: [UInt32] = [], alive: Bool = true,
                      hasOutput: Bool = true, suboutputs: [OutputKind] = []) -> OutputKind {
            OutputClassifier.classify(transport: transport, terminals: terminals, sources: sources,
                                      alive: alive, hasOutput: hasOutput, suboutputs: suboutputs)
        }
        for terminal in [kAudioStreamTerminalTypeHeadphones, kAudioStreamTerminalTypeLine,
                         kAudioStreamTerminalTypeDigitalAudioInterface, UInt32(OUTPUT_HEADPHONES)] {
            expectEqual(classify(kAudioDeviceTransportTypeBuiltIn, [terminal]), .external)
        }
        expectEqual(classify(kAudioDeviceTransportTypeBuiltIn, sources: [UInt32(kIOAudioOutputPortSubTypeHeadphones)]), .external)
        expectEqual(classify(kAudioDeviceTransportTypeBuiltIn, [kAudioStreamTerminalTypeSpeaker]), .builtInSpeakers)
        expectEqual(classify(kAudioDeviceTransportTypeBuiltIn, [UInt32(OUTPUT_SPEAKER)]), .builtInSpeakers)
        expectEqual(classify(kAudioDeviceTransportTypeBuiltIn, [kAudioStreamTerminalTypeHeadphones],
                             sources: [UInt32(kIOAudioOutputPortSubTypeInternalSpeaker)]), .builtInSpeakers)
        expectEqual(classify(kAudioDeviceTransportTypeBuiltIn, [kAudioStreamTerminalTypeSpeaker],
                             sources: [UInt32(kIOAudioOutputPortSubTypeHeadphones)]), .external)
        expectEqual(classify(), .unavailable)
        for transport in [kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeBluetooth,
                          kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeHDMI,
                          kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeAirPlay,
                          kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire,
                          kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeAVB] {
            // No terminal metadata or jack connection sensor is required on external hardware.
            expectEqual(classify(transport), .external)
            expectEqual(classify(transport, [kAudioStreamTerminalTypeSpeaker]), .external)
            expectEqual(classify(transport, alive: false), .unavailable)
            expectEqual(classify(transport, hasOutput: false), .unavailable)
        }
        for transport in [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeUnknown, UInt32.max] {
            expectEqual(classify(transport, [kAudioStreamTerminalTypeHeadphones]), .unavailable)
        }
        expectEqual(classify(kAudioDeviceTransportTypeAggregate, suboutputs: [.external, .external]), .external)
        for members: [OutputKind] in [[], [.external, .builtInSpeakers], [.external, .unavailable], [.builtInSpeakers]] {
            expectEqual(classify(kAudioDeviceTransportTypeAggregate, suboutputs: members), .unavailable)
        }
        expectEqual(AppText.builtInSpeakers.localized(in: .french), "Haut-parleurs du Mac utilisés · aucun réveil nécessaire")
        expectEqual(AppText.builtInSpeakers.localized(in: .english), "Mac speakers in use · no wake-up needed")
        expectEqual(AppText.outputNotActive.localized(in: .french), "Sortie actuelle non active pour le réveil")
        expectEqual(AppText.outputNotActive.localized(in: .english), "Current output not active for wake-ups")
        expectEqual(AppText.noOutputsSelectedHelp.localized(in: .english), "No outputs selected · wake-ups inactive")
        let updateChecks = runUpdateChecks()
        print("Passed \(checkCount + updateChecks) native policy, output-filter, output-classification, localization and update checks (\(updateChecks) update checks). No audio played.")
    }
}
