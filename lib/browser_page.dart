import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'adblock.dart';
import 'downloader.dart';
import 'downloads_page.dart';

class DetectedVideo {
  DetectedVideo(this.url, this.kind);
  final String url;
  final String kind; // MP4, WEBM, HLS, DASH, VIDEO ...
  VideoInfo? info;
  bool probing = false;
}

class BrowserTab {
  InAppWebViewController? controller;
  String url = '';
  String title = 'New tab';
  double progress = 0;
  final List<DetectedVideo> videos = [];
  double? duration; // length of the video the page is playing (seconds)
  bool blob = false; // page uses a blob/MSE player we cannot grab directly
  bool notified = false; // snackbar already shown for this page load
  final String initialUrl;
  BrowserTab(this.initialUrl);
}

class BrowserPage extends StatefulWidget {
  const BrowserPage({super.key});
  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  static const home = 'https://www.google.com';
  static const _accent = Color(0xFF8AB4F8);
  final tabs = <BrowserTab>[BrowserTab(home)];
  int cur = 0;
  final urlCtl = TextEditingController();
  final urlFocus = FocusNode();

  BrowserTab get tab => tabs[cur];

  static final _videoRe = RegExp(
      r'\.(mp4|webm|mkv|mov|m4v|m3u8|mpd|avi|flv|wmv|mpg|mpeg|3gp|3g2|ogv|m2ts|ts)$',
      caseSensitive: false);
  bool adBlock = true;

  void _detect(BrowserTab t, String url, [String ct = '']) {
    if (!url.startsWith('http')) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    final p = uri.path.toLowerCase();
    // Never surface fragmented-media chunks (individual DASH/CMAF parts).
    if (p.endsWith('.m4s') ||
        p.endsWith('.cmfv') ||
        p.endsWith('.cmfa') ||
        p.endsWith('.cmft')) {
      return;
    }
    // Skip HLS transport-stream parts, but keep standalone .ts files.
    if (p.endsWith('.ts') &&
        RegExp(r'segment|chunk|frag|/\d{3,}', caseSensitive: false)
            .hasMatch('${uri.path}?${uri.query}')) {
      return;
    }
    final m = _videoRe.firstMatch(uri.path);
    final ctl = ct.toLowerCase();
    String? kind;
    if (m != null) {
      kind = m.group(1)!.toUpperCase();
      if (kind == 'M3U8') kind = 'HLS';
      if (kind == 'MPD') kind = 'DASH';
    } else if (ctl.contains('mpegurl')) {
      kind = 'HLS';
    } else if (ctl.contains('dash+xml')) {
      kind = 'DASH';
    } else if (ctl.startsWith('video/')) {
      kind = ctl.contains('webm') ? 'WEBM' : 'MP4';
    } else if (ctl == 'video') {
      kind = 'VIDEO'; // seen as a <video> source or page metadata
    }
    if (kind == null) return;
    if (t.videos.any((v) => v.url == url)) return;
    if (!mounted) return;
    final String videoKind = kind;
    setState(() => t.videos.add(DetectedVideo(url, videoKind)));
    // Tell the user immediately the first time a video shows up on this page.
    if (!t.notified) {
      t.notified = true;
      if (t == tab && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('Video detected on this page'),
            action: SnackBarAction(label: 'VIEW', onPressed: _showVideos),
          ),
        );
      }
    }
  }

  String _normalize(String s) {
    s = s.trim();
    if (s.isEmpty) return home;
    if (s.startsWith('http://') || s.startsWith('https://')) return s;
    if (s.contains('.') && !s.contains(' ')) return 'https://$s';
    return 'https://www.google.com/search?q=${Uri.encodeQueryComponent(s)}';
  }

  String? _ua;

  Future<Map<String, String>> _headers(BrowserTab t, String url) async {
    final h = <String, String>{};
    try {
      _ua ??= (await t.controller?.evaluateJavascript(source: 'navigator.userAgent'))
          ?.toString();
    } catch (_) {}
    h['User-Agent'] = _ua ??
        'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Mobile Safari/537.36';
    if (t.url.startsWith('http')) {
      h['Referer'] = t.url;
      final u = Uri.parse(t.url);
      h['Origin'] = '${u.scheme}://${u.host}';
    }
    h['Accept'] = '*/*';
    h['Accept-Language'] = 'en-US,en;q=0.9';
    try {
      final cookies =
          await CookieManager.instance().getCookies(url: WebUri(url));
      if (cookies.isNotEmpty) {
        h['Cookie'] = cookies.map((c) => '${c.name}=${c.value}').join('; ');
      }
    } catch (_) {}
    return h;
  }

  Future<String> _videoTitle(BrowserTab t) async {
    String title = '';
    try {
      final r = await t.controller?.evaluateJavascript(source: r"""
(function(){
  var m = document.querySelector('meta[property="og:title"], meta[name="twitter:title"]');
  var v = (m && m.content) || '';
  if (!v) { var h = document.querySelector('h1'); v = h ? h.innerText : ''; }
  return v || document.title || '';
})()""");
      title = (r ?? '').toString();
    } catch (_) {}
    if (title.trim().isEmpty) title = t.title;
    // strip site-name suffixes such as " - YouTube", "_哔哩哔哩_bilibili", " | Site"
    title = title.replaceAll(RegExp(r'\s*[-_|–—]\s*(哔哩哔哩|bilibili|YouTube|Vimeo|Dailymotion|Facebook|Instagram|Twitter|TikTok)[^\n]*$', caseSensitive: false), '');
    title = title.replaceAll(RegExp(r'_哔哩哔哩.*$'), '');
    return title.trim().isEmpty ? 'video' : title.trim();
  }

  String _fmtSize(num b) {
    if (b >= 1 << 30) return '${(b / (1 << 30)).toStringAsFixed(2)} GB';
    if (b >= 1 << 20) return '${(b / (1 << 20)).toStringAsFixed(1)} MB';
    return '${(b / 1024).toStringAsFixed(0)} KB';
  }

  String _fmtDur(double s) {
    final d = Duration(seconds: s.round());
    final h = d.inHours;
    final m = d.inMinutes % 60;
    final sec = d.inSeconds % 60;
    String two(int n) => n.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(sec)}' : '$m:${two(sec)}';
  }

  IconData _kindIcon(String kind) {
    switch (kind) {
      case 'HLS':
      case 'DASH':
        return Icons.cell_tower;
      case 'VIDEO':
        return Icons.ondemand_video;
      default:
        return Icons.movie;
    }
  }

  Future<void> _download(DetectedVideo v) async {
    final h = await _headers(tab, v.url);
    final title = await _videoTitle(tab);
    DownloadManager.instance.add(v.url, h, title,
        hls: v.kind == 'HLS', dash: v.kind == 'DASH');
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('Download started'),
        action: SnackBarAction(label: 'VIEW', onPressed: _openDownloads),
      ),
    );
  }

  void _openDownloads() => Navigator.push(
      context, MaterialPageRoute(builder: (_) => const DownloadsPage()));

  void _toggleAdBlock() async {
    setState(() => adBlock = !adBlock);
    for (final t in tabs) {
      await t.controller?.setSettings(
          settings: InAppWebViewSettings(
              contentBlockers: adBlock ? AdBlock.rules() : []));
      await t.controller?.reload();
    }
  }

  Future<void> _rescan(BrowserTab t, StateSetter setS, BuildContext ctx) async {
    try {
      await t.controller
          ?.evaluateJavascript(source: 'window.__sbScan && window.__sbScan();');
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 400));
    if (ctx.mounted) setS(() {});
  }

  void _showVideos() {
    final t = tab;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setS) {
          // kick off size probing for anything not yet probed
          for (final v in t.videos) {
            if (v.info == null && !v.probing) {
              v.probing = true;
              () async {
                final h = await _headers(t, v.url);
                v.info = await DownloadManager.probe(v.url, h,
                    hls: v.kind == 'HLS', dash: v.kind == 'DASH');
                if (ctx.mounted) setS(() {});
              }();
            }
          }
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(ctx).size.height * 0.8),
              child: ListView(
                shrinkWrap: true,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text('Videos on this page',
                              style: Theme.of(ctx)
                                  .textTheme
                                  .titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w600)),
                        ),
                        if (t.videos.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: _accent.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text('${t.videos.length}',
                                style: const TextStyle(
                                    color: _accent,
                                    fontWeight: FontWeight.w600)),
                          ),
                        IconButton(
                          tooltip: 'Scan again',
                          icon: const Icon(Icons.refresh, size: 20),
                          onPressed: () => _rescan(t, setS, ctx),
                        ),
                      ],
                    ),
                  ),
                  if (t.duration != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Text(
                        'Playing video length: ${_fmtDur(t.duration!)}. Compare with the length/size below to pick the full video.',
                        style: Theme.of(ctx).textTheme.bodySmall,
                      ),
                    ),
                  if (t.blob)
                    Container(
                      margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.orange.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Row(
                        children: [
                          Icon(Icons.info_outline,
                              size: 20, color: Colors.orange),
                          SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'This page uses a protected/segmented player (blob), so its video cannot be saved directly. Try another source/quality on the player, or a different site.',
                              style: TextStyle(fontSize: 13),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (t.videos.isEmpty && !t.blob)
                    Padding(
                      padding: const EdgeInsets.all(32),
                      child: Column(
                        children: [
                          Icon(Icons.videocam_off,
                              size: 48, color: Colors.white24),
                          const SizedBox(height: 12),
                          Text('Nothing detected yet. Press play on the video.',
                              style: Theme.of(ctx).textTheme.bodyMedium),
                          const SizedBox(height: 12),
                          OutlinedButton.icon(
                            onPressed: () => _rescan(t, setS, ctx),
                            icon: const Icon(Icons.refresh, size: 18),
                            label: const Text('Scan again'),
                          ),
                        ],
                      ),
                    ),
                  for (final v in t.videos.reversed)
                    Builder(builder: (_) {
                      final i = v.info;
                      final pills = <Widget>[];
                      Widget pill(String text, {bool accent = false}) =>
                          Container(
                            margin: const EdgeInsets.only(right: 6, bottom: 6),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              color: accent
                                  ? _accent.withValues(alpha: 0.15)
                                  : Colors.white.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(text,
                                style: TextStyle(
                                    fontSize: 12,
                                    color: accent ? _accent : Colors.white70)),
                          );
                      pills.add(pill(v.kind == 'HLS'
                          ? 'Stream'
                          : v.kind == 'DASH'
                              ? 'DASH'
                              : v.kind));
                      if (i == null) {
                        pills.add(pill('checking size...'));
                      } else if (i.error != null) {
                        pills.add(pill('size unavailable'));
                      } else {
                        if (i.resolution != null) {
                          pills.add(pill(i.resolution!, accent: true));
                        }
                        if (i.duration != null) pills.add(pill(_fmtDur(i.duration!)));
                        if (i.size != null) {
                          pills.add(pill(
                              '${i.sizeIsEstimate ? '~' : ''}${_fmtSize(i.size!)}'));
                        }
                      }
                      return Card(
                        margin: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 4),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(16),
                          onTap: () {
                            Navigator.pop(ctx);
                            _download(v);
                          },
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Row(
                              children: [
                                CircleAvatar(
                                  backgroundColor: _accent.withValues(alpha: 0.15),
                                  child: Icon(_kindIcon(v.kind),
                                      color: _accent, size: 20),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Wrap(children: pills),
                                      const SizedBox(height: 2),
                                      Text(v.url,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: Theme.of(ctx)
                                              .textTheme
                                              .bodySmall
                                              ?.copyWith(color: Colors.white54)),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                IconButton.filledTonal(
                                  icon: const Icon(Icons.download, size: 20),
                                  tooltip: 'Download',
                                  onPressed: () {
                                    Navigator.pop(ctx);
                                    _download(v);
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }),
                  const SizedBox(height: 16),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  // Injected at document start in every frame:
  // hooks fetch/XHR, scans <video>, blocks popups and dialog spam,
  // and sniffs video URLs out of page metadata and player scripts.
  static final _hookScript = UserScript(
    source: r'''
(function(){
  if (window.__sbHooked) return; window.__sbHooked = 1;
  var re = /\.(mp4|webm|mkv|mov|m4v|m3u8|mpd|avi|flv|wmv|mpg|mpeg|3gp|3g2|ogv|m2ts|ts)$/i;
  var fragExt = /\.(m4s|cmfv|cmfa|cmft)$/i;
  var segLike = /(segment|chunk|frag|\/\d{3,})/i;
  var seen = {};
  function send(u, ct){
    try {
      u = new URL(u, location.href).href;
      if (seen[u]) return; seen[u] = 1;
      window.flutter_inappwebview.callHandler('video', u, ct || '');
    } catch(e){}
  }
  function check(u, ct){
    try {
      var full = String(u);
      var uu = new URL(full, location.href);
      var path = uu.pathname;
      if (fragExt.test(path)) return;
      if (/\.ts$/i.test(path) && segLike.test(path + uu.search)) return;
      if (re.test(path) || /mpegurl|dash\+xml/i.test(ct||'')) { send(full, ct); return; }
      if (/^video\//i.test(ct||'')) {
        if (segLike.test(path + uu.search)) return;
        send(full, ct);
      }
    } catch(e){}
  }
  // ---- network hooks: detect video requests anywhere on the page
  var of = window.fetch;
  if (of) window.fetch = function(){
    var a = arguments, u = (a[0] && a[0].url) || a[0];
    check(String(u), '');
    return of.apply(this, a).then(function(r){
      try { var ct = r.headers.get('content-type') || ''; check(r.url || String(u), ct); } catch(e){}
      return r;
    });
  };
  var oo = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function(m, u){
    var x = this; x.__sbu = u; check(String(u), '');
    x.addEventListener('readystatechange', function(){
      if (x.readyState === 2) { try { check(x.responseURL || String(x.__sbu), x.getResponseHeader('content-type') || ''); } catch(e){} }
    });
    return oo.apply(this, arguments);
  };
  // ---- popup blocker: only allow window.open right after a real user gesture
  var lastUser = 0;
  ['pointerdown','keydown','touchstart','mousedown','click'].forEach(function(ev){
    window.addEventListener(ev, function(){ lastUser = Date.now(); }, true);
  });
  var ow = window.open;
  window.open = function(){
    if (Date.now() - lastUser > 1500) return null;
    return ow.apply(window, arguments);
  };
  // ---- dialog spam cap (alert/confirm/prompt)
  ['alert','confirm','prompt'].forEach(function(fn){
    var o = window[fn], n = 0;
    window[fn] = function(){
      if (++n > 3) return fn === 'confirm' ? false : (fn === 'prompt' ? null : undefined);
      return o.apply(window, arguments);
    };
  });
  // ---- video element scan + playing duration
  var blobSent = false;
  function scan(){
    document.querySelectorAll('video, video source, embed[src], object[data]').forEach(function(v){
      var s = v.currentSrc || v.src || v.data;
      if (!s) return;
      if (s.indexOf('blob:') === 0) {
        if (!blobSent) { blobSent = true; window.flutter_inappwebview.callHandler('blob'); }
      } else { send(s, 'video'); }
    });
  }
  var lastDur = 0;
  function dur(){
    var best = 0;
    document.querySelectorAll('video').forEach(function(v){
      if (isFinite(v.duration) && v.duration > best) best = v.duration;
    });
    if (best > 0 && Math.abs(best - lastDur) > 1) { lastDur = best;
      window.flutter_inappwebview.callHandler('dur', best); }
  }
  // ---- instant detection: react the moment a video is played or loaded
  function report(v){
    try {
      if (!v || v.tagName !== 'VIDEO') return;
      var s = v.currentSrc || v.src;
      if (!s) return;
      if (s.indexOf('blob:') === 0) {
        if (!blobSent) { blobSent = true; window.flutter_inappwebview.callHandler('blob'); }
      } else { send(s, 'video'); }
      dur();
    } catch(e){}
  }
  ['play','loadedmetadata','durationchange','emptied'].forEach(function(ev){
    document.addEventListener(ev, function(e){ report(e.target); }, true);
  });
  // ---- early blob/MSE warning: flag protected players as soon as they attach
  var ocu = URL.createObjectURL;
  if (ocu) URL.createObjectURL = function(){
    try {
      var o = arguments[0];
      if (o && ((window.MediaSource && o instanceof MediaSource) ||
          (o.type && String(o.type).indexOf('video') === 0))) {
        if (!blobSent) { blobSent = true; window.flutter_inappwebview.callHandler('blob'); }
      }
    } catch(e){}
    return ocu.apply(this, arguments);
  };
  // ---- deep scan: page metadata, JSON-LD, inline player scripts
  function deep(){
    document.querySelectorAll('meta[property="og:video"],meta[property="og:video:url"],meta[property="og:video:secure_url"],meta[name="twitter:player:stream"],meta[itemprop="contentUrl"]').forEach(function(m){
      var c = m.getAttribute('content'); if (c) send(c, 'video');
    });
    document.querySelectorAll('script[type="application/ld+json"]').forEach(function(s){
      try {
        var o = JSON.parse(s.textContent || '');
        (function walk(x, d){
          if (!x || d > 4) return;
          if (Array.isArray(x)) { for (var i = 0; i < x.length; i++) walk(x[i], d + 1); return; }
          if (typeof x === 'object') {
            if (typeof x.contentUrl === 'string') send(x.contentUrl, 'video');
            for (var k in x) walk(x[k], d + 1);
          }
        })(o, 0);
      } catch(e){}
    });
    document.querySelectorAll('script:not([src])').forEach(function(s){
      var t = (s.textContent || '').replace(/\\\//g, '/').replace(/\\u0026/g, '&');
      if (!t || t.length > 2000000) return;
      var m = t.match(/https?:\/\/[^"'\s\\]+?\.(?:mp4|webm|m3u8|mpd|mkv|mov|m4v|flv|avi|3gp)(?:\?[^"'\s\\]*)?/gi) || [];
      for (var i = 0; i < m.length && i < 40; i++) send(m[i], '');
    });
  }
  deep();
  // ---- manual rescan + state reset hooks used by the app
  window.__sbScan = function(){ scan(); dur(); deep(); };
  window.__sbReset = function(){ seen = {}; blobSent = false; };
  setInterval(function(){ scan(); dur(); }, 1000);
  setInterval(deep, 5000);
})();
''',
    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    forMainFrameOnly: false,
  );

  void _newTab() {
    setState(() {
      tabs.add(BrowserTab(home));
      cur = tabs.length - 1;
      urlCtl.text = '';
    });
  }

  void _showTabs() {
    showModalBottomSheet(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setS) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              ListTile(
                leading: const CircleAvatar(
                    backgroundColor: Color(0xFF232B36),
                    child: Icon(Icons.add, color: _accent)),
                title: const Text('New tab'),
                onTap: () {
                  Navigator.pop(ctx);
                  _newTab();
                },
              ),
              for (var i = 0; i < tabs.length; i++)
                ListTile(
                  selected: i == cur,
                  leading: CircleAvatar(
                    backgroundColor: i == cur
                        ? _accent.withValues(alpha: 0.15)
                        : const Color(0xFF232B36),
                    child: Icon(Icons.tab,
                        size: 20,
                        color: i == cur ? _accent : Colors.white54),
                  ),
                  title: Text(tabs[i].title, maxLines: 1),
                  subtitle: Text(tabs[i].url, maxLines: 1),
                  trailing: IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () {
                      if (tabs.length == 1) return;
                      setState(() {
                        tabs.removeAt(i);
                        if (cur >= tabs.length) cur = tabs.length - 1;
                        urlCtl.text = tab.url;
                      });
                      Navigator.pop(ctx);
                    },
                  ),
                  onTap: () {
                    setState(() {
                      cur = i;
                      urlCtl.text = tab.url;
                    });
                    Navigator.pop(ctx);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final secure = tab.url.startsWith('https');
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await tab.controller?.canGoBack() ?? false) {
          tab.controller?.goBack();
        }
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF0F1218),
        appBar: AppBar(
          backgroundColor: const Color(0xFF0F1218),
          surfaceTintColor: Colors.transparent,
          titleSpacing: 8,
          toolbarHeight: 60,
          title: Container(
            height: 42,
            decoration: BoxDecoration(
              color: const Color(0xFF1D232D),
              borderRadius: BorderRadius.circular(21),
            ),
            child: TextField(
              controller: urlCtl,
              focusNode: urlFocus,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.go,
              style: const TextStyle(fontSize: 14),
              decoration: InputDecoration(
                hintText: 'Search or type URL',
                hintStyle: const TextStyle(color: Colors.white38, fontSize: 14),
                prefixIcon: Icon(
                  tab.url.isEmpty
                      ? Icons.search
                      : secure
                          ? Icons.lock_outline
                          : Icons.public,
                  size: 18,
                  color: secure ? Colors.lightGreenAccent : Colors.white38,
                ),
                prefixIconConstraints: const BoxConstraints(minWidth: 40),
                filled: true,
                fillColor: Colors.transparent,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(21),
                    borderSide: BorderSide.none),
              ),
              onTap: () => urlCtl.selection =
                  TextSelection(baseOffset: 0, extentOffset: urlCtl.text.length),
              onSubmitted: (s) {
                tab.controller?.loadUrl(
                    urlRequest: URLRequest(url: WebUri(_normalize(s))));
              },
            ),
          ),
          actions: [
            IconButton(
              tooltip: adBlock ? 'Ad blocker on (tap to disable)' : 'Ad blocker off',
              icon: Icon(
                adBlock ? Icons.shield : Icons.shield_outlined,
                color: adBlock ? Colors.lightGreenAccent : Colors.white38,
              ),
              onPressed: _toggleAdBlock,
            ),
            IconButton(
              tooltip: 'Downloads',
              icon: Badge(
                isLabelVisible: tab.videos.isNotEmpty || tab.blob,
                label: Text(tab.videos.isNotEmpty ? '${tab.videos.length}' : '!'),
                child: const Icon(Icons.download),
              ),
              onPressed: _openDownloads,
            ),
          ],
          bottom: tab.progress > 0 && tab.progress < 1
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(2),
                  child: LinearProgressIndicator(
                    value: tab.progress,
                    minHeight: 2,
                    backgroundColor: Colors.transparent,
                  ),
                )
              : null,
        ),
        body: IndexedStack(
          index: cur,
          children: [
            for (final t in tabs)
              InAppWebView(
                key: ObjectKey(t),
                initialUrlRequest: URLRequest(url: WebUri(t.initialUrl)),
                initialUserScripts: UnmodifiableListView([_hookScript]),
                initialSettings: InAppWebViewSettings(
                  javaScriptEnabled: true,
                  useOnLoadResource: true,
                  domStorageEnabled: true,
                  mediaPlaybackRequiresUserGesture: false,
                  allowsInlineMediaPlayback: true,
                  supportZoom: true,
                  supportMultipleWindows: true,
                  useShouldOverrideUrlLoading: false,
                  contentBlockers: adBlock ? AdBlock.rules() : [],
                ),
                onWebViewCreated: (c) {
                  t.controller = c;
                  c.addJavaScriptHandler(
                      handlerName: 'video',
                      callback: (args) {
                        if (args.isNotEmpty) {
                          _detect(t, args[0].toString(),
                              args.length > 1 ? args[1].toString() : '');
                        }
                        return null;
                      });
                  c.addJavaScriptHandler(
                      handlerName: 'dur',
                      callback: (args) {
                        if (args.isNotEmpty) {
                          t.duration = (args[0] as num).toDouble();
                        }
                        return null;
                      });
                  c.addJavaScriptHandler(
                      handlerName: 'blob',
                      callback: (args) {
                        if (!t.blob && mounted) setState(() => t.blob = true);
                        return null;
                      });
                },
                onLoadStart: (c, u) {
                  t.videos.clear();
                  t.blob = false;
                  t.notified = false;
                  t.duration = null;
                  try {
                    c.evaluateJavascript(
                        source: 'window.__sbReset && window.__sbReset();');
                  } catch (_) {}
                  t.url = u?.toString() ?? '';
                  if (t == tab) setState(() => urlCtl.text = t.url);
                },
                onLoadStop: (c, u) async {
                  t.url = u?.toString() ?? t.url;
                  t.title = (await c.getTitle()) ?? t.url;
                  if (t == tab && mounted) setState(() => urlCtl.text = t.url);
                },
                onProgressChanged: (c, p) {
                  if (mounted) setState(() => t.progress = p / 100);
                },
                onLoadResource: (c, r) => _detect(t, r.url.toString()),
                onUpdateVisitedHistory: (c, u, _) {
                  t.url = u?.toString() ?? t.url;
                  if (t == tab && mounted) setState(() => urlCtl.text = t.url);
                },
                onCreateWindow: (c, action) async {
                  // Always block popups that are not the direct result of a
                  // user gesture; user-clicked links open in a new tab.
                  if (action.hasGesture != true) return false;
                  setState(() {
                    tabs.add(BrowserTab(action.request.url.toString()));
                    cur = tabs.length - 1;
                  });
                  return true;
                },
              ),
          ],
        ),
        floatingActionButton: tab.videos.isNotEmpty
            ? FloatingActionButton.extended(
                onPressed: _showVideos,
                backgroundColor: const Color(0xFF2A3444),
                foregroundColor: _accent,
                icon: const Icon(Icons.download),
                label: Text('${tab.videos.length} video${tab.videos.length == 1 ? '' : 's'}'),
              )
            : tab.blob
                ? FloatingActionButton.extended(
                    onPressed: _showVideos,
                    backgroundColor: const Color(0xFF2A3444),
                    foregroundColor: Colors.orange,
                    icon: const Icon(Icons.info_outline),
                    label: const Text('Protected stream'),
                  )
                : null,
        bottomNavigationBar: BottomAppBar(
          height: 56,
          color: const Color(0xFF14181F),
          padding: EdgeInsets.zero,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              IconButton(
                  tooltip: 'Back',
                  icon: const Icon(Icons.arrow_back),
                  onPressed: () => tab.controller?.goBack()),
              IconButton(
                  tooltip: 'Forward',
                  icon: const Icon(Icons.arrow_forward),
                  onPressed: () => tab.controller?.goForward()),
              IconButton(
                  tooltip: 'Reload',
                  icon: const Icon(Icons.refresh),
                  onPressed: () => tab.controller?.reload()),
              IconButton(
                  tooltip: 'Home',
                  icon: const Icon(Icons.home_outlined),
                  onPressed: () => tab.controller?.loadUrl(
                      urlRequest: URLRequest(url: WebUri(home)))),
              IconButton(
                  tooltip: 'Tabs',
                  icon: Badge(
                      label: Text('${tabs.length}'),
                      child: const Icon(Icons.tab)),
                  onPressed: _showTabs),
              IconButton(
                  tooltip: 'Downloads',
                  icon: const Icon(Icons.folder_open),
                  onPressed: _openDownloads),
            ],
          ),
        ),
      ),
    );
  }
}
