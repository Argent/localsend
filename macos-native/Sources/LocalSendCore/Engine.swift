import CBridge
import Foundation

public protocol EngineClient: AnyObject {
    var onEvent: (EngineEvent) -> Void { get set }
    /// Starts the engine, or restarts it with a new configuration.
    func start(_ config: EngineConfig)
    func send(_ command: EngineCommand)
    /// Stops the engine and waits until it released its ports.
    func stop()
    /// Creates the identity of a new device, as JSON.
    func generateIdentity() -> String?
}

/// The LocalSend core, see `bridge/`.
public final class Engine: EngineClient {
    public var onEvent: (EngineEvent) -> Void = { _ in }
    private let host = EngineHost()
    private var generation = 0

    public init() {}

    public func start(_ config: EngineConfig) {
        generation += 1
        let generation = generation
        host.start(config) { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Late events of an engine that was replaced.
                    guard let self, self.generation == generation else { return }
                    self.onEvent(event)
                }
            }
        }
    }

    public func send(_ command: EngineCommand) { host.send(command) }

    public func stop() {
        generation += 1
        host.stop()
    }

    public func generateIdentity() -> String? {
        guard let json = localsend_generate_identity() else { return nil }
        defer { localsend_free_string(json) }
        return String(cString: json)
    }
}

/// Starting and stopping blocks, so all calls into the bridge run on a queue.
private nonisolated final class EngineHost: @unchecked Sendable {
    private final class Sink {
        let deliver: @Sendable (EngineEvent) -> Void
        init(_ deliver: @escaping @Sendable (EngineEvent) -> Void) { self.deliver = deliver }
    }

    private let queue = DispatchQueue(label: "localsend.engine")
    private var engine: UnsafeMutableRawPointer?
    private var sink: Sink?

    func start(_ config: EngineConfig, deliver: @escaping @Sendable (EngineEvent) -> Void) {
        queue.async { [self] in
            stopNow()
            let sink = Sink(deliver)
            self.sink = sink
            let json = String(decoding: try! JSONEncoder().encode(config), as: UTF8.self)
            engine = localsend_start(
                json,
                { context, json in
                    guard let context, let json else { return }
                    let sink = Unmanaged<Sink>.fromOpaque(context).takeUnretainedValue()
                    let data = Data(bytes: json, count: strlen(json))
                    do {
                        sink.deliver(try JSONDecoder().decode(EngineEvent.self, from: data))
                    } catch {
                        NSLog("LocalSend: invalid engine event: %@", "\(error)")
                    }
                }, Unmanaged.passUnretained(sink).toOpaque())
        }
    }

    func send(_ command: EngineCommand) {
        queue.async { [self] in
            guard let engine else { return }
            localsend_command(engine, command.json)
        }
    }

    func stop() { queue.sync { stopNow() } }

    private func stopNow() {
        if let engine { localsend_stop(engine) }
        engine = nil
        sink = nil
    }
}
