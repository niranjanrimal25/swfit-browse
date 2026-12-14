import 'dart:async';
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
  DlState state = DlState.queued;
  int received = 0;
  int total = 0; // 0 = unknown
  double speed = 0; // bytes/sec
  String? error;
  String? path;
  bool canceled = false;

  double? get progress => total > 0 ? (received / total).clamp(0, 1) : null;

  void update() => notifyListeners();
}

class DownloadManager extends ChangeNotifier {
  DownloadManager._();
  static final DownloadManager instance = DownloadManager._();

  static const int connections = 8;
  static const int hlsWorkers = 8;

  final List<DownloadTask> tasks = [];
  int _nextId = 1;

  DownloadTask add(String url, Map<String, String> headers, String title,
      {bool hls = false}) {
    final t = DownloadTask(
        id: _nextId++, url: url, headers: headers, title: _clean(title));
    t.hls = hls;
    tasks.insert(0, t);
    notifyListeners();
    _run(t);
    return t;
  }

  void cancel(DownloadTask t) {
    t.canceled = true;
    t.state = DlState.canceled;
    t.update();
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
    // speed meter
    int last = 0;
    final timer = Timer.periodic(const Duration(seconds: 1), (_) {
      t.speed = (t.received - last).toDouble();
      last = t.received;
      t.update();
    });
    try {
      final dir = await _saveDir();
      final uri = Uri.parse(t.url);
      final isHls = t.hls || uri.path.toLowerCase().endsWith('.m3u8');
      String out;
      if (isHls) {
        out = await _hls(t, dir, uri);
      } else {
        out = await _direct(t, dir, uri);
      }
      if (t.canceled) return;
      t.path = out;
      t.state = DlState.done;
      final lower = out.toLowerCase();
      if (lower.endsWith('.mp4') ||
          lower.endsWith('.mkv') ||
          lower.endsWith('.webm') ||
          lower.endsWith('.mov')) {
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
    c.autoUncompress = false;
    c.maxConnectionsPerHost = 32;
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
    final m = RegExp(r'\.(mp4|webm|mkv|mov|m4v|ts)$', caseSensitive: false)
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

      var ext = _extFromUrl(uri);
      if (ctype == 'video/webm') ext = 'webm';
      if (ctype == 'video/quicktime') ext = 'mov';
      if (ctype == 'video/mp4' || (ctype?.startsWith('video/') == true && !RegExp(r'\.(mp4|webm|mkv|mov|m4v)$').hasMatch(uri.path))) {
        if (ctype != 'video/webm' && ctype != 'video/quicktime') ext = 'mp4';
      }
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

      final n = connections;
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

  // ---------- HLS ----------
  Future<String> _text(HttpClient c, Uri u, Map<String, String> h) async {
    final res = await _get(c, u, h);
    final b = BytesBuilder();
    await for (final x in res) {
      b.add(x);
    }
    return String.fromCharCodes(b.takeBytes());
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
      final out = File('${dir.path}/${t.title}_${t.id}.$ext');
      if (t.canceled) {
        await tmp.delete(recursive: true);
        return out.path;
      }
      final sink = out.openWrite();
      for (var i = 0; i < all.length; i++) {
        await sink.addStream(File('${tmp.path}/s$i').openRead());
      }
      await sink.close();
      await tmp.delete(recursive: true);
      return out.path;
    } finally {
      c.close(force: true);
    }
  }

  // ---------- Probing (size / duration) ----------
  static Future<VideoInfo> probe(String url, Map<String, String> headers,
      {bool hls = false}) async {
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

      if (hls || uri.path.toLowerCase().endsWith('.m3u8')) {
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
          return String.fromCharCodes(b.takeBytes());
        }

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
