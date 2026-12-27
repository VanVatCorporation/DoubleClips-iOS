import Foundation
import MetricKit

/// Notices when the screen stops answering while the editor is open and writes it down in Documents/Logging/freezes.txt. iOS doesn't let
/// an app read its main thread's stack, so what it was busy with comes from the system: MetricKit hands over a report with the stacks
/// after a hang, at the latest the next time the app starts. Nothing leaves the phone.
final class FreezeWatch: NSObject, MXMetricManagerSubscriber {
    static let shared = FreezeWatch()
    private static let shortest = 2.0
    private static let step = 0.25
    
    private let queue = DispatchQueue(label: "com.vanvatcorporation.doubleclips.freeze-log", qos: .utility)
    private let lock = NSLock()
    private var round = 0           // which start() a running thread belongs to; it ends when that is over
    
    /// Once, when the app starts.
    func listen() { MXMetricManager.shared.add(self) }
    
    func start() {
        lock.lock(); round += 1; let mine = round; lock.unlock()
        let thread = Thread { [weak self] in while self?.look(mine) == true { } }
        thread.name = "freeze-watch"
        thread.qualityOfService = .userInteractive    // it must get to run while everything else is busy
        thread.start()
    }
    
    func stop() { lock.lock(); round += 1; lock.unlock() }
    
    private func isRunning(_ mine: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return round == mine }
    
    private final class Answer { let lock = NSLock(); private var there = false
        func give() { lock.lock(); there = true; lock.unlock() }
        var given: Bool { lock.lock(); defer { lock.unlock() }; return there }
    }
    
    private func look(_ mine: Int) -> Bool {
        let answer = Answer()
        DispatchQueue.main.async { answer.give() }
        var waited = 0.0, last = ProcessInfo.processInfo.systemUptime, told = false
        while isRunning(mine) {
            Thread.sleep(forTimeInterval: Self.step)
            let now = ProcessInfo.processInfo.systemUptime
            waited += min(2 * Self.step, now - last)       // the app was suspended: this thread was too, that is no freeze
            last = now
            if answer.given { break }
            if !told, waited >= Self.shortest {
                told = true
                write(String(format: "The editor hasn't answered for %.1f s.", waited))
            }
        }
        if told, answer.given { write(String(format: "The editor answers again, after about %.1f s.", waited)) }
        return isRunning(mine)
    }
    
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for hang in payloads.flatMap({ $0.hangDiagnostics ?? [] }) {
            write("Report from iOS, a hang of \(hang.hangDuration):\n" + (String(data: hang.jsonRepresentation(), encoding: .utf8) ?? ""))
        }
    }
    
    private func write(_ text: String) {
        print("[Freeze] \(text)")
        let line = Data("\(Date())\n\(text)\n\n".utf8)
        queue.async {
            let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Logging")
            let file = folder.appendingPathComponent("freezes.txt")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
            if size < 1_000_000, let handle = try? FileHandle(forWritingTo: file) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: file)       // the first one, or it got too long
            }
        }
    }
}
