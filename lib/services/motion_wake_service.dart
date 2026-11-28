import 'package:flutter/services.dart';

import 'diagnostics_log.dart';
import 'veilid_service.dart';

/// Hardware significant-motion wake.
///
/// Android's TYPE_SIGNIFICANT_MOTION sensor is a one-shot, very-low-power
/// trigger that fires when the device really starts moving. It works even
/// while the phone is still and the location tracker is on the passive tier,
/// which is exactly the case where the app otherwise cannot tell that the
/// user left home.
///
/// Platform channel: app.thalionn.veilgrid/motion
///   start -> bool (armed; false when the device has no such sensor)
///   stop  -> true
///   onSignificantMotion (native -> Dart)
class MotionWakeService {
  MotionWakeService._();
  static final MotionWakeService instance = MotionWakeService._();

  static const MethodChannel _channel =
      MethodChannel('app.thalionn.veilgrid/motion');

  /// Invoked on every significant-motion event.
  void Function()? onMotion;

  bool _started = false;

  Future<void> start() async {
    if (_started) return;
    _started = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onSignificantMotion') {
        DiagnosticsLog.instance.log('MOTION', 'significant motion detected');
        // Always wake the node, even if no extra callback was registered.
        VeilidService.instance.setMoving(true);
        onMotion?.call();
      }
      return null;
    });
    try {
      final armed = await _channel.invokeMethod<bool>('start');
      DiagnosticsLog.instance.log(
        'MOTION',
        armed == true
            ? 'significant motion armed'
            : 'significant motion unavailable on this device',
      );
    } catch (e) {
      DiagnosticsLog.instance.log('MOTION', 'arm failed: $e');
    }
  }

  Future<void> stop() async {
    if (!_started) return;
    _started = false;
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }
}
