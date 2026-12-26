import CFlashCore
import Foundation
import Shared

/// Holds the main-actor handler the C callback hops to. The core may call the
/// callback on any thread; `DispatchQueue.main` keeps events in order.
private final class CoreEventSink: @unchecked Sendable {
    var handler: (@MainActor @Sendable (CoreEvent) -> Void)?
}

private let flashCoreCallback: @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafePointer<CChar>?,
    Int
) -> Void = { context, json, length in
    guard let context, let json, length > 0 else { return }
    let sink = Unmanaged<CoreEventSink>.fromOpaque(context).takeUnretainedValue()
    let data = Data(bytes: UnsafeRawPointer(json), count: length)
    guard let event = try? CoreEventDecoder.decode(data) else { return }
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            sink.handler?(event)
        }
    }
}

/// Wraps the four C functions and delivers typed `CoreEvent`s on the main
/// actor. Sending never blocks: each call encodes JSON and returns.
public final class CoreClient: @unchecked Sendable {
    private let pointer: OpaquePointer?
    private let sink: CoreEventSink

    public init(onEvent: @escaping @MainActor @Sendable (CoreEvent) -> Void) {
        let sink = CoreEventSink()
        sink.handler = onEvent
        self.sink = sink
        let context = Unmanaged.passUnretained(sink).toOpaque()
        self.pointer = flash_core_new(flashCoreCallback, context)
    }

    deinit {
        if let pointer {
            flash_core_free(pointer)
        }
    }

    /// The core's version, read from the C ABI.
    public static var version: String {
        guard let raw = flash_core_version() else { return "" }
        return String(cString: raw)
    }

    /// Sends one message. False means the core rejected it; an `error` event
    /// explains why.
    @discardableResult
    public func send(_ message: JSONValue) -> Bool {
        guard let pointer else { return false }
        guard let data = try? JSONEncoder().encode(message) else { return false }
        let result: Int32 = data.withUnsafeBytes { buffer in
            let bytes = buffer.bindMemory(to: CChar.self)
            return flash_core_send(pointer, bytes.baseAddress, bytes.count)
        }
        return result == 0
    }

    @discardableResult
    public func hello(tools: [String], shell: String = "macos") -> Bool {
        send(ClientMessage.hello(shell: shell, tools: tools))
    }

    @discardableResult
    public func config(
        brain: BrainConfigMessage?,
        settings: JSONObject,
        speech: SpeechConfigMessage? = nil
    ) -> Bool {
        send(ClientMessage.config(brain: brain, settings: settings, speech: speech))
    }

    @discardableResult
    public func brainModels(id: String, brain: BrainConfigMessage) -> Bool {
        send(ClientMessage.brainModels(id: id, brain: brain))
    }

    @discardableResult
    public func sessionStart() -> Bool {
        send(ClientMessage.sessionStart)
    }

    @discardableResult
    public func sessionStop(_ reason: StopReason) -> Bool {
        send(ClientMessage.sessionStop(reason))
    }

    @discardableResult
    public func userPartial(_ text: String) -> Bool {
        send(ClientMessage.userPartial(text))
    }

    @discardableResult
    public func userFinal(_ text: String) -> Bool {
        send(ClientMessage.userFinal(text))
    }

    @discardableResult
    public func userInterrupt() -> Bool {
        send(ClientMessage.userInterrupt)
    }

    @discardableResult
    public func userAudio(pcm16: Data, rate: Int) -> Bool {
        send(ClientMessage.userAudio(pcm16: pcm16, rate: rate))
    }

    @discardableResult
    public func userFrame(jpeg: Data, width: Int, height: Int) -> Bool {
        send(ClientMessage.userFrame(jpeg: jpeg, width: width, height: height))
    }

    @discardableResult
    public func speechTranscribe(
        id: String,
        pcm16: Data,
        rate: Int,
        language: String? = nil
    ) -> Bool {
        send(
            ClientMessage.speechTranscribe(
                id: id,
                pcm16: pcm16,
                rate: rate,
                language: language
            )
        )
    }

    @discardableResult
    public func speechSynthesize(
        id: String,
        text: String,
        voice: String? = nil
    ) -> Bool {
        send(ClientMessage.speechSynthesize(id: id, text: text, voice: voice))
    }

    @discardableResult
    public func toolResult(
        id: String,
        ok: Bool,
        output: JSONValue? = nil,
        error: String? = nil
    ) -> Bool {
        send(ClientMessage.toolResult(id: id, ok: ok, output: output, error: error))
    }

    @discardableResult
    public func confirmResult(id: String, allow: Bool) -> Bool {
        send(ClientMessage.confirmResult(id: id, allow: allow))
    }
}
