import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// Shared iOS tokens. Resolve dynamic colors in the consuming widget's context.
abstract final class IosColors {
  static const groupedBackground = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFF2F2F7),
    darkColor: Color(0xFF000000),
  );
  static const cell = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFFFFFFF),
    darkColor: Color(0xFF1C1C1E),
  );
  static const separator = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFE5E5EA),
    darkColor: Color(0xFF38383A),
  );
  static const secondaryLabel = CupertinoDynamicColor.withBrightness(
    color: Color(0xFF6C6C70),
    darkColor: Color(0xFF98989F),
  );
  static const label = CupertinoDynamicColor.withBrightness(
    color: Color(0xFF000000),
    darkColor: Color(0xFFFFFFFF),
  );
  static const accent = CupertinoDynamicColor.withBrightness(
    color: Color(0xFF0060DF),
    darkColor: Color(0xFF4D8DFF),
  );
  static const warning = Color(0xFFFF9500);
  static const warningLabel = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFA84300),
    darkColor: Color(0xFFFFB45C),
  );
  static const warningBackground = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFFFF1E0),
    darkColor: Color(0xFF382511),
  );
  static const success = CupertinoDynamicColor.withBrightness(
    color: Color(0xFF1E7D32),
    darkColor: Color(0xFF6CDB85),
  );
  static const statusGreen = Color(0xFF34C759);
  static const destructive = CupertinoDynamicColor.withBrightness(
    color: Color(0xFFC4161C),
    darkColor: Color(0xFFFF6961),
  );

  static Color resolve(Color color, BuildContext context) =>
      CupertinoDynamicColor.resolve(color, context);
}

abstract final class IosTypography {
  static const largeTitle = TextStyle(
    fontSize: 34,
    fontWeight: FontWeight.w700,
  );
  static const navigationTitle = TextStyle(
    fontSize: 17,
    fontWeight: FontWeight.w600,
  );
  static const body = TextStyle(fontSize: 17);
  static const caption = TextStyle(fontSize: 13);
  static const groupLabel = TextStyle(fontSize: 13, letterSpacing: .2);
}

abstract final class IosTheme {
  static ThemeData material(Brightness brightness) {
    final dark = brightness == Brightness.dark;
    final accent = dark ? IosColors.accent.darkColor : IosColors.accent.color;
    final background = dark
        ? IosColors.groupedBackground.darkColor
        : IosColors.groupedBackground.color;
    final cell = dark ? IosColors.cell.darkColor : IosColors.cell.color;
    final label = dark ? Colors.white : Colors.black;
    return ThemeData(
      useMaterial3: true,
      platform: TargetPlatform.iOS,
      brightness: brightness,
      scaffoldBackgroundColor: background,
      colorScheme:
          ColorScheme.fromSeed(
            seedColor: accent,
            brightness: brightness,
          ).copyWith(
            primary: accent,
            onPrimary: dark ? Colors.black : Colors.white,
            surface: cell,
            error: dark
                ? IosColors.destructive.darkColor
                : IosColors.destructive.color,
          ),
      cupertinoOverrideTheme: CupertinoThemeData(
        brightness: brightness,
        primaryColor: accent,
        primaryContrastingColor: dark ? Colors.black : Colors.white,
        scaffoldBackgroundColor: background,
        barBackgroundColor: cell,
        textTheme: CupertinoTextThemeData(
          primaryColor: accent,
          textStyle: const CupertinoTextThemeData().textStyle.copyWith(
            color: label,
            fontSize: 17,
          ),
          navTitleTextStyle: const CupertinoTextThemeData().navTitleTextStyle
              .copyWith(
                color: label,
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
          navLargeTitleTextStyle: const CupertinoTextThemeData()
              .navLargeTitleTextStyle
              .copyWith(
                color: label,
                fontSize: 34,
                fontWeight: FontWeight.w700,
              ),
        ),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
          TargetPlatform.android: CupertinoPageTransitionsBuilder(),
        },
      ),
      inputDecorationTheme: const InputDecorationTheme(
        border: OutlineInputBorder(),
        errorMaxLines: 3,
      ),
    );
  }
}
