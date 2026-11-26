import 'dart:io';

import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

final _log = Logger('android');

/// Android-only glue implemented in MainActivity.kt:
///  * requests ACCESS_LOCAL_NETWORK on Android 17+ (target SDK 37), without
///    which UDP fails with EPERM and TCP to LAN addresses times out;
///  * holds a Wi-Fi multicast lock so broadcast/mDNS packets are delivered;
///  * reports connectivity changes so discovery restarts right away;
///  * holds a low-latency Wi-Fi lock while files move, so power saving does
///    not throttle the radio.
class AndroidNetwork {
  static const _channel = MethodChannel('app.ferry/network');

  static Future<bool> prepare({void Function()? onNetworkChanged}) async {
    if (!Platform.isAndroid) return true;
    try {
      if (onNetworkChanged != null) {
        _channel.setMethodCallHandler((call) async {
          if (call.method == 'networkChanged') onNetworkChanged();
        });
      }
      final granted = await _channel.invokeMethod<bool>('requestLocalNetwork') ?? true;
      await _channel.invokeMethod<void>('acquireMulticastLock');
      return granted;
    } on PlatformException catch (e) {
      _log.warning('Android network setup failed: $e');
      return false;
    } on MissingPluginException {
      return true;
    }
  }

  static Future<void> setHighPerformance(bool on) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('setHighPerformance', on);
    } on PlatformException catch (e) {
      _log.fine('Wi-Fi lock unavailable: $e');
    } on MissingPluginException {
      // Older build of the Android side.
    }
  }
}
