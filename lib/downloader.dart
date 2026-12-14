import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';

enum DlState { queued, running, done, failed, canceled }

class DownloadTask extends ChangeNotifier {
  DownloadTask({
    required this.id,
    required this.url,
    required this.headers,
    required this.title,
  });

  final int id;
  final String url;
  final Map<String, String> headers;
  String title;
  bool hls = false;
  bool dash = false;
  DlState state = DlState.queued;
  int received = 0;
  int total = 0; // 0 = unknown
  double speed = 0; // bytes/sec
  String? error;
  String? path;
  bool canceled = false;

  double? get progress => total > 0 ? (received / total).clamp(0, 1) : null;

  /// Estimated seconds left based on the current speed.
  int? get etaSeconds =>
      speed > 0 && total > 0 && received < total
          ? ((total - received) / speed).ceil()
          : null;

  void update() => notifyListeners();
}

class DownloadManager extends ChangeNotifier {
  DownloadManager._();
  static final DownloadManager instance = DownloadManager._();

  static const int connections = 16;
  static const int hlsWorkers = 16;

  final List<DownloadTask> tasks = [];
  int _nextId = 1;

  DownloadTask add(String url, Map<String, String> headers, String title,
      {bool hls = false, bool dash = false}) {
    final t = DownloadTask(
        id: _nextId++, url: url, headers: headers, title: _clean(title));
    t.hls = hls;
    t.dash = dash;
    tasks.insert(0, t);
    notifyListeners();
    _run(t);
    return t;
  }

  void cancel(DownloadTask t) {
    t.canceled = true;
    t.state = DlState.canceled;
    t.update();
    notifyListeners();
  }

  void remove(DownloadTask t) {
    tasks.remove(t);
    notifyListeners();
  }

  void clearFinished() {
    tasks.removeWhere((t) =>
        t.state == DlState.done ||
        t.state == DlState.failed ||
        t.state == DlState.canceled);
    notifyListeners();
  }

  String _clean(String s) {
    final r = s
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return r.isEmpty ? 'video' : (r.length > 80 ? r.substring(0, 80).trim() : r);
  }

  Future<Directory> _saveDir() async {
    Directory? base;
    try {
      base = await getExternalStorageDirectory();
    } catch (_) {}
    base ??= await getApplicationDocumentsDirectory();
    final d = Directory('${base.path}/SwiftBrowse');
    await d.create(recursive: true);
    return d;
  }

  Future<void> _run(DownloadTask t) async {
    t.state = DlState.running;
    t.update();
    // speed meter (smoothed)
    int last = 0;
    final timer = Timer.periodic(const Duration(seconds: 1), (_) {
      final instant = (t.received - last).toDouble();
      last = t.received;
      t.speed = t.speed == 0 ? instant : t.speed * 0.5 + instant * 0.5;
      t.update();
    });
    try {
      final dir = await _saveDir();
      final uri = Uri.parse(t.url);
      final path = uri.path.toLowerCase();
      final isHls = t.hls || path.endsWith('.m3u8');
      final isDash = t.dash || path.endsWith('.mpd');
      String out;
      if (isHls) {
        out = await _hls(t, dir, uri);
      } else if (isDash) {
        out = await _dash(t, dir, uri);
      } else {
        out = await _direct(t, dir, uri);
      }
      if (t.canceled) return;
      t.path = out;
      t.state = DlState.done;
      final lower = out.toLowerCase();
      if (RegExp(r'\.(mp4|mkv|webm|mov|m4v|avi|flv|wmv|mpg|mpeg|3gp|3g2|ts|ogv|m2ts)$')
          .hasMatch(lower)) {
        try {
          await Gal.putVideo(out);
        } catch (_) {}
      }
    } catch (e) {
      if (!t.canceled) {
        t.state = DlState.failed;
        t.error = e.toString();
      }
    } finally {
      timer.cancel();
      t.speed = 0;
      t.update();
      notifyListeners();
    }
  }

  HttpClient _client() {
    final c = HttpClient();
    c.connectionTimeout = const Duration(seconds: 20);
    c.idleTimeout = const Duration(seconds: 15);
    c.autoUncompress = false;
    c.maxConnectionsPerHost = 64;
    return c;
  }

  Future<HttpClientResponse> _get(HttpClient c, Uri u, Map<String, String> h,
      {String? range}) async {
    final req = await c.getUrl(u);
    h.forEach((k, v) => req.headers.set(k, v));
    req.headers.set('Accept-Encoding', 'identity');
    if (range != null) req.headers.set('Range', range);
    final res = await req.close();
    if (res.statusCode >= 400) {
      await res.drain();
      throw HttpException('HTTP ${res.statusCode}', uri: u);
    }
    return res;
  }

  String _extFromUrl(Uri u, {String def = 'mp4'}) {
    final m = RegExp(
            r'\.(mp4|webm|mkv|mov|m4v|ts|avi|flv|wmv|mpg|mpeg|3gp|3g2|m2ts|mts|ogv|vob)$',
            caseSensitive: false)
        .firstMatch(u.path);
    return m != null ? m.group(1)!.toLowerCase() : def;
  }

  // ---------- Direct file: multi-connection with resume ----------
  Future<String> _direct(DownloadTask t, Directory dir, Uri uri) async {
    final c = _client();
    try {
      int length = 0;
      bool ranges = false;
      String? ctype;
      // probe with a 1-byte range request
      final probe = await _get(c, uri, t.headers, range: 'bytes=0-0');
      ctype = probe.headers.contentType?.mimeType;
      if (probe.statusCode == 206) {
        final cr = probe.headers.value('content-range'); // bytes 0-0/12345
        final m = RegExp(r'/(\d+)$').firstMatch(cr ?? '');
        if (m != null) {
          length = int.parse(m.group(1)!);
          ranges = true;
        }
      } else {
        length = probe.contentLength > 0 ? probe.contentLength : 0;
      }
      await probe.drain();
      t.total = length;
      t.update();

      var ext = _extFromUrl(uri, def: '');
      const byType = {
        'video/webm': 'webm',
        'video/quicktime': 'mov',
        'video/x-flv': 'flv',
        'video/flv': 'flv',
        'video/x-msvideo': 'avi',
        'video/avi': 'avi',
        'video/3gpp': '3gp',
        'video/3gpp2': '3g2',
        'video/mpeg': 'mpg',
        'video/mp2t': 'ts',
        'video/ogg': 'ogv',
        'video/x-ms-wmv': 'wmv',
      };
      if (ctype != null && byType.containsKey(ctype)) {
        ext = byType[ctype]!;
      } else if (ctype == 'video/mp4' ||
          (ctype != null && ctype.startsWith('video/') && ext.isEmpty)) {
        ext = 'mp4';
      }
      if (ext.isEmpty) ext = 'mp4';
      final outFile = File('${dir.path}/${t.title}_${t.id}.$ext');

      if (!ranges || length < 2 * 1024 * 1024) {
        final res = await _get(c, uri, t.headers);
        if (t.total == 0 && res.contentLength > 0) t.total = res.contentLength;
        final sink = outFile.openWrite();
        await for (final chunk in res) {
          if (t.canceled) break;
          sink.add(chunk);
          t.received += chunk.length;
        }
        await sink.close();
        return outFile.path;
      }

      // Adaptive parallelism: more connections for bigger files.
      final n = length < 8 << 20
          ? 4
          : (length < 40 << 20 ? 8 : connections);
      final partSize = (length / n).ceil();
      final tmp = await Directory('${dir.path}/.tmp_${t.id}').create();
      final parts = <File>[];
      final futures = <Future<void>>[];
      for (var i = 0; i < n; i++) {
        final start = i * partSize;
        if (start >= length) break;
        final end = (start + partSize - 1).clamp(0, length - 1);
        final f = File('${tmp.path}/p$i');
        parts.add(f);
        futures.add(_part(c, t, uri, f, start, end));
      }
      await Future.wait(futures);
      if (t.canceled) {
        await tmp.delete(recursive: true);
        return outFile.path;
      }
      final sink = outFile.openWrite();
      for (final f in parts) {
        await sink.addStream(f.openRead());
      }
      await sink.close();
      await tmp.delete(recursive: true);
      return outFile.path;
    } finally {
      c.close(force: true);
    }
  }

  Future<void> _part(HttpClient c, DownloadTask t, Uri uri, File f, int start,
      int end) async {
    final expected = end - start + 1;
    for (var attempt = 0; attempt < 5; attempt++) {
      if (t.canceled) return;
      try {
        var have = await f.exists() ? await f.length() : 0;
        if (have >= expected) return;
        final res = await _get(c, uri, t.headers,
            range: 'bytes=${start + have}-$end');
        final sink = f.openWrite(mode: FileMode.append);
        await for (final chunk in res) {
          if (t.canceled) break;
          sink.add(chunk);
          t.received += chunk.length;
        }
        await sink.close();
        have = await f.length();
        if (have >= expected) return;
      } catch (_) {
        await Future.delayed(Duration(milliseconds: 500 * (attempt + 1)));
      }
    }
    throw Exception('Part failed after retries');
  }

  // ---------- Shared segment download (HLS / DASH) ----------
  Future<void> _segments(
      DownloadTask t, HttpClient c, List<Uri> all, Directory tmp) async {
    var next = 0;
    Future<void> worker() async {
      while (!t.canceled) {
        final i = next++;
        if (i >= all.length) return;
        final f = File('${tmp.path}/s$i');
        for (var a = 0; a < 5; a++) {
          try {
            final res = await _get(c, all[i], t.headers);
            final sink = f.openWrite();
            await sink.addStream(res);
            await sink.close();
            break;
          } catch (e) {
            if (a == 4) rethrow;
            await Future.delayed(Duration(milliseconds: 400 * (a + 1)));
          }
        }
        t.received += 1000;
      }
    }

    await Future.wait(List.generate(hlsWorkers, (_) => worker()));
  }

  Future<String> _concat(List<Uri> all, Directory tmp, File out) async {
    final sink = out.openWrite();
    for (var i = 0; i < all.length; i++) {
      await sink.addStream(File('${tmp.path}/s$i').openRead());
    }
    await sink.close();
    await tmp.delete(recursive: true);
    return out.path;
  }

  // ---------- HLS ----------
  Future<String> _text(HttpClient c, Uri u, Map<String, String> h) async {
    final res = await _get(c, u, h);
    final b = BytesBuilder();
    await for (final x in res) {
      b.add(x);
    }
    return utf8.decode(b.takeBytes(), allowMalformed: true);
  }

  Future<String> _hls(DownloadTask t, Directory dir, Uri uri) async {
    final c = _client();
    try {
      var playlistUri = uri;
      var text = await _text(c, playlistUri, t.headers);
      if (text.contains('#EXT-X-STREAM-INF')) {
        // master playlist: choose highest bandwidth
        final lines = text.split(RegExp(r'\r?\n'));
        int bestBw = -1;
        String? best;
        for (var i = 0; i < lines.length; i++) {
          if (lines[i].startsWith('#EXT-X-STREAM-INF')) {
            final m = RegExp(r'BANDWIDTH=(\d+)').firstMatch(lines[i]);
            final bw = m != null ? int.parse(m.group(1)!) : 0;
            for (var j = i + 1; j < lines.length; j++) {
              if (lines[j].trim().isNotEmpty && !lines[j].startsWith('#')) {
                if (bw > bestBw) {
                  bestBw = bw;
                  best = lines[j].trim();
                }
                break;
              }
            }
          }
        }
        if (best == null) throw Exception('No variant found');
        playlistUri = playlistUri.resolve(best);
        text = await _text(c, playlistUri, t.headers);
      }
      if (RegExp(r'#EXT-X-KEY:METHOD=(?!NONE)').hasMatch(text)) {
        throw Exception('Encrypted stream (DRM/AES) is not supported');
      }
      final segs = <Uri>[];
      Uri? init;
      for (final l in text.split(RegExp(r'\r?\n'))) {
        final s = l.trim();
        if (s.startsWith('#EXT-X-MAP')) {
          final m = RegExp(r'URI="([^"]+)"').firstMatch(s);
          if (m != null) init = playlistUri.resolve(m.group(1)!);
        } else if (s.isNotEmpty && !s.startsWith('#')) {
          segs.add(playlistUri.resolve(s));
        }
      }
      if (segs.isEmpty) throw Exception('Empty playlist');
      final all = <Uri>[if (init != null) init, ...segs];
      final fmp4 = init != null || segs.first.path.toLowerCase().endsWith('.m4s');
      final ext = fmp4 ? 'mp4' : 'ts';

      // progress by segment count (total unknown in bytes)
      t.total = all.length * 1000;
      t.received = 0;
      t.update();

      final tmp = await Directory('${dir.path}/.tmp_${t.id}').create();
      await _segments(t, c, all, tmp);
      final out = File('${dir.path}/${t.title}_${t.id}.$ext');
      if (t.canceled) {
        await tmp.delete(recursive: true);
        return out.path;
      }
      return await _concat(all, tmp, out);
    } finally {
      c.close(force: true);
    }
  }

  // ---------- MPEG-DASH ----------
  Future<String> _dash(DownloadTask t, Directory dir, Uri uri) async {
    final c = _client();
    try {
      final text = await _text(c, uri, t.headers);
      final mpd = _parseMpd(text, uri);
      final all = <Uri>[if (mpd.init != null) mpd.init!, ...mpd.segments];

      // progress by segment count (total unknown in bytes)
      t.total = all.length * 1000;
      t.received = 0;
      t.update();

      final tmp = await Directory('${dir.path}/.tmp_${t.id}').create();
      await _segments(t, c, all, tmp);
      final out = File('${dir.path}/${t.title}_${t.id}.mp4');
      if (t.canceled) {
        await tmp.delete(recursive: true);
        return out.path;
      }
      return await _concat(all, tmp, out);
    } finally {
      c.close(force: true);
    }
  }

  // ---------- Probing (size / duration) ----------
  static Future<VideoInfo> probe(String url, Map<String, String> headers,
      {bool hls = false, bool dash = false}) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    c.autoUncompress = false;
    try {
      final uri = Uri.parse(url);
      Future<HttpClientResponse> get(Uri u, {String? range}) async {
        final req = await c.getUrl(u);
        headers.forEach((k, v) => req.headers.set(k, v));
        req.headers.set('Accept-Encoding', 'identity');
        if (range != null) req.headers.set('Range', range);
        final r = await req.close();
        return r;
      }

      Future<String> text(Uri u) async {
        final r = await get(u);
        if (r.statusCode >= 400) {
          await r.drain();
          throw HttpException('HTTP ${r.statusCode}');
        }
        final b = BytesBuilder();
        await for (final x in r) {
          b.add(x);
        }
        return utf8.decode(b.takeBytes(), allowMalformed: true);
      }

      if (hls || uri.path.toLowerCase().endsWith('.m3u8')) {
        var pl = uri;
        var body = await text(pl);
        int bw = 0;
        String? res;
        if (body.contains('#EXT-X-STREAM-INF')) {
          final lines = body.split(RegExp(r'\r?\n'));
          int best = -1;
          String? bestUri;
          for (var i = 0; i < lines.length; i++) {
            if (lines[i].startsWith('#EXT-X-STREAM-INF')) {
              final m = RegExp(r'BANDWIDTH=(\d+)').firstMatch(lines[i]);
              final b = m != null ? int.parse(m.group(1)!) : 0;
              if (b > best) {
                for (var j = i + 1; j < lines.length; j++) {
                  if (lines[j].trim().isNotEmpty &&
                      !lines[j].startsWith('#')) {
                    best = b;
                    bestUri = lines[j].trim();
                    res = RegExp(r'RESOLUTION=(\d+x\d+)')
                        .firstMatch(lines[i])
                        ?.group(1);
                    break;
                  }
                }
              }
            }
          }
          bw = best < 0 ? 0 : best;
          if (bestUri != null) {
            pl = pl.resolve(bestUri);
            body = await text(pl);
          }
        }
        double dur = 0;
        for (final m in RegExp(r'#EXTINF:([\d.]+)').allMatches(body)) {
          dur += double.tryParse(m.group(1)!) ?? 0;
        }
        return VideoInfo(
            duration: dur > 0 ? dur : null,
            size: (dur > 0 && bw > 0) ? (dur * bw / 8).round() : null,
            sizeIsEstimate: true,
            resolution: res);
      }

      if (dash || uri.path.toLowerCase().endsWith('.mpd')) {
        final body = await text(uri);
        final mpd = _parseMpd(body, uri);
        return VideoInfo(
            duration: mpd.duration > 0 ? mpd.duration : null,
            size: (mpd.duration > 0 && mpd.bandwidth > 0)
                ? (mpd.duration * mpd.bandwidth / 8).round()
                : null,
            sizeIsEstimate: true,
            resolution: mpd.resolution);
      }

      final r = await get(uri, range: 'bytes=0-0');
      int? size;
      if (r.statusCode == 206) {
        final m = RegExp(r'/(\d+)$')
            .firstMatch(r.headers.value('content-range') ?? '');
        if (m != null) size = int.parse(m.group(1)!);
      } else if (r.statusCode < 400 && r.contentLength > 0) {
        size = r.contentLength;
      }
      final code = r.statusCode;
      await r.drain();
      if (code >= 400) throw HttpException('HTTP $code');
      return VideoInfo(size: size);
    } catch (e) {
      return VideoInfo(error: e.toString());
    } finally {
      c.close(force: true);
    }
  }
}

class VideoInfo {
  VideoInfo(
      {this.size,
      this.duration,
      this.resolution,
      this.sizeIsEstimate = false,
      this.error});
  final int? size;
  final double? duration;
  final String? resolution;
  final bool sizeIsEstimate;
  final String? error;
}

// ---------- MPEG-DASH manifest parsing (regex based) ----------

class _MpdInfo {
  _MpdInfo(
      this.init, this.segments, this.duration, this.bandwidth, this.resolution);
  final Uri? init;
  final List<Uri> segments;
  final double duration;
  final int bandwidth;
  final String? resolution;
}

class _SegSet {
  _SegSet(this.init, this.segs);
  final Uri? init;
  final List<Uri> segs;
}

double? _iso8601Dur(String? s) {
  if (s == null) return null;
  final m = RegExp(
          r'^P(?:(\d+)Y)?(?:(\d+)M)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?([\d.]+)?S?)?$')
      .firstMatch(s.trim());
  if (m == null) return null;
  double g(int i) => double.tryParse(m.group(i) ?? '') ?? 0;
  return g(1) * 31536000 +
      g(2) * 2592000 +
      g(3) * 86400 +
      g(4) * 3600 +
      g(5) * 60 +
      g(6);
}

String _tpl(String t, String repId, int bandwidth, int number, int time) {
  var s = t.replaceAll(r'$$', '\u0000');
  s = s.replaceAll(r'$RepresentationID$', repId);
  s = s.replaceAll(r'$Bandwidth$', '$bandwidth');
  s = s.replaceAllMapped(RegExp(r'\$Number(%0(\d+)d)?\$'), (m) {
    final pad = int.tryParse(m.group(2) ?? '') ?? 0;
    final v = '$number';
    return v.length < pad ? v.padLeft(pad, '0') : v;
  });
  s = s.replaceAllMapped(RegExp(r'\$Time(%0(\d+)d)?\$'), (m) {
    final pad = int.tryParse(m.group(2) ?? '') ?? 0;
    final v = '$time';
    return v.length < pad ? v.padLeft(pad, '0') : v;
  });
  return s.replaceAll('\u0000', r'$');
}

Uri _mpdBase(String scope, Uri current) {
  var b = current;
  for (final m in RegExp(r'<BaseURL[^>]*>([^<]+)</BaseURL>').allMatches(scope)) {
    b = b.resolve(m.group(1)!.trim());
  }
  return b;
}

_SegSet? _mpdSegments(
    String repAttrs, String repBody, String setBody, Uri docBase, double totalDur) {
  final repId = RegExp(r'\sid="([^"]+)"').firstMatch(repAttrs)?.group(1) ?? '';
  final bandwidth =
      int.tryParse(RegExp(r'bandwidth="(\d+)"').firstMatch(repAttrs)?.group(1) ?? '') ??
          0;

  for (final scope in [repBody, setBody]) {
    final scopeBase = _mpdBase(scope, docBase);

    // <SegmentList> with literal segment URLs
    final sl =
        RegExp(r'<SegmentList\b([^>]*)>(.*?)</SegmentList>', dotAll: true)
            .firstMatch(scope);
    if (sl != null) {
      final slBody = sl.group(2)!;
      Uri? initU;
      final initM = RegExp(r'<Initialization\b([^>]*?)/?>').firstMatch(slBody);
      if (initM != null) {
        final src = RegExp(r'sourceURL="([^"]+)"')
            .firstMatch(initM.group(1)!)
            ?.group(1);
        if (src != null) initU = scopeBase.resolve(src);
      }
      final segs = <Uri>[];
      for (final m in RegExp(r'<SegmentURL\b([^>]*?)/?>').allMatches(slBody)) {
        final media =
            RegExp(r'media="([^"]+)"').firstMatch(m.group(1)!)?.group(1);
        if (media != null) {
          segs.add(scopeBase.resolve(_tpl(media, repId, bandwidth, 0, 0)));
        }
      }
      if (segs.isNotEmpty) return _SegSet(initU, segs);
      continue;
    }

    // <SegmentTemplate> with $Number$ / $Time$ placeholders
    final st = RegExp(r'<SegmentTemplate\b([^>]*?)(?:/>|>(.*?)</SegmentTemplate>)',
            dotAll: true)
        .firstMatch(scope);
    if (st != null) {
      final attrs = st.group(1)!;
      final body = st.group(2) ?? '';
      final media = RegExp(r'\smedia="([^"]+)"').firstMatch(attrs)?.group(1);
      if (media == null) continue;
      final initTpl =
          RegExp(r'\sinitialization="([^"]+)"').firstMatch(attrs)?.group(1);
      final timescale =
          int.tryParse(RegExp(r'\stimescale="(\d+)"').firstMatch(attrs)?.group(1) ?? '') ??
              1;
      final startNumber = int.tryParse(
              RegExp(r'\sstartNumber="(\d+)"').firstMatch(attrs)?.group(1) ?? '') ??
          1;
      final segDur =
          int.tryParse(RegExp(r'\sduration="(\d+)"').firstMatch(attrs)?.group(1) ?? '');

      final times = <int>[];
      final tl = RegExp(r'<SegmentTimeline>(.*?)</SegmentTimeline>', dotAll: true)
          .firstMatch(body);
      if (tl != null) {
        var t = 0;
        for (final s in RegExp(r'<S\b([^>]*?)/?>').allMatches(tl.group(1)!)) {
          final a = s.group(1)!;
          final d =
              int.tryParse(RegExp(r'\sd="(\d+)"').firstMatch(a)?.group(1) ?? '') ?? 0;
          if (d <= 0) continue;
          final tt = int.tryParse(RegExp(r'\st="(\d+)"').firstMatch(a)?.group(1) ?? '');
          if (tt != null) t = tt;
          var r = int.tryParse(RegExp(r'\sr="(-?\d+)"').firstMatch(a)?.group(1) ?? '') ??
              0;
          if (r < 0) {
            final ticks = (totalDur * timescale).round();
            if (ticks <= 0) return null;
            r = ((ticks - t) / d).ceil() - 1;
          }
          for (var k = 0; k <= r; k++) {
            times.add(t);
            t += d;
          }
        }
      } else if (segDur != null && segDur > 0 && totalDur > 0) {
        final n = (totalDur * timescale / segDur).ceil();
        for (var i = 0; i < n; i++) {
          times.add(i * segDur);
        }
      }
      if (times.isEmpty) continue;

      final segs = <Uri>[];
      for (var i = 0; i < times.length; i++) {
        segs.add(
            scopeBase.resolve(_tpl(media, repId, bandwidth, startNumber + i, times[i])));
      }
      Uri? initU;
      if (initTpl != null) {
        initU = scopeBase.resolve(_tpl(initTpl, repId, bandwidth, 0, 0));
      }
      return _SegSet(initU, segs);
    }
  }
  return null;
}

_MpdInfo _parseMpd(String text, Uri base) {
  if (RegExp(r'schemeIdUri="urn:uuid:edef8ba9', caseSensitive: false)
      .hasMatch(text)) {
    throw Exception('Encrypted stream (DRM) is not supported');
  }

  final periodDur = _iso8601Dur(
          RegExp(r'<Period[^>]*\sduration="([^"]+)"').firstMatch(text)?.group(1)) ??
      0;
  final mpdDur = _iso8601Dur(
          RegExp(r'mediaPresentationDuration="([^"]+)"').firstMatch(text)?.group(1)) ??
      0;
  final totalDur = periodDur > 0 ? periodDur : mpdDur;

  // BaseURL chain at MPD / Period level (everything before the first AdaptationSet).
  final docBase = _mpdBase(text.split('<AdaptationSet').first, base);

  _SegSet? best;
  var bestScore = -1;
  var bestBw = 0;
  String? res;
  String? codecs;
  var sawAudio = false;

  final setRe = RegExp(r'<AdaptationSet\b([^>]*)>(.*?)</AdaptationSet>', dotAll: true);
  final repRe = RegExp(r'<Representation\b([^>]*?)(?:/>|>(.*?)</Representation>)',
      dotAll: true);

  for (final set in setRe.allMatches(text)) {
    final combined = '${set.group(1)}${set.group(2)}';
    final hasVideo = RegExp(
            r'mimeType="video|width="\d+"|codecs="[^"]*(avc|vp0?9|hev|hvc|av01|mp4v)',
            caseSensitive: false)
        .hasMatch(combined);
    final hasAudio = RegExp(
            r'mimeType="audio|codecs="[^"]*(mp4a|opus|ac-?3|ec-?3|vorbis)',
            caseSensitive: false)
        .hasMatch(combined);
    if (hasAudio && !hasVideo) {
      sawAudio = true;
      continue;
    }
    if (!hasVideo) continue;

    for (final rep in repRe.allMatches(set.group(2)!)) {
      final attrs = rep.group(1) ?? '';
      final body = rep.group(2) ?? '';
      final bw =
          int.tryParse(RegExp(r'bandwidth="(\d+)"').firstMatch(attrs)?.group(1) ?? '') ??
              0;
      final w = int.tryParse(
              RegExp(r'width="(\d+)"').firstMatch(attrs + body)?.group(1) ?? '') ??
          0;
      final h = int.tryParse(
              RegExp(r'height="(\d+)"').firstMatch(attrs + body)?.group(1) ?? '') ??
          0;
      // Prefer bandwidth; fall back to pixel count when bandwidth is absent.
      final score = bw > 0 ? bw * 1000000 + w * h : w * h;
      if (score <= bestScore) continue;
      final parsed = _mpdSegments(attrs, body, set.group(2)!, docBase, totalDur);
      if (parsed == null) continue;
      bestScore = score;
      bestBw = bw;
      best = parsed;
      res = (w > 0 && h > 0) ? '${w}x$h' : null;
      codecs = RegExp(r'codecs="([^"]+)"').firstMatch(attrs)?.group(1);
    }
  }

  if (best == null || best.segs.isEmpty) {
    throw Exception('No downloadable video track in DASH manifest');
  }
  if (sawAudio &&
      codecs != null &&
      !RegExp(r'mp4a|opus|ac-?3|ec-?3|vorbis|,', caseSensitive: false)
          .hasMatch(codecs)) {
    throw Exception(
        'This DASH stream has separate audio and video tracks, which is not supported');
  }
  return _MpdInfo(best.init, best.segs, totalDur, bestBw, res);
}
