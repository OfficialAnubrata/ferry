import 'dart:io';
import 'dart:ui';

import 'package:device_info_plus/device_info_plus.dart';

import '../transfer_engine/file_names.dart';

/// How this device describes itself before the user picks a name.
class DeviceProfile {
  const DeviceProfile({required this.defaultName, required this.kind, required this.platform});
  final String defaultName;
  final String kind; // phone | tablet | computer
  final String platform;

  static String get platformName {
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
    return 'other';
  }

  static bool get isMobile => Platform.isAndroid || Platform.isIOS;
  static bool get isDesktop => Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  static Future<DeviceProfile> detect() async {
    var kind = 'computer';
    if (isMobile) {
      final view = PlatformDispatcher.instance.views.first;
      final shortest = view.physicalSize.shortestSide / view.devicePixelRatio;
      kind = shortest >= 600 ? 'tablet' : 'phone';
    }
    String name;
    try {
      final info = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final a = await info.androidInfo;
        final brand = a.brand.isEmpty ? '' : '${a.brand[0].toUpperCase()}${a.brand.substring(1)} ';
        name = a.model.toLowerCase().startsWith(a.brand.toLowerCase()) ? a.model : '$brand${a.model}';
      } else if (Platform.isIOS) {
        final i = await info.iosInfo;
        name = i.modelName.isNotEmpty ? i.modelName : i.name;
      } else if (Platform.isMacOS) {
        name = (await info.macOsInfo).computerName;
      } else if (Platform.isWindows) {
        name = (await info.windowsInfo).computerName;
      } else {
        name = Platform.localHostname;
      }
    } catch (_) {
      name = Platform.localHostname;
    }
    final fallback = switch (kind) { 'phone' => 'Phone', 'tablet' => 'Tablet', _ => 'Computer' };
    return DeviceProfile(defaultName: cleanLabel(name, fallback), kind: kind, platform: platformName);
  }
}
