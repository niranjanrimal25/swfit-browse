import 'package:flutter/material.dart';

import 'browser_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SwiftBrowseApp());
}

class SwiftBrowseApp extends StatelessWidget {
  const SwiftBrowseApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SwiftBrowse',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        useMaterial3: true,
        brightness: Brightness.dark,
      ),
      home: const BrowserPage(),
    );
  }
}
