import Foundation

/// The page's `window.aiostreamsApp`: the desktop and Android apps' protocol (version 2), carried
/// by the renderer's port (`window.aiostreamsHost`), whose messages are JSON text both ways.
@MainActor
final class Bridge: NSObject {
    /// The port the renderer gives the page, as upstream's Apple app names it.
    static let port = "aiostreamsHost"

    /// Hands text to the page (`RendererView.send`).
    var post: (String) -> Void = { _ in }
    var onMessage: (String, [String: Any]) -> Void = { _, _ in }
    /// The page has said hello: it has started, and hears what is sent to it.
    var onConnect: () -> Void = {}
    /// Whether a page has said hello since it last loaded.
    private(set) var connected = false
    /// Scripts sent to run (`run`) whose answers are still to come, by number.
    private var waiting: [Int: (Any?) -> Void] = [:]
    private var nextRun = 0

    func pageLoading() {
        connected = false
        let dropped = waiting.values
        waiting.removeAll()
        for answer in dropped { answer(nil) }
    }

    func receive(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = json["type"] as? String
        else { return }
        switch type {
        case "hello":
            connected = true
            onConnect()
            return
        case "app-ran":
            if let id = JSON.number(json["id"]).map { Int($0) }, let answer = waiting.removeValue(forKey: id) {
                answer(json["value"] is NSNull ? nil : json["value"])
            }
            return
        default:
            break
        }
        // Streams of torrents and usenet releases, which the engine answers itself.
        if EngineHost.available, EngineHost.handles(type) {
            EngineHost.shared.receive(text)
            return
        }
        onMessage(type, json)
    }

    func send(_ message: [String: Any]) {
        guard let json = JSON.encode(message) else { return }
        post(json)
    }

    /// A message that is already JSON, such as the engine's.
    func send(json: String) {
        post(json)
    }

    /**
     * Runs a script in the page, which a web view did with `evaluateJavaScript`, and hands back what it
     * comes to: a string, number or flag, or nil (nothing, an error, or the page reloading first).
     */
    func run(_ script: String, answer: ((Any?) -> Void)? = nil) {
        var message: [String: Any] = ["type": "app-run", "script": script]
        if let answer {
            nextRun += 1
            waiting[nextRun] = answer
            message["id"] = nextRun
        }
        send(message)
    }

    private static func literal(_ value: String) -> String {
        JSON.encode(["v": value]).map { String($0.dropFirst(5).dropLast(1)) } ?? "\"\""
    }

    /// Whether the system shows times on a 24-hour clock, which the page's time format follows on Auto.
    private static var uses24HourClock: Bool {
        !(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? "").contains("a")
    }

    /// The bridge's script, built afresh for each start: its facts are read as it's built, and the clock's
    /// 12- or 24-hour choice (`hours24`) can change while the app runs.
    static func script() -> String {
        """
        (() => {
          if (window.aiostreamsApp) return;
          const port = window.\(port);
          if (!port) return;
          const listeners = new Set();
          const send = (message) => port.postMessage(JSON.stringify(message));
          const deliver = (message) => {
            for (const listener of listeners) {
              try {
                listener(message);
              } catch (error) {
                console.error(error);
              }
            }
          };
          // What the app runs in the page (Bridge.run), where a web view had evaluateJavaScript.
          const run = (message) => {
            let value = null;
            try {
              value = (0, eval)(message.script);
            } catch (error) {
              console.warn('app script: ' + error);
            }
            if (message.id === undefined) return;
            if (typeof value !== 'string' && typeof value !== 'number' && typeof value !== 'boolean') value = null;
            send({ type: 'app-ran', id: message.id, value });
          };
          port.addEventListener('message', (event) => {
            let message;
            try {
              message = JSON.parse(event.data);
            } catch {
              return;
            }
            if (message && message.type === 'app-run') run(message);
            else deliver(message);
          });
          window.aiostreamsApp = Object.freeze({
            protocol: 2,
            version: \(literal(AppInfo.version)),
            platform: 'ios',
            // Draws its video small where the page says (player-frame), for the mini player.
            miniPlayer: true,
            // Picture in Picture, which shows the player's button for it.
            pip: true,
            // Built with TrueHD Atmos and DTS:X height channels, which links LibTrueHD (the page's credits).
            heightChannels: \(AppInfo.heightChannels),
            // What the page may ask of the player, and the settings it shows for it. The stats overlay
            // is the app's own, drawn over the video, and Picture in Picture is AVKit's, over
            // AetherEngine. No passthrough: iOS sends Dolby over AirPlay or HDMI itself. No buffer
            // size: the player sizes its buffer itself.
            player: {
              // anyFormat: AetherEngine opens any container and codec, so a server sends the file itself
              // (device-profile.ts) rather than converting what a browser's video couldn't play, as upstream's
              // Apple app and the Apple TV app say.
              features: ['audio', 'chapters', 'headers', 'upscaling', 'stats', 'pictureInPicture', 'miniPlayer', 'anyFormat'],
              options: [
                'hardware-decoding',
                'dolby-vision',
                'audio-channels',
                'dialogue-boost',
                'night-mode',
                'audio-delay',
                'background-play',
                'hdr-subtitle-brightness',
              ],
            },
            // Torrents and usenet releases, streamed by AIOStreams' engine inside the app.
            torrents: \(EngineHost.available ? "true" : "false"),
            usenet: \(EngineHost.available ? "true" : "false"),
            // The bottom bar drawn as the system's Liquid glass, where that's the chosen glass (iOS 26).
            nativeBar: \(NativeBar.available ? "true" : "false"),
            // Search's microphone, where the system has a speech recogniser for the device's language.
            voice: \(VoiceSearch.available ? "true" : "false"),
            hours24: \(Self.uses24HourClock ? "true" : "false"),
            device: \(literal(AppInfo.deviceName)),
            deviceId: \(literal(AppInfo.deviceId)),
            send,
            subscribe(listener) {
              listeners.add(listener);
              return () => listeners.delete(listener);
            },
          });
          // Errors go to the app's log, which problem reports read.
          const MAX_REPORTS = 100;
          let reports = 0;
          let lastReport = '';
          const describe = (value) => {
            if (value instanceof Error) return value.stack || value.name + ': ' + value.message;
            if (typeof value === 'string') return value;
            try {
              return JSON.stringify(value);
            } catch {
              return String(value);
            }
          };
          const report = (message) => {
            if (!message || message === lastReport || reports >= MAX_REPORTS) return;
            lastReport = message;
            reports++;
            send({ type: 'web-error', message });
          };
          window.addEventListener('error', (e) =>
            report(e.error ? describe(e.error) : e.message + ' (' + e.filename + ':' + e.lineno + ')')
          );
          window.addEventListener('unhandledrejection', (e) => report('unhandled rejection: ' + describe(e.reason)));
          const consoleError = console.error;
          console.error = (...args) => {
            report(args.map(describe).join(' '));
            consoleError.apply(console, args);
          };
          send({ type: 'hello' });
        })();
        """
    }
}
