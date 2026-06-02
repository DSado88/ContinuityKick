import CoreAudio
import Darwin

/// Detects whether `avconferenced` is actively carrying call audio.
///
/// `avconferenced` is a shared daemon: it handles BOTH Continuity Camera transport
/// AND FaceTime/Phone call audio. Other apps (e.g. Orchid) capture the remote party
/// of a call by tapping `avconferenced` by PID via CoreAudio ProcessTap. If we kill
/// it for camera recovery during a live call, we break their capture and the call's
/// PID changes underneath them.
///
/// So before killing `avconferenced` we ask CoreAudio whether that process is running
/// an input stream right now. Idle (no call), the daemon reports not-running; during a
/// FaceTime/Phone call it's actively doing audio I/O. This is the lightweight signal
/// — no ProcessTap/aggregate device required.
///
/// Conservative by design: any uncertainty returns `false` (not in a call), so a flaky
/// probe never *blocks* camera recovery — we only spare the kill when we're confident.
enum CallAudioProbe {
    static func isAvconferencedInCall() -> Bool {
        guard let pid = avconferencedPID() else { return false }
        guard let object = processObject(forPID: pid), object != AudioObjectID(kAudioObjectUnknown) else {
            return false
        }
        return isRunningInput(object)
    }

    // MARK: - PID lookup (libproc)

    private static func avconferencedPID() -> pid_t? {
        let needed = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard needed > 0 else { return nil }
        let capacity = Int(needed) / MemoryLayout<pid_t>.stride + 32
        var pids = [pid_t](repeating: 0, count: capacity)
        let written = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids,
                                    Int32(capacity * MemoryLayout<pid_t>.stride))
        guard written > 0 else { return nil }
        let count = Int(written) / MemoryLayout<pid_t>.stride

        var nameBuf = [CChar](repeating: 0, count: 1024)
        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }
            let len = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
            if len > 0, String(cString: nameBuf) == "avconferenced" {
                return pid
            }
        }
        return nil
    }

    // MARK: - CoreAudio process object

    private static func processObject(forPID pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var inPID = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &inPID,
            &size,
            &object
        )
        return status == noErr ? object : nil
    }

    private static func isRunningInput(_ object: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(object, &address) else { return false }
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &running)
        return status == noErr && running != 0
    }
}
