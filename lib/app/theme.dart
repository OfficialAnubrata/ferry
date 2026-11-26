import 'package:material_ui/material_ui.dart';

/// Ferry's palette, carried over from v1 (static/index.html).
@immutable
class FerryColors extends ThemeExtension<FerryColors> {
  const FerryColors({
    required this.hull,
    required this.deck,
    required this.deck2,
    required this.ink,
    required this.ink2,
    required this.ink3,
    required this.line,
    required this.lineStrong,
    required this.water,
    required this.waterInk,
    required this.buoy,
    required this.buoyInk,
    required this.kelp,
    required this.rust,
    required this.mine,
    required this.mineLine,
    required this.tile,
    required this.tint,
    required this.track,
  });

  final Color hull, deck, deck2, ink, ink2, ink3, line, lineStrong, water, waterInk;
  final Color buoy, buoyInk, kelp, rust, mine, mineLine, tile, tint, track;

  static const light = FerryColors(
    hull: Color(0xFFEDF1F1),
    deck: Color(0xFFFFFFFF),
    deck2: Color(0xFFF5F8F8),
    ink: Color(0xFF16303A),
    ink2: Color(0xFF4D646D),
    ink3: Color(0xFF7A8D94),
    line: Color(0xFFDCE3E5),
    lineStrong: Color(0xFFC4D0D3),
    water: Color(0xFF1D3A46),
    waterInk: Color(0xD1E2EDF0),
    buoy: Color(0xFFF5B800),
    buoyInk: Color(0xFF1A1400),
    kelp: Color(0xFF1F7A4F),
    rust: Color(0xFFB3392A),
    mine: Color(0xFFE1EBED),
    mineLine: Color(0xFFCCDADE),
    tile: Color(0xFFE6EDEE),
    tint: Color(0x1216303A),
    track: Color(0xFFD6E0E3),
  );

  static const dark = FerryColors(
    hull: Color(0xFF0D1A1F),
    deck: Color(0xFF13242B),
    deck2: Color(0xFF182D35),
    ink: Color(0xFFE2EBED),
    ink2: Color(0xFFA2B4BA),
    ink3: Color(0xFF6F858C),
    line: Color(0xFF21363E),
    lineStrong: Color(0xFF2E4852),
    water: Color(0xFF0B2A33),
    waterInk: Color(0xD1E2EDF0),
    buoy: Color(0xFFF5B800),
    buoyInk: Color(0xFF1A1400),
    kelp: Color(0xFF57C38F),
    rust: Color(0xFFF0806E),
    mine: Color(0xFF1A3540),
    mineLine: Color(0xFF24434F),
    tile: Color(0xFF1C333C),
    tint: Color(0x14E2EBED),
    track: Color(0xFF24404A),
  );

  @override
  FerryColors copyWith() => this;

  @override
  FerryColors lerp(FerryColors? other, double t) => t < .5 ? this : (other ?? this);
}

extension FerryTheme on BuildContext {
  FerryColors get fc => Theme.of(this).extension<FerryColors>()!;
}

const displayFont = 'Anton';

ThemeData ferryTheme(Brightness brightness) {
  final c = brightness == Brightness.dark ? FerryColors.dark : FerryColors.light;
  final scheme = ColorScheme(
    brightness: brightness,
    primary: c.buoy,
    onPrimary: c.buoyInk,
    secondary: c.water,
    onSecondary: Colors.white,
    error: c.rust,
    onError: Colors.white,
    surface: c.deck,
    onSurface: c.ink,
    surfaceContainerHighest: c.deck2,
    outline: c.lineStrong,
    outlineVariant: c.line,
  );
  final base = ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    brightness: brightness,
    fontFamily: 'Fira Sans',
    scaffoldBackgroundColor: c.hull,
    extensions: [c],
  );
  final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(10));
  return base.copyWith(
    textTheme: base.textTheme.apply(bodyColor: c.ink, displayColor: c.ink),
    dividerTheme: DividerThemeData(color: c.line, space: 1, thickness: 1),
    appBarTheme: AppBarTheme(
      backgroundColor: c.deck,
      foregroundColor: c.ink,
      elevation: 0,
      scrolledUnderElevation: 0,
      shape: Border(bottom: BorderSide(color: c.line)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: c.buoy,
        foregroundColor: c.buoyInk,
        shape: shape,
        minimumSize: const Size(44, 44),
        textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14.5, fontFamily: 'Fira Sans'),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: c.ink,
        side: BorderSide(color: c.lineStrong),
        shape: shape,
        minimumSize: const Size(40, 40),
        textStyle: const TextStyle(fontWeight: FontWeight.w500, fontSize: 14.5, fontFamily: 'Fira Sans'),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(foregroundColor: c.ink2, shape: shape),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: c.hull,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: c.lineStrong)),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: c.lineStrong)),
      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: c.ink, width: 1.5)),
      hintStyle: TextStyle(color: c.ink3),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: c.deck,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: const Color(0xFF16303A),
      contentTextStyle: const TextStyle(color: Color(0xFFEEF4F5), fontFamily: 'Fira Sans', fontSize: 14.5),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? c.buoyInk : null),
      trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? c.buoy : null),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: c.ink, linearTrackColor: c.track),
  );
}
