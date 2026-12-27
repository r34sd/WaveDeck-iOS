import Foundation

/// The equalizer for Cloud apps. Their sound is made by the web page, so it can't go through `DspCore`;
/// this script builds a close copy of it (simpler 8D and limiter) inside the page.
enum WebEqualizer {
    enum State: String {
        case idle, on
        /// The simple format didn't load.
        case failed
        /// The page plays, but iOS gives the equalizer only silence.
        case silent
        /// Copy-protected sound, which is left alone.
        case protected
        /// The page already uses its sound in another way.
        case busy
    }

    /// How a Cloud app is opened. Each step is tried when the one before gave only silence.
    enum Stage: String {
        case normal
        /// The page is told streaming (MediaSource) isn't available, so it picks a plain file if it has
        /// one. iOS passes that sound on, but the picture is often only 360p.
        case simple
        /// Normal page, no equalizer.
        case off
    }

    static func script(_ stage: Stage) -> String { (stage == .simple ? simpleFormat : "") + script }

    private static let simpleFormat = #"""
    (function () {
      if (window.__wavedeckSimple) return;
      window.__wavedeckSimple = true;
      for (const name of ['MediaSource', 'ManagedMediaSource', 'WebKitMediaSource']) {
        try { Object.defineProperty(window, name, { value: undefined, configurable: true, writable: true }); } catch (e) {}
      }
      // Sound from another server is only passed on when it is asked for this way.
      const media = HTMLMediaElement.prototype;
      const ask = (el) => { if (el.crossOrigin === null) el.crossOrigin = 'anonymous'; };
      const src = Object.getOwnPropertyDescriptor(media, 'src');
      Object.defineProperty(media, 'src', {
        configurable: true, enumerable: true, get: src.get,
        set(value) { ask(this); src.set.call(this, value); },
      });
      const setAttribute = media.setAttribute;
      media.setAttribute = function (name, value) {
        if (String(name).toLowerCase() === 'src') ask(this);
        return setAttribute.call(this, name, value);
      };
      const load = media.load;
      media.load = function () { ask(this); return load.call(this); };
      // Players made with new Audio(url) or written into the page's HTML.
      const play = media.play;
      media.play = function () { ask(this); return play.call(this); };
      document.addEventListener('loadstart', (e) => { if (e.target instanceof HTMLMediaElement) ask(e.target); }, true);
    })();

    """#

    /// The call that hands the current settings to the script.
    static func call(_ sound: SoundSettings, allowed: Bool) -> String {
        let dsp = sound.dsp
        let settings: [String: Any] = [
            "active": allowed && (sound.eqEnabled || sound.spatial8d),
            "bands": dsp.bandLevelsMb.map { Double($0) / 100 },
            "bass": Double(dsp.bassStrength) * 15 / 1000,
            "preamp": pow(10, Double(dsp.loudnessGainMb) / 2000),
            "widen": Double(dsp.widenStrength) / 1000,
            "spatial": dsp.spatial8dEnabled,
            "period": dsp.spatial8dPeriodSec,
            "depth": dsp.spatial8dDepth,
            "volume": Double(sound.outputVolume),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: settings),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return "window.__wavedeckEq && window.__wavedeckEq(\(json)); null"
    }

    /// Runs in every frame before the page's own code. It touches nothing until the app answers a
    /// "playing" message with settings.
    private static let script = #"""
    (function () {
      if (window.__wavedeckEq) return;
      const FREQS = [60, 150, 400, 1000, 2400, 5000];
      const seen = new Set(), wired = new Map(), refused = new WeakSet();
      let ctx = null, graph = null, config = null;
      const post = (type) => window.webkit.messageHandlers.wavedeck.postMessage(type);

      function build() {
        const g = {};
        const gain = (v) => { const n = ctx.createGain(); n.gain.value = v; return n; };
        // Always stereo, so mono sound reaches both ears.
        g.input = gain(1);
        g.input.channelCount = 2;
        g.input.channelCountMode = 'explicit';
        g.bands = FREQS.map((f, i) => {
          const n = ctx.createBiquadFilter();
          n.type = i === FREQS.length - 1 ? 'highshelf' : 'peaking';
          n.frequency.value = f;
          n.Q.value = 0.9;
          n.gain.value = 0;
          return n;
        });
        g.bass = ctx.createBiquadFilter();
        g.bass.type = 'peaking';
        g.bass.frequency.value = 90;
        g.bass.Q.value = 0.7;
        g.bass.gain.value = 0;
        g.preamp = gain(1);
        // Stereo width: each side is itself plus a share of the other.
        const split = ctx.createChannelSplitter(2), merge = ctx.createChannelMerger(2);
        g.same = [gain(1), gain(1)];
        g.cross = [gain(0), gain(0)];
        for (const c of [0, 1]) {
          split.connect(g.same[c], c); g.same[c].connect(merge, 0, c);
          split.connect(g.cross[c], c); g.cross[c].connect(merge, 0, 1 - c);
        }
        g.pan = ctx.createStereoPanner();
        g.turn = gain(0);
        g.turn.connect(g.pan.pan);
        const limit = ctx.createDynamicsCompressor();
        limit.threshold.value = -1;
        limit.knee.value = 0;
        limit.ratio.value = 20;
        limit.attack.value = 0.001;
        limit.release.value = 0.08;
        g.volume = gain(1);
        [g.input, ...g.bands, g.bass, g.preamp, split].reduce((a, b) => { a.connect(b); return b; });
        [merge, g.pan, limit, g.volume, ctx.destination].reduce((a, b) => { a.connect(b); return b; });
        return g;
      }

      function update() {
        if (!graph) return;
        const set = (param, value) => param.setTargetAtTime(value, ctx.currentTime, 0.03);
        graph.bands.forEach((n, i) => set(n.gain, config.bands[i] || 0));
        set(graph.bass.gain, config.bass);
        set(graph.preamp.gain, config.preamp);
        // The width and 8D's narrowing are both a mid/side balance: side is scaled by s.
        const s = (1 + config.widen) * (config.spatial ? 1 - 0.6 * config.depth : 1);
        graph.same.forEach((n) => set(n.gain, (1 + s) / 2));
        graph.cross.forEach((n) => set(n.gain, (1 - s) / 2));
        if (config.spatial && !graph.lfo) {
          graph.lfo = ctx.createOscillator(); // starts in front of the listener
          graph.lfo.connect(graph.turn);
          graph.lfo.frequency.value = 1 / config.period;
          graph.lfo.start();
        } else if (!config.spatial && graph.lfo) {
          graph.lfo.stop();
          graph.lfo.disconnect();
          graph.lfo = null;
        }
        if (graph.lfo) set(graph.lfo.frequency, 1 / config.period);
        set(graph.turn.gain, config.spatial ? 0.88 * config.depth : 0);
        set(graph.volume.gain, config.volume);
      }

      const audible = (el) => !el.paused && !el.muted && el.volume > 0 && el.readyState >= 3;

      /// Listens for real sound; four seconds of exact silence means iOS isn't passing it on.
      function probe(el) {
        const entry = wired.get(el);
        if (entry.src === el.currentSrc) return;
        entry.src = el.currentSrc;
        clearInterval(entry.timer);
        const samples = new Float32Array(entry.meter.fftSize);
        let last = el.currentTime, quiet = 0;
        entry.timer = setInterval(() => {
          const moved = el.currentTime !== last;
          last = el.currentTime;
          if (!audible(el) || !moved || ctx.state !== 'running') return;
          entry.meter.getFloatTimeDomainData(samples);
          if (samples.some((v) => v !== 0)) { clearInterval(entry.timer); post('on'); }
          else if (++quiet >= 16) { clearInterval(entry.timer); post('silent'); }
        }, 250);
      }

      function attach(el) {
        if (wired.has(el)) return probe(el);
        if (refused.has(el) || !audible(el)) return;
        if (el.mediaKeys || el.webkitKeys) { refused.add(el); return post('protected'); }
        if (!ctx) {
          ctx = new (window.AudioContext || window.webkitAudioContext)();
          ctx.addEventListener('statechange', refresh);
        }
        // Taking the sound before the context runs would mute the page.
        if (ctx.state !== 'running') { ctx.resume().catch(() => {}); return; }
        if (!graph) graph = build();
        let node;
        try { node = ctx.createMediaElementSource(el); } catch (e) { refused.add(el); return post('busy'); }
        const meter = ctx.createAnalyser();
        node.connect(meter);
        node.connect(graph.input);
        wired.set(el, { node, meter, src: null, timer: 0 });
        update();
        probe(el);
      }

      function refresh() {
        if (ctx && ctx.state !== 'running' && [...wired.keys()].some((el) => !el.paused)) ctx.resume().catch(() => {});
        if (config && config.active) seen.forEach(attach);
      }

      function watch(el) {
        if (seen.has(el)) return;
        seen.add(el);
        el.addEventListener('playing', () => { post('playing'); refresh(); });
        el.addEventListener('volumechange', refresh);
        el.addEventListener('error', () => {
          if (window.__wavedeckSimple && el.currentSrc && el.error && el.error.code !== 1) post('failed');
        });
      }

      // Many music sites play from an element that is never put on the page.
      const play = HTMLMediaElement.prototype.play;
      HTMLMediaElement.prototype.play = function () {
        watch(this);
        return play.apply(this, arguments);
      };
      document.addEventListener('playing', (e) => {
        if (seen.has(e.target)) return;
        watch(e.target);
        post('playing');
      }, true);
      document.addEventListener('touchend', () => setTimeout(refresh, 0), true);
      document.addEventListener('visibilitychange', refresh);

      window.__wavedeckEq = (next) => { config = next; update(); refresh(); };
    })();
    """#
}
