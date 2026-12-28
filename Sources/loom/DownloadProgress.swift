import Foundation
import Synchronization

/// What `loom pull` shows in the terminal while it runs.
final class DownloadProgress: NSObject, URLSessionTaskDelegate {
    private struct State {
        /// Bytes that came over the network, without the piece on its way.
        var received = 0
        /// Brings the next piece.
        var task: URLSessionTask?
    }

    private static let width = 24

    private let total: Int
    /// The part of `total` that an earlier run left on disk.
    private let saved: Int
    private let state = Mutex(State())

    init(total: Int, saved: Int) {
        self.total = total
        self.saved = saved
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        state.withLock { $0.task = task }
    }

    /// Counts a piece that has arrived whole.
    func add(_ bytes: Int) {
        state.withLock {
            $0.received += bytes
            $0.task = nil
        }
    }

    func run() async {
        // In a file, every redraw would be one more line.
        guard isatty(STDERR_FILENO) == 1 else { return }
        defer { hidePanel() }
        var samples: [(time: ContinuousClock.Instant, received: Int)] = []
        while !Task.isCancelled {
            let state = self.state.withLock { $0 }
            let received = state.received + Int(state.task?.countOfBytesReceived ?? 0)
            // The clock starts with the first byte, not while an earlier download is being checked.
            if received > 0 { samples.append((.now, received)) }
            // Ten seconds make a steady number that still follows the network.
            if samples.count > 40 { samples.removeFirst() }

            let done = min(saved + received, total)
            let filled = Self.width * done / total
            var line = "  " + String(repeating: "█", count: filled)
                + String(repeating: "░", count: Self.width - filled)
                + String(format: " %3ld%%", 100 * done / total)
                + String(format: "  %.2f of %.2f GB", Double(done) / 1e9, Double(total) / 1e9)
            if let first = samples.first, let last = samples.last, last.received > first.received {
                let speed = Double(last.received - first.received) / (last.time - first.time).seconds
                let left = Duration.seconds(Double(total - done) / speed)
                let units = Duration.UnitsFormatStyle.units(
                    allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2)
                line += String(format: "  %.1f MB/s", speed / 1e6) + "  \(left.formatted(units)) left"
            }
            showPanel([line])
            // Only cancellation cuts the sleep short, and the loop checks for it.
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}
