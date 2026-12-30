import Darwin
import Foundation
import Testing
@testable import smixer

@Suite struct RescuePolicyTests {
    /// Looks once a second, as the app does, and returns the seconds at which the output is to be paused.
    private func pauses(until end: Int, _ look: (Int) -> (ended: Set<pid_t>, othersPlaying: Bool)) -> [Int] {
        var policy = RescuePolicy()
        return (0...end).filter { second in
            let seen = look(second)
            return policy.shouldPause(ended: seen.ended, othersPlaying: seen.othersPlaying, now: TimeInterval(second))
        }
    }

    @Test func aProgramLetGoWithinFiveSecondsCausesNothing() {
        #expect(pauses(until: 60) { ((10...14).contains($0) ? [7] : [], false) } == [])
    }

    /// First seen at 10, so held for five seconds at 15. If that frees none of them, more pauses would not either.
    @Test func pausesOnceForTheSamePrograms() {
        #expect(pauses(until: 300) { ($0 >= 10 ? [7, 8] : [], false) } == [15])
    }

    @Test func waitsUntilNobodyElsePlays() {
        #expect(pauses(until: 60) { ($0 >= 10 ? [7] : [], $0 < 40) } == [40])
    }

    /// First seen at 10, plus a minute.
    @Test func waitsForOthersNoLongerThanAMinute() {
        #expect(pauses(until: 300) { ($0 >= 10 ? [7] : [], true) } == [70])
    }

    /// The first pause, at 15, frees 7. So another is worth it for 8, five seconds after the first.
    @Test func pausesAgainForThoseLeft() {
        #expect(pauses(until: 300) { ($0 < 10 ? [] : $0 < 16 ? [7, 8] : [8], false) } == [15, 20])
    }

    /// 7 is free at 16, and 9 is seen from 18 on. Nobody listens, so there is no reason to keep it waiting.
    @Test func aSecondJamRightAfterTheFirstDoesNotWaitLonger() {
        #expect(pauses(until: 300) { ((10..<16).contains($0) ? [7] : $0 >= 18 ? [9] : [], false) } == [15, 23])
    }

    @Test func pausesForANewProgramWhenTheOldOnesCannotBeFreed() {
        #expect(pauses(until: 300) { ($0 < 10 ? [] : $0 < 100 ? [7] : [7, 9], false) } == [15, 105])
    }

    /// 7 cannot be freed and has been there for long, but 9 is new at 100, so the others get their minute again.
    @Test func aNewProgramDoesNotInheritTheWaitOfAnOldOne() {
        #expect(pauses(until: 300) { ($0 < 10 ? [] : $0 < 100 ? [7] : [7, 9], true) } == [70, 160])
    }

    /// The system hands ids out again: 7 was gone from 14 on, so the one seen at 21 is another program.
    @Test func anIDThatComesBackStartsOver() {
        #expect(pauses(until: 60) { ((10...13).contains($0) || $0 >= 21 ? [7] : [], false) } == [26])
    }
}

@Suite struct SoundStreamTests {
    /// As IOPMCopyAssertionsByProcess returned it on macOS 26.3 for a player with id 41097.
    private let playing: [String: Any] = [
        "AssertName": "com.apple.audio.BuiltInSpeakerDevice.context.preventuseridlesleep",
        "AssertPID": NSNumber(value: 33133),
        "AssertType": "PreventUserIdleSystemSleep",
        "AssertionOnBehalfOfPID": NSNumber(value: 41097),
        "Process Name": "coreaudiod",
        "ResourcesUsed": ["audio-out", "BuiltInSpeakerDevice"]
    ]

    private func changed(_ key: String, to value: Any?) -> SoundStream? {
        var assertion = playing
        assertion[key] = value
        return SoundStream(assertion: assertion)
    }

    @Test func readsTheProgramAndItsDevice() {
        #expect(SoundStream(assertion: playing) == SoundStream(pid: 41097, deviceUID: "BuiltInSpeakerDevice"))
        // smixer's own device records and plays.
        #expect(changed("ResourcesUsed", to: ["audio-in", "audio-out", "WH-1000XM4:output"])
                == SoundStream(pid: 41097, deviceUID: "WH-1000XM4:output"))
    }

    @Test func leavesEverythingElseAlone() {
        #expect(changed("Process Name", to: "bluetoothd") == nil)
        #expect(changed("AssertionOnBehalfOfPID", to: nil) == nil)
        #expect(changed("ResourcesUsed", to: ["audio-in", "BuiltInMicrophoneDevice"]) == nil)
        #expect(changed("ResourcesUsed", to: nil) == nil)
    }

    @Test func aProgramHasEndedOnceItIsAZombie() {
        var pid: pid_t = 0
        let arguments = [strdup("sleep"), strdup("60"), nil]
        defer { arguments.forEach { free($0) } }
        #expect(posix_spawn(&pid, "/bin/sleep", nil, nil, arguments, nil) == 0)
        #expect(!hasEnded(pid))

        kill(pid, SIGKILL)
        for _ in 0..<500 where !hasEnded(pid) { usleep(10_000) }
        #expect(kill(pid, 0) == 0) // not collected yet, so its id still exists
        #expect(hasEnded(pid))

        waitpid(pid, nil, 0)
        #expect(hasEnded(pid))
        #expect(!hasEnded(getpid()))
        #expect(!hasEnded(1)) // another user's program
    }
}

@Suite struct OutputPauseTests {
    private func rates(_ values: Double...) -> [ClosedRange<Double>] { values.map { $0...$0 } }

    @Test func picksAnotherRateTheDeviceHas() {
        let speakers = rates(44_100, 48_000, 88_200, 96_000)
        #expect(OutputPause.otherRate(than: 44_100, in: speakers) == 48_000)
        #expect(OutputPause.otherRate(than: 48_000, in: speakers) == 44_100)
        #expect(OutputPause.otherRate(than: 96_000, in: speakers) == 48_000)
        #expect(OutputPause.otherRate(than: 24_000, in: rates(8_000, 16_000, 24_000)) == 16_000)
        #expect(OutputPause.otherRate(than: 44_100, in: [8_000...192_000]) == 48_000)
    }

    @Test func leavesADeviceWithOneRateAlone() {
        #expect(OutputPause.otherRate(than: 48_000, in: rates(48_000)) == nil)
        #expect(OutputPause.otherRate(than: 48_000, in: []) == nil)
    }

    /// A device that is still settling refuses twice. It must not be left at the other rate.
    @Test func goesBackToTheOldRateHoweverOftenItTakes() {
        var rate = 44_100.0, asked: [Double] = [], refusals = 2
        let changed = OutputPause.changeAndBack(from: 44_100, to: 48_000, hold: 0) { wanted in
            asked.append(wanted)
            if wanted == 44_100 && refusals > 0 { refusals -= 1; return false }
            rate = wanted
            return true
        }
        #expect(changed)
        #expect(asked == [48_000, 44_100, 44_100, 44_100])
        #expect(rate == 44_100)
    }

    @Test func saysSoWhenTheDeviceDoesNotTakeTheChange() {
        var asked: [Double] = []
        let changed = OutputPause.changeAndBack(from: 44_100, to: 48_000, hold: 0) { wanted in
            asked.append(wanted)
            return wanted == 44_100
        }
        #expect(!changed)
        #expect(asked == [48_000, 44_100])
    }
}
