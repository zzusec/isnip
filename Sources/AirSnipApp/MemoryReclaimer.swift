import Darwin
import Foundation

/// Coalesced memory-relief scheduler that returns unused malloc heap pages to macOS
/// after heavy overlays, pins, longshot sessions, or transient windows close.
@MainActor
public enum MemoryReclaimer {
    private static var pendingWork: DispatchWorkItem?

    public static func schedule(delay: TimeInterval = 0.5) {
        pendingWork?.cancel()
        let work = DispatchWorkItem {
            MainActor.assumeIsolated {
                pendingWork = nil
                _ = malloc_zone_pressure_relief(nil, 0)
            }
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
