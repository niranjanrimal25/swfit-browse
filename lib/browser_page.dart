import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'adblock.dart';
import 'downloader.dart';
import 'downloads_page.dart';

class DetectedVideo {
  DetectedVideo(this.url, this.kind);
  final String url;
  final String kind; // MP4, WEBM, HLS, VIDEO ...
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
  final tabs = <BrowserTab>[BrowserTab(home)];
  int cur = 0;
  final urlCtl = TextEditingController();
  final urlFocus = FocusNode();

  BrowserTab get tab => tabs[cur];

  static final _videoRe =
      RegExp(r'\.(mp4|webm|mkv|mov|m4v|m3u8)$', caseSensitive: false);
  bool adBlock = true;

  void _detect(BrowserTab t, String url, [String ct = '']) {
    if (!url.startsWith('http')) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    final m = _videoRe.firstMatch(uri.path);
    final ctl = ct.toLowerCase();
    String? kind;
    if (m != null) {
      kind = m.group(1)!.toUpperCase();
      if (kind == 'M3U8') kind = 'HLS';
    } else if (ctl.contains('mpegurl')) {
      kind = 'HLS';
    } else if (ctl.startsWith('video/')) {
      kind = ctl.contains('webm') ? 'WEBM' : 'MP4';
    } else if (ctl == 'video') {
      kind = 'VIDEO'; // seen as a <video> source, type unknown
    }
    if (kind == null) return;
    if (t.videos.any((v) => v.url == url)) return;
    setState(() => t.videos.add(DetectedVideo(url, kind!)));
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

  Future<void> _download(DetectedVideo v) async {
    final h = await _headers(tab, v.url);
    final title = await _videoTitle(tab);
    DownloadManager.instance.add(v.url, h, title, hls: v.kind == 'HLS');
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
                    hls: v.kind == 'HLS');
                if (ctx.mounted) setS(() {});
              }();
            }
          }
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(ctx).size.height * 0.7),
              child: ListView(
                shrinkWrap: true,
                children: [
                  ListTile(
                    title: const Text('Videos found on this page'),
                    subtitle: t.duration != null
                        ? Text(
                            'Playing video length: ${_fmtDur(t.duration!)}. Compare with the length/size below to pick the full video.')
                        : null,
                  ),
                  if (t.videos.isEmpty)
                    ListTile(
                        title: Text(t.blob
                            ? 'This page uses a protected/segmented player (blob), which cannot be saved directly.'
                            : 'Nothing detected yet. Press play on the video.')),
                  for (final v in t.videos.reversed)
                    Builder(builder: (_) {
                      final i = v.info;
                      final parts = <String>[v.kind == 'HLS' ? 'Stream' : v.kind];
                      if (i == null) {
                        parts.add('checking size...');
                      } else if (i.error != null) {
                        parts.add('size unavailable');
                      } else {
                        if (i.resolution != null) parts.add(i.resolution!);
                        if (i.duration != null) parts.add(_fmtDur(i.duration!));
                        if (i.size != null) {
                          parts.add('${i.sizeIsEstimate ? '~' : ''}${_fmtSize(i.size!)}');
                        }
                      }
                      return ListTile(
                        leading: const Icon(Icons.download),
                        title: Text(parts.join('  •  ')),
                        subtitle: Text(v.url,
                            maxLines: 2, overflow: TextOverflow.ellipsis),
                        onTap: () {
                          Navigator.pop(ctx);
                          _download(v);
                        },
                      );
                    }),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  // Injected at document start in every frame: hooks fetch/XHR and scans <video>.
  static final _hookScript = UserScript(
    source: r'''
(function(){
  if (window.__sbHooked) return; window.__sbHooked = 1;
  var re = /\.(mp4|webm|mkv|mov|m4v|m3u8)$/i;
  function send(u, ct){
    try { u = new URL(u, location.href).href;
      window.flutter_inappwebview.callHandler('video', u, ct || ''); } catch(e){}
  }
  function check(u, ct){
    try {
      var path = new URL(u, location.href).pathname;
      if (re.test(path) || /^video\//i.test(ct||'') || /mpegurl/i.test(ct||'')) send(u, ct);
    } catch(e){}
  }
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
  var blobSent = false;
  function scan(){
    document.querySelectorAll('video, video source').forEach(function(v){
      var s = v.currentSrc || v.src;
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
  setInterval(function(){ scan(); dur(); }, 1000);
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
                leading: const Icon(Icons.add),
                title: const Text('New tab'),
                onTap: () {
                  Navigator.pop(ctx);
                  _newTab();
                },
              ),
              for (var i = 0; i < tabs.length; i++)
                ListTile(
                  selected: i == cur,
                  leading: const Icon(Icons.tab),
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
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await tab.controller?.canGoBack() ?? false) {
          tab.controller?.goBack();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          titleSpacing: 8,
          title: TextField(
            controller: urlCtl,
            focusNode: urlFocus,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.go,
            decoration: InputDecoration(
              hintText: 'Search or type URL',
              filled: true,
              isDense: true,
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: BorderSide.none),
            ),
            onTap: () => urlCtl.selection =
                TextSelection(baseOffset: 0, extentOffset: urlCtl.text.length),
            onSubmitted: (s) {
              tab.controller?.loadUrl(
                  urlRequest: URLRequest(url: WebUri(_normalize(s))));
            },
          ),
          actions: [
            IconButton(
              tooltip: 'Videos on this page',
              icon: Badge(
                isLabelVisible: tab.videos.isNotEmpty,
                label: Text('${tab.videos.length}'),
                child: const Icon(Icons.download),
              ),
              onPressed: _showVideos,
            ),
            PopupMenuButton<String>(
              onSelected: (v) async {
                if (v == 'ads') {
                  setState(() => adBlock = !adBlock);
                  for (final t in tabs) {
                    await t.controller?.setSettings(
                        settings: InAppWebViewSettings(
                            contentBlockers: adBlock ? AdBlock.rules() : []));
                    await t.controller?.reload();
                  }
                } else if (v == 'dl') {
                  _openDownloads();
                }
              },
              itemBuilder: (_) => [
                CheckedPopupMenuItem(
                    value: 'ads', checked: adBlock, child: const Text('Ad blocker')),
                const PopupMenuItem(value: 'dl', child: Text('Downloads')),
              ],
            ),
          ],
          bottom: tab.progress > 0 && tab.progress < 1
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(2),
                  child: LinearProgressIndicator(value: tab.progress),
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
                  t.duration = null;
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
                  if (adBlock && action.hasGesture == false) return false;
                  setState(() {
                    tabs.add(BrowserTab(action.request.url.toString()));
                    cur = tabs.length - 1;
                  });
                  return true;
                },
              ),
          ],
        ),
        floatingActionButton: tab.videos.isEmpty
            ? null
            : FloatingActionButton.extended(
                onPressed: _showVideos,
                icon: const Icon(Icons.download),
                label: Text('${tab.videos.length}'),
              ),
        bottomNavigationBar: BottomAppBar(
          height: 56,
          padding: EdgeInsets.zero,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: () => tab.controller?.goBack()),
              IconButton(
                  icon: const Icon(Icons.arrow_forward),
                  onPressed: () => tab.controller?.goForward()),
              IconButton(
                  icon: const Icon(Icons.refresh),
                  onPressed: () => tab.controller?.reload()),
              IconButton(
                  icon: const Icon(Icons.home),
                  onPressed: () => tab.controller?.loadUrl(
                      urlRequest: URLRequest(url: WebUri(home)))),
              IconButton(
                  icon: Badge(
                      label: Text('${tabs.length}'),
                      child: const Icon(Icons.tab)),
                  onPressed: _showTabs),
              IconButton(
                  icon: const Icon(Icons.folder_open),
                  onPressed: _openDownloads),
            ],
          ),
        ),
      ),
    );
  }
}
