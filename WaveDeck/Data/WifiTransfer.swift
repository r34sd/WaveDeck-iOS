import AVFoundation
import Network
import UniformTypeIdentifiers

/// A small web page on the Wi-Fi for sending songs and videos to this iPhone. It runs only while its
/// screen is open, and every upload needs the code shown there.
@MainActor
final class WifiTransfer: ObservableObject {
    enum State: Equatable {
        case starting
        case ready(address: String)
        case failed(String)
    }

    @Published private(set) var state = State.starting
    @Published private(set) var code = ""
    @Published private(set) var received: [String] = []
    @Published private(set) var receiving: String?

    private var server: TransferServer?
    var isRunning: Bool { server != nil }

    func start(onFile: @escaping @MainActor (URL, Bool) async -> Bool) {
        stop()
        state = .starting
        received = []
        code = String(format: "%06d", Int.random(in: 0...999_999))
        let server = TransferServer(code: code) { [weak self] event in
            Task { @MainActor in
                guard let self, self.server != nil else { return }
                switch event {
                case .listening(let port):
                    if let ip = Self.wifiAddress() {
                        self.state = .ready(address: "http://\(ip):\(port)")
                    } else {
                        self.state = .failed("Connect this iPhone to Wi-Fi, then try again.")
                    }
                case .failed(let message): self.state = .failed(message)
                case .tooManyWrongCodes:
                    self.stop()
                    self.state = .failed("Too many wrong codes were entered. Try again for a new code.")
                case .receiving(let name): self.receiving = name
                case .finished: self.receiving = nil
                }
            }
        } onFile: { [weak self] url, isVideo in
            let added = await onFile(url, isVideo)
            if added { await self?.noteReceived(url.lastPathComponent) }
            return added
        }
        self.server = server
        server.start()
    }

    func stop() {
        server?.stop()
        server = nil
        receiving = nil
    }

    private func noteReceived(_ name: String) { received.insert(name, at: 0) }

    /// The iPhone's own address on Wi-Fi (en0).
    private static func wifiAddress() -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var next = first
        while let entry = next?.pointee {
            next = entry.ifa_next
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  String(cString: entry.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }
}

/// All state is used on `queue` only.
private final class TransferServer: @unchecked Sendable {
    enum Event {
        case listening(UInt16), failed(String), tooManyWrongCodes, receiving(String), finished
    }

    private static let maxBytes: Int64 = 4_000_000_000
    private static let maxWrongCodes = 10
    private let queue = DispatchQueue(label: "wavedeck.transfer")
    private let code: String
    private let onEvent: (Event) -> Void
    private let onFile: (URL, Bool) async -> Bool
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var wrongCodes = 0

    init(code: String, onEvent: @escaping (Event) -> Void, onFile: @escaping (URL, Bool) async -> Bool) {
        self.code = code
        self.onEvent = onEvent
        self.onFile = onFile
    }

    func start() { queue.async { self.listen(on: 8080) } }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            self.connections.values.forEach { $0.cancel() }
            self.connections = [:]
        }
    }

    private func listen(on port: NWEndpoint.Port) {
        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = [.cellular]
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters, on: port) else {
            return onEvent(.failed("Wi-Fi transfer couldn't start."))
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready: self.onEvent(.listening(listener.port?.rawValue ?? port.rawValue))
            case .failed(let error):
                listener.cancel()
                if port == .any { self.onEvent(.failed(error.localizedDescription)) } else { self.listen(on: .any) }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < 12 else { return connection.cancel() }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.connections[id] = nil
            default: break
            }
        }
        connection.start(queue: queue)
        readHead(connection, Data())
        // Drops callers that never finish asking.
        queue.asyncAfter(deadline: .now() + 15) { [weak self, weak connection] in
            guard let self, let connection, self.waiting.contains(id) else { return }
            connection.cancel()
        }
        waiting.insert(id)
    }

    private var waiting = Set<ObjectIdentifier>()

    private func readHead(_ connection: NWConnection, _ soFar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isDone, error in
            guard let self else { return }
            let buffer = soFar + (data ?? Data())
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.waiting.remove(ObjectIdentifier(connection))
                guard let head = HttpRequestHead(buffer[..<end.lowerBound]) else {
                    return self.reply(connection, 400, "Bad request")
                }
                self.handle(connection, head, Data(buffer[end.upperBound...]))
            } else if isDone || error != nil || buffer.count > 32_768 {
                self.waiting.remove(ObjectIdentifier(connection))
                connection.cancel()
            } else {
                self.readHead(connection, buffer)
            }
        }
    }

    private func handle(_ connection: NWConnection, _ head: HttpRequestHead, _ body: Data) {
        if head.method == "GET" && head.path == "/" { return reply(connection, 200, Self.page, type: "text/html") }
        guard head.method == "POST", head.path == "/check" || head.path == "/upload" else {
            return reply(connection, 404, "Not found")
        }
        guard head.headers["x-code"] == code else {
            wrongCodes += 1
            reply(connection, 403, "That code isn't right.")
            if wrongCodes >= Self.maxWrongCodes { onEvent(.tooManyWrongCodes) }
            return
        }
        if head.path == "/check" { return reply(connection, 200, "OK") }
        guard let length = head.contentLength, length > 0 else { return reply(connection, 411, "The file is empty.") }
        guard length <= Self.maxBytes else { return reply(connection, 413, "The file is too big.") }
        guard let name = head.query["name"].flatMap(HttpRequestHead.safeFileName),
              let type = UTType(filenameExtension: (name as NSString).pathExtension),
              type.conforms(to: .audio) || type.conforms(to: .movie) else {
            return reply(connection, 415, "Only songs and videos can be added.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = folder.appendingPathComponent(name)
        let free = (try? folder.deletingLastPathComponent().resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        if let free, free < length + 100_000_000 { return reply(connection, 507, "The iPhone doesn't have enough space.") }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            onEvent(.receiving(name))
            save(connection, body, to: handle, left: length) { [weak self] complete in
                guard let self else { return }
                try? handle.close()
                guard complete else {
                    try? FileManager.default.removeItem(at: folder)
                    self.onEvent(.finished)
                    return self.reply(connection, 500, "The transfer was interrupted.")
                }
                Task {
                    let isVideo = type.conforms(to: .movie)
                    let playable = await Self.canPlay(file, isVideo: isVideo)
                    let added = playable ? await self.onFile(file, isVideo) : false
                    try? FileManager.default.removeItem(at: folder)
                    self.queue.async {
                        self.onEvent(.finished)
                        if added { self.reply(connection, 200, "OK") }
                        else if playable { self.reply(connection, 500, "It couldn't be saved.") }
                        else { self.reply(connection, 415, "WaveDeck can't play this file.") }
                    }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            reply(connection, 500, "It couldn't be saved.")
        }
    }

    /// Writes each piece before asking for the next, so big videos don't fill the memory.
    private func save(_ connection: NWConnection, _ data: Data, to handle: FileHandle, left: Int64, done: @escaping (Bool) -> Void) {
        let piece = data.prefix(Int(min(left, Int64(data.count))))
        do { try handle.write(contentsOf: piece) } catch { return done(false) }
        let left = left - Int64(piece.count)
        if left == 0 { return done(true) }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] next, _, isDone, error in
            guard let self, let next, !next.isEmpty, error == nil, !isDone || Int64(next.count) >= left else { return done(false) }
            self.save(connection, next, to: handle, left: left, done: done)
        }
    }

    private static func canPlay(_ file: URL, isVideo: Bool) async -> Bool {
        if isVideo { return (try? await AVURLAsset(url: file).load(.isPlayable)) ?? false }
        return (try? AVAudioFile(forReading: file)) != nil
    }

    private func reply(_ connection: NWConnection, _ status: Int, _ text: String, type: String = "text/plain") {
        let body = Data(text.utf8)
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: \(type); charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
            + "X-Frame-Options: DENY\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in
            // A moment for the browser to read the answer before the connection goes away.
            self?.queue.asyncAfter(deadline: .now() + 2) { connection.cancel() }
        })
    }

    private static let page = #"""
    <!DOCTYPE html>
    <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Send to WaveDeck</title>
    <style>
    :root{color-scheme:dark}
    body{margin:0;background:#0b0f14;color:#eef2f6;font:16px/1.5 system-ui,sans-serif}
    main{max-width:560px;margin:0 auto;padding:40px 20px}
    h1{font-size:28px;margin:0 0 6px} p{color:#a5b1bd;margin:0 0 20px}
    input[type=text]{font:24px ui-monospace,monospace;letter-spacing:6px;width:9em;padding:10px 14px;border-radius:12px;border:1px solid #3a4653;background:#141b23;color:inherit}
    button,label.pick{display:inline-block;font:600 16px system-ui;padding:14px 20px;border:0;border-radius:12px;background:#ff9f43;color:#1a1005;cursor:pointer}
    :focus-visible,input:focus-visible+label{outline:3px solid #7cc4ff;outline-offset:2px}
    #drop{border:2px dashed #3a4653;border-radius:20px;padding:44px 20px;text-align:center}
    #drop.over{border-color:#ff9f43;background:#17130d}
    #files{position:absolute;opacity:0;width:1px;height:1px}
    ul{list-style:none;padding:0} li{padding:12px 0;border-bottom:1px solid #222c36;overflow-wrap:anywhere}
    li span{float:right;color:#a5b1bd;margin-left:12px} li.ok span{color:#5fd38d} li.bad span{color:#ff8a80}
    progress{width:100%;height:6px;accent-color:#ff9f43} [hidden]{display:none}
    </style></head><body><main>
    <h1>Send to WaveDeck</h1>
    <form id="login"><p>Enter the code shown on the iPhone.</p>
    <input id="code" type="text" inputmode="numeric" maxlength="6" autocomplete="off" aria-label="Code" autofocus>
    <button>Continue</button><p id="wrong" role="alert"></p></form>
    <section id="send" hidden><p>Keep the Wi-Fi transfer screen open on the iPhone until everything is sent.</p>
    <div id="drop"><input id="files" type="file" multiple accept="audio/*,video/*"><label class="pick" for="files">Choose songs or videos</label>
    <p style="margin:14px 0 0">or drop them here</p></div><ul id="list" aria-live="polite"></ul></section>
    </main><script>
    const $ = (id) => document.getElementById(id); let code = '', busy = false; const queue = [];
    $('login').onsubmit = async (e) => {
      e.preventDefault(); code = $('code').value.trim(); $('wrong').textContent = '';
      try {
        const r = await fetch('/check', { method: 'POST', headers: { 'X-Code': code } });
        if (r.ok) { $('login').hidden = true; $('send').hidden = false; } else $('wrong').textContent = await r.text();
      } catch { $('wrong').textContent = "The iPhone didn't answer. Is the Wi-Fi transfer screen still open?"; }
    };
    const add = (files) => { for (const file of files) {
      const li = document.createElement('li'), s = document.createElement('span'), p = document.createElement('progress');
      s.textContent = 'Waiting'; p.max = 1; p.value = 0; li.append(s, file.name, p); $('list').append(li);
      queue.push({ file, li, s, p }); } next(); };
    function next() {
      if (busy || !queue.length) return; busy = true;
      const { file, li, s, p } = queue.shift(), x = new XMLHttpRequest();
      const end = (ok, text) => { li.className = ok ? 'ok' : 'bad'; s.textContent = text; p.remove(); busy = false; next(); };
      x.open('POST', '/upload?name=' + encodeURIComponent(file.name)); x.setRequestHeader('X-Code', code);
      x.upload.onprogress = (e) => { p.value = e.loaded / e.total; s.textContent = e.loaded < e.total ? Math.round(100 * e.loaded / e.total) + '%' : 'Saving'; };
      x.onload = () => end(x.status === 200, x.status === 200 ? 'Added' : x.responseText);
      x.onerror = () => end(false, 'Not sent'); x.send(file);
    }
    $('files').onchange = (e) => { add([...e.target.files]); e.target.value = ''; };
    addEventListener('dragover', (e) => { e.preventDefault(); $('drop').classList.add('over'); });
    addEventListener('dragleave', (e) => { if (!e.relatedTarget) $('drop').classList.remove('over'); });
    addEventListener('drop', (e) => { e.preventDefault(); $('drop').classList.remove('over'); if (code && !$('send').hidden) add([...e.dataTransfer.files]); });
    addEventListener('beforeunload', (e) => { if (busy) e.preventDefault(); });
    </script></body></html>
    """#
}
