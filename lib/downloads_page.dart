import 'package:flutter/material.dart';

import 'downloader.dart';

class DownloadsPage extends StatelessWidget {
  const DownloadsPage({super.key});

  String _fmt(num b) {
    if (b > 1 << 30) return '${(b / (1 << 30)).toStringAsFixed(2)} GB';
    if (b > 1 << 20) return '${(b / (1 << 20)).toStringAsFixed(1)} MB';
    return '${(b / 1024).toStringAsFixed(0)} KB';
  }

  @override
  Widget build(BuildContext context) {
    final m = DownloadManager.instance;
    return Scaffold(
      appBar: AppBar(title: const Text('Downloads')),
      body: ListenableBuilder(
        listenable: m,
        builder: (context, _) {
          if (m.tasks.isEmpty) {
            return const Center(child: Text('No downloads yet'));
          }
          return ListView(
            children: [
              for (final t in m.tasks)
                ListenableBuilder(
                  listenable: t,
                  builder: (context, _) {
                    final hls = t.hls || t.url.toLowerCase().contains('.m3u8');
                    String sub;
                    switch (t.state) {
                      case DlState.running:
                        sub = hls
                            ? 'Downloading ${((t.progress ?? 0) * 100).toStringAsFixed(0)}%'
                            : '${_fmt(t.received)}${t.total > 0 ? ' / ${_fmt(t.total)}' : ''}  •  ${_fmt(t.speed)}/s';
                      case DlState.done:
                        sub = 'Saved: ${t.path}';
                      case DlState.failed:
                        sub = 'Failed: ${t.error}';
                      case DlState.canceled:
                        sub = 'Canceled';
                      case DlState.queued:
                        sub = 'Queued';
                    }
                    return ListTile(
                      leading: Icon(t.state == DlState.done
                          ? Icons.check_circle
                          : t.state == DlState.failed
                              ? Icons.error
                              : Icons.downloading),
                      title: Text(t.title, maxLines: 1),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(sub, maxLines: 3),
                          if (t.state == DlState.running)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: LinearProgressIndicator(value: t.progress),
                            ),
                        ],
                      ),
                      trailing: t.state == DlState.running
                          ? IconButton(
                              icon: const Icon(Icons.close),
                              onPressed: () => m.cancel(t))
                          : null,
                    );
                  },
                ),
            ],
          );
        },
      ),
    );
  }
}
