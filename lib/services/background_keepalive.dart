import 'package:flutter/services.dart';

/// Keeps the app process schedulable while the Veilid node is parked.
///
/// Parking stops the location foreground service (its high-accuracy request
/// pins GNSS). Without a foreground service Android freezes the cached process
/// and the parked sync timers stop, so this service takes over with no
/// location request at all.
class BackgroundKeepAlive {
  BackgroundKeepAlive._();

  static const _channel = MethodChannel('app.thalionn.veilgrid/keepalive');

  /// Returns false when Android refuses to start the service.
  static Future<bool> start() async {
    try {
      return await _channel.invokeMethod<bool>('start') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> stop() async {
    try {
      await _channel.invokeMethod<bool>('stop');
    } catch (_) {}
  }
}
