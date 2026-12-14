import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'downloader.dart';
import 'downloads_page.dart';

class DetectedVideo {
  DetectedVideo(this.url, this.kind);
  final String url;
  final String kind; // MP4, WEBM, HLS ...
}

class BrowserTab {
  InAppWebViewController? controller;
  String url = '';
  String title = 'New tab';
  double progress = 0;
  final List<DetectedVideo> videos = [];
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
      RegExp(r'\.(mp4|webm|mkv|mov|m4v|m3u8)(\?|$)', caseSensitive: false);

  void _detect(BrowserTab t, String url) {
    if (!url.startsWith('http')) return;
    final path = Uri.tryParse(url)?.path ?? '';
    final m = _videoRe.firstMatch(path + (url.contains('?') ? '?' : ''));
    if (m == null) return;
    if (t.videos.any((v) => v.url == url)) return;
    final kind = m.group(1)!.toUpperCase() == 'M3U8' ? 'HLS' : m.group(1)!.toUpperCase();
    setState(() => t.videos.add(DetectedVideo(url, kind)));
  }

  String _normalize(String s) {
    s = s.trim();
    if (s.isEmpty) return home;
    if (s.startsWith('http://') || s.startsWith('https://')) return s;
    if (s.contains('.') && !s.contains(' ')) return 'https://$s';
    return 'https://www.google.com/search?q=${Uri.encodeQueryComponent(s)}';
  }

  Future<Map<String, String>> _headers(BrowserTab t, String url) async {
    final h = <String, String>{};
    try {
      final ua = await t.controller?.getSettings();
      final agent = ua?.userAgent;
      if (agent != null && agent.isNotEmpty) h['User-Agent'] = agent;
    } catch (_) {}
    if (t.url.isNotEmpty) h['Referer'] = t.url;
    try {
      final cookies =
          await CookieManager.instance().getCookies(url: WebUri(url));
      if (cookies.isNotEmpty) {
        h['Cookie'] = cookies.map((c) => '${c.name}=${c.value}').join('; ');
      }
    } catch (_) {}
    return h;
  }

  Future<void> _download(DetectedVideo v) async {
    final h = await _headers(tab, v.url);
    final title = tab.title.isEmpty ? 'video' : tab.title;
    DownloadManager.instance.add(v.url, h, title);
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
    showModalBottomSheet(
      context: context,
      builder: (_) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('Videos found on this page')),
            if (tab.videos.isEmpty)
              const ListTile(title: Text('Nothing detected yet. Press play.')),
            for (final v in tab.videos.reversed)
              ListTile(
                leading: const Icon(Icons.download),
                title: Text(
                    v.kind == 'HLS' ? 'Stream (best quality)' : '${v.kind} video'),
                subtitle: Text(v.url, maxLines: 2, overflow: TextOverflow.ellipsis),
                onTap: () {
                  Navigator.pop(context);
                  _download(v);
                },
              ),
          ],
        ),
      ),
    );
  }

  // Picks up <video> elements that expose a direct src (non-blob).
  static const _videoScan = '''
(function(){
  function scan(){
    document.querySelectorAll('video, video source').forEach(function(v){
      var s = v.currentSrc || v.src;
      if (s && s.indexOf('http') === 0 && !window.__sb_seen[s]) {
        window.__sb_seen[s] = 1;
        window.flutter_inappwebview.callHandler('video', s);
      }
    });
  }
  window.__sb_seen = window.__sb_seen || {};
  if (!window.__sb_timer) window.__sb_timer = setInterval(scan, 1500);
  scan();
})();
''';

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
                initialSettings: InAppWebViewSettings(
                  javaScriptEnabled: true,
                  useOnLoadResource: true,
                  domStorageEnabled: true,
                  mediaPlaybackRequiresUserGesture: false,
                  allowsInlineMediaPlayback: true,
                  supportZoom: true,
                  useShouldOverrideUrlLoading: false,
                ),
                onWebViewCreated: (c) {
                  t.controller = c;
                  c.addJavaScriptHandler(
                      handlerName: 'video',
                      callback: (args) {
                        if (args.isNotEmpty) _detect(t, args[0].toString());
                        return null;
                      });
                },
                onLoadStart: (c, u) {
                  t.videos.clear();
                  t.url = u?.toString() ?? '';
                  if (t == tab) setState(() => urlCtl.text = t.url);
                },
                onLoadStop: (c, u) async {
                  t.url = u?.toString() ?? t.url;
                  t.title = (await c.getTitle()) ?? t.url;
                  await c.evaluateJavascript(source: _videoScan);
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
