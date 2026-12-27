import AVFoundation
import SwiftUI
import WebKit
import os

/// One web player that keeps going while you use the rest of WaveDeck.
@MainActor
final class WebPlayer: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    @Published private(set) var app: WebApp?
    @Published private(set) var isLoading = false
    @Published private(set) var failure: String?
    var willPlay: () -> Void = {}
    private(set) var webView: WKWebView?

    @Published private(set) var equalizer = WebEqualizer.State.idle
    private var sound = SoundSettings()
    /// Frames that have played something. Pages often keep their player in an inner frame.
    private var frames: [WKFrameInfo] = []
    /// What worked for each app on this iOS version. YouTube's normal format gives only silence.
    private var stages = (UserDefaults.standard.dictionary(forKey: WebPlayer.stagesKey) as? [String: String])
        ?? ["youtube": WebEqualizer.Stage.simple.rawValue] {
        didSet { UserDefaults.standard.set(stages, forKey: Self.stagesKey) }
    }
    private static let stagesKey = "cloud_eq_stages_\(UIDevice.current.systemVersion)"
    private static let log = Logger(subsystem: "WaveDeck", category: "CloudEQ")

    /// Breaks the link WebKit keeps to its message handler, which would otherwise leak this object.
    private final class Relay: NSObject, WKScriptMessageHandler {
        weak var target: WebPlayer?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(controller, didReceive: message)
        }
    }

    func open(_ next: WebApp) {
        guard let url = URL(string: next.url) else { return }
        if next != app {
            close()
            let relay = Relay()
            relay.target = self
            let config = WKWebViewConfiguration()
            config.allowsInlineMediaPlayback = true
            config.mediaTypesRequiringUserActionForPlayback = []
            config.userContentController.add(relay, name: "wavedeck")
            let view = WKWebView(frame: .zero, configuration: config)
            view.navigationDelegate = self
            view.uiDelegate = self
            view.allowsBackForwardNavigationGestures = true
            webView = view
            app = next
            installScript(in: view.configuration.userContentController)
            equalizer = stage == .off ? .silent : .idle
            try? AVAudioSession.sharedInstance().setCategory(.playback)
        }
        failure = nil
        webView?.load(URLRequest(url: url))
    }

    func close() {
        webView?.pauseAllMediaPlayback(completionHandler: nil)
        webView?.stopLoading()
        webView = nil
        app = nil
        frames = []
        equalizer = .idle
        isLoading = false
        failure = nil
    }

    func pause() { webView?.pauseAllMediaPlayback(completionHandler: nil) }
    func back() { webView?.goBack() }
    func reload() {
        failure = nil
        if webView?.url == nil, let app { open(app) } else { webView?.reload() }
    }

    func apply(_ next: SoundSettings) {
        sound = next
        frames.forEach(sendSound)
    }

    var stage: WebEqualizer.Stage { app.flatMap { stages[$0.id] }.flatMap(WebEqualizer.Stage.init) ?? .normal }

    /// Reopens the current page another way.
    func use(_ next: WebEqualizer.Stage) {
        guard let app, let webView else { return }
        stages[app.id] = next.rawValue
        equalizer = next == .off ? .silent : .idle
        installScript(in: webView.configuration.userContentController)
        webView.reload()
    }

    private func installScript(in controller: WKUserContentController) {
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: WebEqualizer.script(stage), injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false))
    }

    private func sendSound(to frame: WKFrameInfo) {
        let call = WebEqualizer.call(sound, allowed: stage != .off)
        webView?.evaluateJavaScript(call, in: frame, in: .page, completionHandler: nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView, let app, let text = message.body as? String else { return }
        Self.log.notice("\(app.id, privacy: .public): \(text, privacy: .public)")
        if text == "playing" {
            willPlay()
            frames.append(message.frameInfo)
            if frames.count > 8 { frames.removeFirst() }
            sendSound(to: message.frameInfo)
        } else if let state = WebEqualizer.State(rawValue: text), stage != .off {
            // Only a fresh page gives the sound back.
            if state == .silent || state == .failed { use(stage == .normal ? .simple : .off) } else { equalizer = state }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Stay in WaveDeck instead of jumping to the YouTube or Spotify app.
        let scheme = action.request.url?.scheme?.lowercased() ?? ""
        decisionHandler(["http", "https", "about", "blob", "data"].contains(scheme) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil { webView.load(action.request) }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { isLoading = true }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { frames = [] }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { isLoading = false }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    private func fail(_ error: Error) {
        isLoading = false
        let code = (error as NSError).code
        if code != NSURLErrorCancelled && code != 102 { failure = error.localizedDescription }
    }
}

private struct WebContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

struct CloudView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.palette) private var palette
    @ObservedObject var web: WebPlayer
    @State private var adding = false

    var body: some View {
        if let app = web.app, let view = web.webView {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    icon("chevron.left", "Back", web.back)
                    icon("arrow.clockwise", "Reload", web.reload)
                    Spacer()
                    VStack(spacing: 1) {
                        Text(app.name).font(.body(16)).foregroundStyle(palette.text)
                        if let status = equalizerStatus { Text(status).font(.body(11)).foregroundStyle(palette.secondary) }
                    }
                    .lineLimit(1)
                    Spacer()
                    if web.stage == .off {
                        icon("slider.vertical.3", "Try the equalizer again") { web.use(.simple) }
                    } else if web.stage == .simple {
                        icon("sparkles.tv", "Use the normal player, without the equalizer") { web.use(.off) }
                    }
                    if web.isLoading { ProgressView().frame(width: 44, height: 44) } else { Color.clear.frame(width: 44, height: 44) }
                    icon("xmark", "Close \(app.name)", web.close)
                }
                .padding(.horizontal, 8)
                if let failure = web.failure {
                    VStack(spacing: 12) {
                        Text("\(app.name) didn't open").font(.body(17)).foregroundStyle(palette.text)
                        Note(failure)
                        Button("Try again", action: web.reload).font(.body(16)).frame(minHeight: 44)
                    }
                    .padding(24)
                    .frame(maxHeight: .infinity)
                } else {
                    WebContainer(webView: view).id(app.id)
                }
            }
        } else {
            Page(title: "Cloud") {
                ForEach(WebApp.builtIn + model.saved.webApps) { row($0) }
                Button { adding = true } label: {
                    Label("Add a web app", systemImage: "plus").font(.body(16)).foregroundStyle(palette.wave)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(palette.waveSoft, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
                Note("These are the services' own websites. WaveDeck's equalizer works where the site and iOS allow it; the bar above the site shows when it's on.")
            }
            .sheet(isPresented: $adding) {
                AddWebApp().environment(\.palette, palette).tint(palette.accent)
            }
        }
    }

    private var equalizerStatus: String? {
        switch web.equalizer {
        case .idle: return nil
        case .on: return model.saved.sound.eqEnabled || model.saved.sound.spatial8d ? "EQ on" : "EQ off"
        case .silent, .failed, .busy: return "EQ can't reach this site"
        case .protected: return "No EQ: protected music"
        }
    }

    private func row(_ app: WebApp) -> some View {
        HStack(spacing: 0) {
            Button { web.open(app) } label: {
                HStack(spacing: 14) {
                    Text(String(app.name.prefix(1))).font(.display(20)).foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .background(Color(hex: app.colorHex), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.name).font(.body(16)).foregroundStyle(palette.text)
                        Text(app.detail).font(.body(13)).foregroundStyle(palette.secondary)
                    }
                    Spacer(minLength: 0)
                    if !app.isCustom { Image(systemName: "chevron.right").foregroundStyle(palette.secondary) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if app.isCustom {
                Button { model.saved.webApps.removeAll { $0.id == app.id } } label: {
                    Image(systemName: "trash").foregroundStyle(palette.secondary).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Remove \(app.name)")
            }
        }
        .padding(12)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func icon(_ name: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 17, weight: .semibold)).foregroundStyle(palette.text)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel(label)
    }
}

private struct AddWebApp: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""

    private var url: URL? {
        let text = address.trimmingCharacters(in: .whitespaces)
        let full = text.contains("://") ? text : "https://" + text
        guard let url = URL(string: full), ["http", "https"].contains(url.scheme ?? ""),
              url.host?.contains(".") == true else { return nil }
        return url
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                TextField("Web address, like deezer.com", text: $address)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            .navigationTitle("Add a web app")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        guard let url else { return }
                        let title = name.trimmingCharacters(in: .whitespaces)
                        model.saved.webApps.append(WebApp(id: UUID().uuidString, name: title.isEmpty ? url.host ?? "Web app" : title,
                                                          url: url.absoluteString, isCustom: true))
                        dismiss()
                    }
                    .disabled(url == nil)
                }
            }
        }
        .presentationDetents([.medium])
    }
}
