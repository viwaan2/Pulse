import Foundation
import CoreServices

private final class EventSink {
    let receive: (Set<String>?) -> Void
    init(_ receive: @escaping (Set<String>?) -> Void) { self.receive = receive }
}

// File events can arrive in bursts or in the middle of a directory scan.
// Deliver on the same serial queue as SQLite so no update can race startup.
final class IndexSession: @unchecked Sendable {
    // A settings change must drain the old session before rewriting its cache.
    private static let catalogQueue = DispatchQueue(label: "pulse.catalog", qos: .utility)
    private let queue = IndexSession.catalogQueue
    // Only this queue creates, starts and stops the stream. Registration may
    // block while macOS resolves access to a watched folder.
    private let watchQueue = DispatchQueue(label: "pulse.events", qos: .utility)
    private var index: DirectoryIndex?
    private var stream: FSEventStreamRef?
    private var fallback: DispatchSourceTimer?
    private let publish: @Sendable (IndexSnapshot, Bool, Bool) -> Void
    private let watch: Bool

    init(watch: Bool = true, publish: @escaping @Sendable (IndexSnapshot, Bool, Bool) -> Void) {
        self.publish = publish
        self.watch = watch
    }

    func start(roots: [URL], includeApps: Bool, cache: URL?) {
        queue.async { [self] in
            let current = DirectoryIndex(roots: roots, includeApps: includeApps, history: History.load(),
                                         cache: cache)
            index = current
            if watch {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(200))
                timer.setEventHandler { [weak self] in self?.apply(nil) }
                timer.resume()
                fallback = timer
            }
            current.reconcile { self.publish($0, true, self.fallback != nil) }
            publish(current.snapshot, false, fallback != nil)
            guard watch else { return }
            let paths = current.watched
            watchQueue.async { [self] in
                guard startEvents(paths) else { return }
                queue.async { [self] in
                    guard let index else { return }
                    fallback?.cancel()
                    fallback = nil
                    // Cover changes made between the first scan and registration.
                    index.reconcile()
                    publish(index.snapshot, false, false)
                }
            }
        }
    }

    func refresh() {
        queue.async { [self] in
            guard let index else { return }
            index.reconcile(force: true)
            publish(index.snapshot, false, fallback != nil)
        }
    }

    func record(_ url: URL) {
        queue.async { [self] in
            guard let index else { return }
            index.record(url)
            publish(index.snapshot, false, fallback != nil)
        }
    }

    private func apply(_ paths: Set<String>?) {
        guard let index else { return }
        let before = index.revision
        if let paths { index.update(directories: paths) }
        else { index.reconcile() }
        if before != index.revision { publish(index.snapshot, false, fallback != nil) }
    }

    private func startEvents(_ paths: [String]) -> Bool {
        guard !paths.isEmpty else { return false }
        let sink = EventSink { [weak self] in self?.apply($0) }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(sink).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                return UnsafeRawPointer(Unmanaged<EventSink>.fromOpaque(ptr).retain().toOpaque())
            }, release: { ptr in
                if let ptr { Unmanaged<EventSink>.fromOpaque(ptr).release() }
            }, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        let callback: FSEventStreamCallback = { _, context, count, paths, flags, _ in
            guard let context else { return }
            let sink = Unmanaged<EventSink>.fromOpaque(context).takeUnretainedValue()
            let strings = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            let reset = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged |
                               kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
                               kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagMount |
                               kFSEventStreamEventFlagUnmount)
            let structural = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved |
                                    kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemChangeOwner)
            var parents = Set<String>()
            for i in 0..<count {
                if flags[i] & reset != 0 { sink.receive(nil); return }
                if flags[i] & structural == 0 { continue }
                let path = String(cString: strings[i])
                parents.insert((path as NSString).deletingLastPathComponent)
                if flags[i] & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 { parents.insert(path) }
            }
            if !parents.isEmpty { sink.receive(parents) }
        }
        let created = withExtendedLifetime(sink) {
            FSEventStreamCreate(nil, callback, &context, paths as CFArray,
                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.35, flags)
        }
        guard let created else { return false }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return false
        }
        stream = created
        return true
    }

    func stop() {
        queue.async { [self] in
            watchQueue.async { [self] in
                guard let stream else { return }
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                self.stream = nil
            }
            fallback?.cancel()
            fallback = nil
            index = nil
        }
    }
}
