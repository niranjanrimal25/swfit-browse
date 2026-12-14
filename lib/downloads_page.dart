import 'package:flutter/material.dart';

import 'downloader.dart';

class DownloadsPage extends StatelessWidget {
  const DownloadsPage({super.key});

  static const _accent = Color(0xFF8AB4F8);

  String _fmt(num b) {
    if (b > 1 << 30) return '${(b / (1 << 30)).toStringAsFixed(2)} GB';
    if (b > 1 << 20) return '${(b / (1 << 20)).toStringAsFixed(1)} MB';
    return '${(b / 1024).toStringAsFixed(0)} KB';
  }

  String _fmtEta(int sec) {
    final d = Duration(seconds: sec);
    final h = d.inHours;
    final m = d.inMinutes % 60;
    final s = d.inSeconds % 60;
    String two(int n) => n.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(s)}' : '$m:${two(s)}';
  }

  String _fmtSpeed(double bps) => '${_fmt(bps)}/s';

  (IconData, Color) _stateVisual(DownloadTask t) {
    switch (t.state) {
      case DlState.done:
        return (Icons.check_circle, Colors.lightGreenAccent);
      case DlState.failed:
        return (Icons.error, Colors.redAccent);
      case DlState.canceled:
        return (Icons.cancel, Colors.white38);
      case DlState.running:
        return (Icons.downloading, _accent);
      case DlState.queued:
        return (Icons.schedule, Colors.white38);
    }
  }

  Widget _tile(DownloadManager m, DownloadTask t) {
    final stream = t.hls ||
        t.dash ||
        t.url.toLowerCase().contains('.m3u8') ||
        t.url.toLowerCase().contains('.mpd');
    final (icon, color) = _stateVisual(t);
    String sub;
    switch (t.state) {
      case DlState.running:
        final eta = t.etaSeconds;
        final etaStr = eta != null ? '  •  ETA ${_fmtEta(eta)}' : '';
        sub = stream
            ? 'Downloading ${((t.progress ?? 0) * 100).toStringAsFixed(0)}%  •  ${_fmtSpeed(t.speed)}$etaStr'
            : '${_fmt(t.received)}${t.total > 0 ? ' / ${_fmt(t.total)}' : ''}  •  ${_fmtSpeed(t.speed)}$etaStr';
      case DlState.done:
        sub = 'Saved: ${t.path}';
      case DlState.failed:
        sub = 'Failed: ${t.error}';
      case DlState.canceled:
        sub = 'Canceled';
      case DlState.queued:
        sub = 'Queued';
    }
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
        child: Row(
          children: [
            CircleAvatar(
              backgroundColor: color.withValues(alpha: 0.12),
              child: Icon(icon, color: color, size: 22),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(t.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(sub,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12.5,
                          color: t.state == DlState.failed
                              ? Colors.redAccent
                              : Colors.white54)),
                  if (t.state == DlState.running) ...[
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: t.progress,
                        minHeight: 5,
                        backgroundColor: Colors.white.withValues(alpha: 0.08),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (t.state == DlState.running)
              IconButton(
                tooltip: 'Cancel',
                icon: const Icon(Icons.close),
                onPressed: () => m.cancel(t),
              )
            else
              IconButton(
                tooltip: 'Remove from list',
                icon: const Icon(Icons.delete_outline),
                onPressed: () => m.remove(t),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final m = DownloadManager.instance;
    return ListenableBuilder(
      listenable: m,
      builder: (context, _) {
        final hasFinished = m.tasks
            .any((t) => t.state != DlState.running && t.state != DlState.queued);
        return Scaffold(
          backgroundColor: const Color(0xFF0F1218),
          appBar: AppBar(
            title: const Text('Downloads'),
            backgroundColor: const Color(0xFF0F1218),
            surfaceTintColor: Colors.transparent,
            actions: [
              if (hasFinished)
                TextButton(
                  onPressed: m.clearFinished,
                  child: const Text('CLEAR FINISHED',
                      style: TextStyle(fontSize: 12, letterSpacing: 0.5)),
                ),
            ],
          ),
          body: m.tasks.isEmpty
              ? Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.download_for_offline_outlined,
                          size: 64,
                          color: Colors.white.withValues(alpha: 0.15)),
                      const SizedBox(height: 16),
                      const Text('No downloads yet',
                          style:
                              TextStyle(color: Colors.white54, fontSize: 16)),
                      const SizedBox(height: 4),
                      const Text('Videos you download will appear here',
                          style:
                              TextStyle(color: Colors.white30, fontSize: 13)),
                    ],
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  itemCount: m.tasks.length,
                  itemBuilder: (context, index) {
                    final t = m.tasks[index];
                    return ListenableBuilder(
                      listenable: t,
                      builder: (context, _) => _tile(m, t),
                    );
                  },
                ),
        );
      },
    );
  }
}
