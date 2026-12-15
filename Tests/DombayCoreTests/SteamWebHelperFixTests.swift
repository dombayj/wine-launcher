import Foundation
import Testing
@testable import DombayCore

@Suite struct SteamWebHelperFixTests {
    private func hooked(_ env: SteamEnv, _ bottle: Bottle, stopAfter step: SteamFixStep?) -> SteamWebHelperFix {
        SteamWebHelperFix(bottle: bottle, helper: env.helperData) { if $0 == step { throw StopHere() } }
    }

    // MARK: States

    @Test func freshOriginalIsKeptAndTheHelperPutInItsPlace() throws {
        let env = try SteamEnv()
        let original = env.original
        let b = try env.installedSteam(webhelper: original)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        let plan = try fix.plan()
        #expect(plan == .install(size: 4000, moveOriginal: true, repair: false))
        try fix.perform(plan)
        #expect(env.read(b, "steamwebhelper_real.exe") == original)
        #expect(env.read(b, "steamwebhelper.exe") == env.padded(4000))
        #expect(try fix.plan() == .upToDate)
        #expect(!env.box.exists(env.webHelperFolder(b).appendingPathComponent("steamwebhelper.exe.dombay-new")))
    }

    @Test func aFixThatIsInPlaceIsLeftAloneCompletely() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.padded(4000), real: env.original)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        let file = env.webHelperFolder(b).appendingPathComponent("steamwebhelper.exe").path
        var before = stat(); stat(file, &before)
        #expect(try fix.plan() == .upToDate)
        try fix.perform(.upToDate)
        var after = stat(); stat(file, &after)
        #expect(before.st_ino == after.st_ino && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec)
    }

    @Test func aSteamUpdateIsRepairedAndTheNewFileBecomesTheOriginal() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.newOriginal, real: env.original)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        let plan = try fix.plan()
        #expect(plan == .install(size: 5000, moveOriginal: true, repair: true))
        try fix.perform(plan)
        #expect(env.read(b, "steamwebhelper_real.exe") == env.newOriginal)
        #expect(env.read(b, "steamwebhelper.exe") == env.padded(5000))
    }

    @Test func aMissingHelperIsPutBackFromTheKeptOriginal() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: nil, real: env.original)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        let plan = try fix.plan()
        #expect(plan == .install(size: 4000, moveOriginal: false, repair: true))
        try fix.perform(plan)
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)
        #expect(env.read(b, "steamwebhelper.exe") == env.padded(4000))
    }

    @Test func aHelperOfTheWrongSizeIsPaddedAgainToTheOriginalsSize() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.padded(3000), real: env.original)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        let plan = try fix.plan()
        #expect(plan == .install(size: 4000, moveOriginal: false, repair: true))
        try fix.perform(plan)
        #expect(env.read(b, "steamwebhelper.exe") == env.padded(4000))
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)
    }

    @Test func aHelperWithMarkerButDamagedPaddingIsStillOursAndRewrittenWithoutTouchingTheOriginal() throws {
        let env = try SteamEnv()
        var changed = env.padded(4000)
        changed[3999] = 1
        let b = try env.installedSteam(webhelper: changed, real: env.original)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(try fix.plan() == .install(size: 4000, moveOriginal: false, repair: true))
    }

    @Test func ourHelperWithoutAnOriginalIsRemovedAndSteamMustDownloadAgain() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.padded(4000), real: nil)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        let plan = try fix.plan()
        #expect(plan == .needsFirstStart(remove: ["steamwebhelper.exe"]))
        try fix.perform(plan)
        #expect(env.read(b, "steamwebhelper.exe") == nil)
    }

    @Test func nothingThereMeansTheFirstStart() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam()
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(try fix.plan() == .needsFirstStart(remove: []))
        try env.box.dir(env.webHelperFolder(b))
        #expect(try fix.plan() == .needsFirstStart(remove: []))
    }

    @Test func aNewFileSmallerThanTheHelperIsRefusedWhenThereIsNoGoodOriginalAndNothingChanges() throws {
        let env = try SteamEnv()
        let tiny = Data(repeating: 0x54, count: 50)
        let b = try env.installedSteam(webhelper: tiny, real: nil)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(throws: SteamError.webHelperTooSmall(found: 50, needed: Int64(env.helperData.count))) { try fix.plan() }
        #expect(env.read(b, "steamwebhelper.exe") == tiny)
    }

    // MARK: Links

    @Test func aLinkInPlaceOfTheFileIsRefusedAndTheTargetUntouched() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(real: env.original)
        let outside = env.box.outside.appendingPathComponent("elsewhere.exe")
        try env.newOriginal.write(to: outside)
        try env.box.dir(env.webHelperFolder(b))
        try env.box.link(env.webHelperFolder(b).appendingPathComponent("steamwebhelper.exe"), to: outside.path)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(throws: SteamError.self) { try fix.plan() }
        #expect(try Data(contentsOf: outside) == env.newOriginal)
    }

    @Test func aLinkedFolderLeadingOutsideTheBottleIsRefused() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam()
        let cef = env.box.outside.appendingPathComponent("cef")
        try env.box.dir(cef.appendingPathComponent("cef.win64"))
        try env.newOriginal.write(to: cef.appendingPathComponent("cef.win64/steamwebhelper.exe"))
        try env.box.dir(URL(fileURLWithPath: SteamPaths.path(b, SteamPaths.steamFolder + ["bin"])))
        try env.box.link(URL(fileURLWithPath: SteamPaths.path(b, SteamPaths.steamFolder + ["bin", "cef"])), to: cef.path)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(throws: SteamError.self) { try fix.plan() }
        #expect(throws: SteamError.self) { try fix.perform(.install(size: 5000, moveOriginal: true, repair: false)) } 
        #expect(try Data(contentsOf: cef.appendingPathComponent("cef.win64/steamwebhelper.exe")) == env.newOriginal)
        #expect(!env.box.exists(cef.appendingPathComponent("cef.win64/steamwebhelper_real.exe")))
    }

    // MARK: Interruptions

    /// Stops after each step of a fix in turn. At every point one working original exists, and
    /// running the check again always ends in the right state.
    private func interruptEveryStep(steps: [SteamFixStep], first: (SteamEnv) -> (webhelper: Data?, real: Data?),
                                    expectOriginal: (SteamEnv) -> Data, size: Int64,
                                    keptBackup: ((SteamEnv) -> Data)? = nil) throws {
        for step in steps {
            let env = try SteamEnv()
            let initial = first(env)
            let b = try env.installedSteam(webhelper: initial.webhelper, real: initial.real)
            let stopping = hooked(env, b, stopAfter: step)
            let plan = try stopping.plan()
            #expect(throws: StopHere.self) { try stopping.perform(plan) }
            let kept = expectOriginal(env)
            #expect([env.read(b, "steamwebhelper.exe"), env.read(b, "steamwebhelper_real.exe"),
                     env.read(b, "steamwebhelper_real.exe.dombay-old")].contains(kept),
                    "the original must exist after stopping at \(step)")
            let again = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
            try again.perform(try again.plan())
            #expect(env.read(b, "steamwebhelper_real.exe") == kept, "after \(step)")
            #expect(env.read(b, "steamwebhelper.exe") == env.padded(Int(size)), "after \(step)")
            #expect(try again.plan() == .upToDate)
            #expect(!env.box.exists(env.webHelperFolder(b).appendingPathComponent("steamwebhelper.exe.dombay-new")))
            // The previous original stays until Steam has run with the new files.
            #expect(env.read(b, "steamwebhelper_real.exe.dombay-old") == keptBackup?(env), "after \(step)")
        }
    }

    @Test func stoppingAfterAnyStepOfTheFirstFixIsRecovered() throws {
        try interruptEveryStep(steps: [.helperWritten, .originalKept, .helperPlaced], first: { ($0.original, nil) }, expectOriginal: { $0.original }, size: 4000)
    }

    @Test func stoppingAfterAnyStepOfARepairIsRecovered() throws {
        try interruptEveryStep(steps: [.helperWritten, .backupMade, .originalKept, .helperPlaced],
                               first: { ($0.newOriginal, $0.original) }, expectOriginal: { $0.newOriginal }, size: 5000,
                               keptBackup: { $0.original })
    }

    @Test func aLeftoverTemporaryFileIsRemovedAndTheOriginalSurvivesStoppingThere() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.original)
        let tmp = env.webHelperFolder(b).appendingPathComponent("steamwebhelper.exe.dombay-new")
        try Data("half".utf8).write(to: tmp)
        let stopping = hooked(env, b, stopAfter: .leftoverRemoved)
        #expect(throws: StopHere.self) { try stopping.perform(try stopping.plan()) }
        #expect(!env.box.exists(tmp))
        #expect(env.read(b, "steamwebhelper.exe") == env.original)
        let again = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        try again.perform(try again.plan())
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)
        #expect(env.read(b, "steamwebhelper.exe") == env.padded(4000))
    }

    @Test func aTemporaryFileLeftHalfWrittenNeverBecomesTheHelper() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.original)
        try Data("half".utf8).write(to: env.webHelperFolder(b).appendingPathComponent("steamwebhelper.exe.dombay-new"))
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        try fix.perform(try fix.plan())
        #expect(env.read(b, "steamwebhelper.exe") == env.padded(4000))
    }

    // MARK: Older helpers, hashes, backups, unreadable files

    /// A helper from before the marker existed: no marker, and a different size from the current one.
    private func legacyHelper() -> (data: Data, known: SteamKnownHelper) {
        // A complete program (as any helper is), so that without its hash it would pass for Steam's file.
        let data = SteamEnv.program(size: 200, fill: 0x42)
        return (data, SteamKnownHelper(length: data.count, sha256Hex: sha(data)))
    }

    private func sha(_ data: Data) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        task.arguments = ["-a", "256"]
        let input = Pipe(), output = Pipe()
        task.standardInput = input
        task.standardOutput = output
        try? task.run()
        input.fileHandleForWriting.write(data)
        try? input.fileHandleForWriting.close()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return String(text.prefix(64))
    }

    @Test func anOlderHelperWithTheMarkerIsUpdatedWithoutTouchingTheOriginal() throws {
        let env = try SteamEnv()
        let older = Data("MZ-older".utf8) + SteamWebHelperFix.marker + Data(repeating: 0x43, count: 20)
        let paddedOlder = older + Data(repeating: 0, count: 4000 - older.count)
        let b = try env.installedSteam(webhelper: paddedOlder, real: env.original)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        let plan = try fix.plan()
        #expect(plan == .install(size: 4000, moveOriginal: false, repair: true))
        try fix.perform(plan)
        #expect(env.read(b, "steamwebhelper.exe") == env.padded(4000))
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)   // never renamed over
    }

    @Test func aKnownHelperWithoutTheMarkerIsOursToo() throws {
        let env = try SteamEnv()
        let legacy = legacyHelper()
        let padded = legacy.data + Data(repeating: 0, count: 4000 - legacy.data.count)
        let b = try env.installedSteam(webhelper: padded, real: env.original)
        // Without the hash it would be taken for a new Steam file and renamed over the original.
        let unaware = SteamWebHelperFix(bottle: b, helper: env.helperData, known: [], afterStep: nil)
        #expect(try unaware.plan() == .install(size: 4000, moveOriginal: true, repair: true))
        let aware = SteamWebHelperFix(bottle: b, helper: env.helperData, known: [legacy.known], afterStep: nil)
        let plan = try aware.plan()
        #expect(plan == .install(size: 4000, moveOriginal: false, repair: true))
        try aware.perform(plan)
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)
        #expect(env.read(b, "steamwebhelper.exe") == env.padded(4000))
    }

    @Test func aKnownHelperWithSomethingAfterTheZerosIsNotOurs() throws {
        let env = try SteamEnv()
        let legacy = legacyHelper()
        var padded = legacy.data + Data(repeating: 0, count: 4000 - legacy.data.count)
        padded[3999] = 1
        let b = try env.installedSteam(webhelper: padded, real: env.original)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, known: [legacy.known], afterStep: nil)
        #expect(try fix.plan() == .install(size: 4000, moveOriginal: true, repair: true))
    }

    @Test func aHelperFileWithoutMarkerAndNotKnownIsRefusedByTheStore() async throws {
        let env = try SteamEnv()
        _ = try env.readySteam()
        try Data("MZ-just-some-program".utf8).write(to: env.helperURL)
        await #expect(throws: SteamError.helperInvalid(path: env.helperURL.path)) { try await env.store().open() }
        await #expect(throws: SteamError.helperInvalid(path: env.helperURL.path)) { try await env.store().setUp() }
        // A known one is accepted.
        let legacy = legacyHelper()
        try legacy.data.write(to: env.helperURL)
        _ = try await env.store(known: [legacy.known]).open()
        await env.endSteam()
    }

    @Test func theRealKnownHelpersHashIsInTheList() {
        #expect(SteamWebHelperFix.knownHelpers == [SteamKnownHelper(
            length: 59392, sha256Hex: "a90270735913a34eaa386ad8bc3422281b4a9156ff23fb25b32e6759d91a4b20")])
    }

    @Test func anUnreadableFileIsAnErrorNotAnOriginalToKeep() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.padded(4000), real: env.original)
        let target = env.webHelperFolder(b).appendingPathComponent("steamwebhelper.exe").path
        chmod(target, 0o000)
        defer { chmod(target, 0o644) }
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(throws: SteamError.self) { try fix.plan() }
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)
        chmod(target, 0o644)
        let real = env.webHelperFolder(b).appendingPathComponent("steamwebhelper_real.exe").path
        chmod(real, 0o000)
        defer { chmod(real, 0o644) }
        #expect(throws: SteamError.self) { try fix.plan() }
    }

    @Test func anExistingRealFileIsMovedToABackupNeverRenamedOver() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.newOriginal, real: env.original)
        let seen = Seen()
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData) { step in
            if step == .backupMade {
                seen.set(env.read(b, "steamwebhelper_real.exe.dombay-old"), env.read(b, "steamwebhelper_real.exe"))
            }
        }
        try fix.perform(try fix.plan())
        #expect(seen.backup == env.original)   // the old original was safe under another name
        #expect(seen.real == nil)
    }

    @Test func aBackupIsRestoredWhenItIsTheOnlyOriginalLeft() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.padded(4000), real: nil)
        try env.original.write(to: env.webHelperFolder(b).appendingPathComponent("steamwebhelper_real.exe.dombay-old"))
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        let plan = try fix.plan()
        #expect(plan == .restoreBackup(size: 4000))
        try fix.perform(plan)
        #expect(try fix.plan() == .upToDate)
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)
    }

    @Test func aBackupStaysUntilSteamHasRunAndIsThenRemovedByConfirming() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.padded(4000), real: env.original)
        let backup = env.webHelperFolder(b).appendingPathComponent("steamwebhelper_real.exe.dombay-old")
        try env.newOriginal.write(to: backup)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(try fix.plan() == .upToDate)
        try fix.perform(try fix.plan())
        #expect(env.read(b, "steamwebhelper_real.exe.dombay-old") == env.newOriginal)   // not removed by checking
        try fix.confirmWorks()
        #expect(!env.box.exists(backup))
        try fix.confirmWorks()   // nothing left: nothing happens
        #expect(try fix.plan() == .upToDate)
    }

    @Test func confirmingDoesNothingWhileTheFilesAreNotRight() throws {
        let env = try SteamEnv()
        // Steam's new file is in place and the helper is not: the backup may be needed.
        let b = try env.installedSteam(webhelper: env.newOriginal, real: env.original)
        let backup = env.webHelperFolder(b).appendingPathComponent("steamwebhelper_real.exe.dombay-old")
        try env.original.write(to: backup)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        try fix.confirmWorks()
        #expect(env.box.exists(backup))
    }

    @Test func aFileThatIsEmptyBesideAGoodOriginalIsLeftForSteamToRepair() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: Data(), real: env.original)
        let fix = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(try fix.plan() == .leaveToSteam)
        try fix.perform(.leaveToSteam)
        #expect(env.read(b, "steamwebhelper_real.exe") == env.original)
        // With no good original it is still refused.
        let env2 = try SteamEnv()
        let b2 = try env2.installedSteam(webhelper: Data(), real: nil)
        let fix2 = SteamWebHelperFix(bottle: b2, helper: env2.helperData, afterStep: nil)
        #expect(throws: SteamError.self) { try fix2.plan() }
    }

    @Test func stoppingAfterEachStepOfPuttingTheBackupBackStillEndsRight() throws {
        let env = try SteamEnv()
        let b = try env.installedSteam(webhelper: env.padded(4000), real: nil)
        try env.original.write(to: env.webHelperFolder(b).appendingPathComponent("steamwebhelper_real.exe.dombay-old"))
        let stopping = hooked(env, b, stopAfter: .backupRestored)
        #expect(throws: StopHere.self) { try stopping.perform(try stopping.plan()) }
        let again = SteamWebHelperFix(bottle: b, helper: env.helperData, afterStep: nil)
        #expect(try again.plan() == .upToDate)
    }
}

final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var b: Data?, r: Data?
    func set(_ backup: Data?, _ real: Data?) { lock.withLock { b = backup; r = real } }
    var backup: Data? { lock.withLock { b } }
    var real: Data? { lock.withLock { r } }
}
