import Foundation
import CoreAudio
import KMSACore

extension AppModel {
    static func runOutputSelectionChecks() {
        let suite = "fr.franckdupont.kmsa.selection-check.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let outA = HAL.Output(uid: "filter-a", name: "Desk speakers")
        let outB = HAL.Output(uid: "filter-b", name: "TV")
        let outC = HAL.Output(uid: "filter-c", name: "Interface C")
        var available = [outA, outB]
        var route = HAL.Route(device: 1, uid: outA.uid, name: outA.name, outputKind: .external, alive: true)
        var clock = Date(timeIntervalSince1970: 100_000)
        var starts = 0
        var created = 0
        let audio = HAL.Activity(known: true, microphoneBusy: false, outputBusy: false)
        func makeModel(defaults: UserDefaults) -> AppModel {
            AppModel(defaults: defaults, clock: { clock },
                     readSessionAvailable: { true }, readSessionOnConsole: { true },
                     readRoute: { route }, readOutputs: { available },
                     readAudio: { _ in audio }, readOutputVolume: { _ in 0.25 },
                     readIdleSeconds: { 0 }, makePlayer: { _ in
                         created += 1
                         let player = SilentCheckPlayer()
                         player.onPlay = { starts += 1; return true }
                         return player
                     })
        }
        let model = makeModel(defaults: defaults)

        // Missing saved filter keeps the original behavior; every connected external output is listed.
        precondition(model.outputFilter == OutputFilter())
        precondition(model.outputFilterSummary == L10n.text(.allExternalOutputs))
        precondition(model.isOutputEligible && model.canTest && model.block == .paused) // Fresh Auto is off.
        precondition(model.availableOutputs == [outA, outB])
        precondition(Set(model.outputChoices.map(\.uid)) == Set([outA.uid, outB.uid]))
        precondition(model.outputChoices.allSatisfy(\.connected))

        // An empty whitelist is inactive even for Test, while Auto stays stored on.
        model.setOutputFilterMode(.only)
        precondition(model.outputFilter.mode == .only)
        precondition(!model.isOutputEligible && !model.canTest)
        precondition(model.status == L10n.text(.outputNotActive))
        precondition(model.inactiveOutputText == L10n.text(.outputNotActive))
        precondition(model.outputFilterSummary == L10n.text(.noOutputsSelected))
        model.testSignal()
        precondition(created == 0 && starts == 0 && !model.playing)
        precondition(model.message == "\(L10n.text(.wakeBlocked)): \(L10n.text(.outputNotActive))")
        model.enabled = true
        precondition(model.enabled && !model.playing && created == 0)
        precondition(model.block == .outputNotActive && model.status == L10n.text(.outputNotActive))

        // Ticking the current output makes it eligible and requests the normal automatic signal.
        let choiceA = OutputChoice(uid: outA.uid, name: outA.name, connected: true)
        model.setOutputSelected(choiceA, true)
        precondition(model.isOutputEligible && model.canTest && model.block == nil)
        precondition(model.status == L10n.text(.ready))
        precondition(model.message == nil)
        let saved = try! JSONDecoder().decode(OutputFilter.self,
                                              from: defaults.data(forKey: AppModel.outputFilterDefaultsKey)!)
        precondition(saved.mode == .only && saved.outputs == [outA.uid: outA.name])
        model.tick()
        precondition(starts == 1 && created == 1 && model.playing && !model.isTesting)

        // All keeps the current output eligible while it plays; excluding it stops playback immediately.
        model.setOutputFilterMode(.all)
        precondition(model.playing && model.isOutputEligible)
        model.setOutputFilterMode(.except)
        precondition(!model.playing && !model.isOutputEligible && !model.canTest)
        precondition(model.block == .outputNotActive && model.enabled)

        // Under "all except", the unticked TV becomes eligible and wakes without confirmation.
        route = HAL.Route(device: 2, uid: outB.uid, name: outB.name, outputKind: .external, alive: true)
        clock.addTimeInterval(1)
        model.tick()
        precondition(model.isOutputEligible && model.playing && starts == 2)

        // Ticking the TV in "all except" excludes it and stops the signal.
        let choiceB = OutputChoice(uid: outB.uid, name: outB.name, connected: true)
        model.setOutputSelected(choiceB, true)
        precondition(!model.playing && !model.isOutputEligible && model.block == .outputNotActive)

        // Switching to whitelist with both ticked makes the TV active again on the next tick.
        model.setOutputFilterMode(.only)
        precondition(model.isOutputEligible && !model.playing)
        model.tick()
        precondition(model.playing && starts == 3)
        model.stop()

        // A newly connected output starts unticked in whitelist mode and stays inactive.
        available.append(outC)
        route = HAL.Route(device: 3, uid: outC.uid, name: outC.name, outputKind: .external, alive: true)
        clock.addTimeInterval(1)
        model.hardwareChanged()
        model.tick()
        precondition(!model.isOutputEligible && !model.canTest && !model.playing)
        precondition(model.block == .outputNotActive && starts == 3)
        precondition(model.availableOutputs.contains(outC))

        // A ticked device that disappears stays saved and visible as disconnected.
        available = [outB, outC]
        model.hardwareChanged()
        precondition(model.outputFilter.outputs[outA.uid] == outA.name)
        guard let savedA = model.outputChoices.first(where: { $0.uid == outA.uid }) else {
            preconditionFailure("A saved disconnected output must remain listed")
        }
        precondition(!savedA.connected && savedA.name == outA.name)
        precondition(Set(model.outputChoices.filter(\.connected).map(\.uid)) == Set([outB.uid, outC.uid]))

        // Empty blacklist allows every external output again.
        model.setOutputFilterMode(.except)
        precondition(model.isOutputEligible && model.canTest)
        model.setOutputSelected(savedA, false)
        model.setOutputSelected(choiceB, false)
        precondition(model.outputFilter.outputs.isEmpty && model.isOutputEligible && model.canTest)

        // Built-in speakers are never eligible, even if their UID was somehow saved.
        route = HAL.Route(device: 1, uid: outA.uid, name: "Mac speakers", outputKind: .builtInSpeakers, alive: true)
        model.refresh()
        precondition(!model.isOutputEligible && !model.canTest && model.block == .wrongOutput)
        precondition(model.status == L10n.text(.builtInSpeakers))

        // Only-selected configuration persists across model instances.
        route = HAL.Route(device: 2, uid: outB.uid, name: outB.name, outputKind: .external, alive: true)
        model.setOutputFilterMode(.only)
        model.refresh()
        precondition(!model.isOutputEligible && model.block == .outputNotActive)
        model.setOutputSelected(choiceB, true)
        precondition(model.outputFilter.mode == .only &&
                     model.outputFilter.outputs == [outB.uid: outB.name] &&
                     model.isOutputEligible)
        let restored = makeModel(defaults: defaults)
        precondition(restored.outputFilter == model.outputFilter)
        precondition(restored.isOutputEligible && restored.canTest && restored.block == nil)

        // A display UID gains a stream suffix after re-enumeration. A selection saved
        // under the base UID must still match, and the checklist must show it ticked.
        model.setOutputSelected(OutputChoice(uid: outB.uid, name: outB.name, connected: true), false)
        let displayBase = "1E6D0677-0000-0000-081C-0103803C2278"
        let displaySuffixed = displayBase + "_0C80D020"
        model.setOutputSelected(OutputChoice(uid: displayBase, name: "LG HDR 4K", connected: false), true)
        precondition(model.outputFilter.outputs == [displayBase: "LG HDR 4K"])
        precondition(!model.isOutputEligible) // Still routed to the deselected TV in this scenario.
        route = HAL.Route(device: 9, uid: displaySuffixed, name: "LG HDR 4K", outputKind: .external, alive: true)
        available = [HAL.Output(uid: displaySuffixed, name: "LG HDR 4K")]
        model.stop()
        clock.addTimeInterval(1)
        model.tick()
        precondition(model.isOutputEligible && model.canTest && model.block == nil)
        guard let displayChoice = model.outputChoices.first(where: { $0.connected }) else {
            preconditionFailure("The suffixed display output must be listed as connected")
        }
        precondition(displayChoice.uid == displayBase)
        precondition(model.outputFilter.outputs[displayChoice.uid] != nil)
        precondition(model.isCurrentOutput(displayChoice))

        // USB device UIDs can change a session segment on reconnect. An exact, unique
        // name match re-keys the saved selection to the current UID.
        let usbOld = "AppleUSBAudioEngine:Samson Technologies:Samson Q2U Microphone:160000:2,1"
        let usbNew = "AppleUSBAudioEngine:Samson Technologies:Samson Q2U Microphone:2163000:2,1"
        model.setOutputSelected(displayChoice, false)
        model.setOutputSelected(OutputChoice(uid: usbOld, name: "Samson Q2U Microphone", connected: false), true)
        route = HAL.Route(device: 10, uid: usbNew, name: "Samson Q2U Microphone", outputKind: .external, alive: true)
        available = [HAL.Output(uid: usbNew, name: "Samson Q2U Microphone")]
        model.stop()
        clock.addTimeInterval(1)
        model.tick()
        precondition(model.outputFilter.outputs == [usbNew: "Samson Q2U Microphone"])
        precondition(model.isOutputEligible && model.canTest && model.block == nil)

        // The same name on two connected outputs is ambiguous and must not migrate.
        let usbOther = "AppleUSBAudioEngine:Samson Technologies:Samson Q2U Microphone:999000:2,1"
        route = HAL.Route(device: 11, uid: usbOther, name: "Samson Q2U Microphone", outputKind: .external, alive: true)
        available = [HAL.Output(uid: usbNew, name: "Samson Q2U Microphone"),
                     HAL.Output(uid: usbOther, name: "Samson Q2U Microphone")]
        model.stop()
        clock.addTimeInterval(1)
        model.tick()
        precondition(model.outputFilter.outputs == [usbNew: "Samson Q2U Microphone"])
        precondition(!model.isOutputEligible && model.block == .outputNotActive)

        print("Output filter checks passed: default All, whitelist/blacklist truth table, empty lists, automatic and manual blocking, stop/resume on mode and tick changes, new device left unticked, disconnected selection retained, built-in exclusion, persisted selection, display stream suffix matching and unique-name USB re-keying. Silent in-memory players only.")
    }
}
