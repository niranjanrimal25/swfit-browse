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
    const accent = Color(0xFF8AB4F8);
    return MaterialApp(
      title: 'SwiftBrowse',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.indigo,
          brightness: Brightness.dark,
        ).copyWith(primary: accent),
        scaffoldBackgroundColor: const Color(0xFF0F1218),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF0F1218),
          surfaceTintColor: Colors.transparent,
          elevation: 0,
        ),
        snackBarTheme: SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12)),
        ),
        popupMenuTheme: PopupMenuThemeData(
          color: const Color(0xFF1C222B),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14)),
        ),
        bottomSheetTheme: const BottomSheetThemeData(
          backgroundColor: Color(0xFF14181F),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          showDragHandle: true,
        ),
        cardTheme: CardThemeData(
          color: const Color(0xFF171C24),
          elevation: 0,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16)),
          margin: EdgeInsets.zero,
        ),
        iconButtonTheme: IconButtonThemeData(
          style: IconButton.styleFrom(foregroundColor: Colors.white70),
        ),
      ),
      home: const BrowserPage(),
    );
  }
}
