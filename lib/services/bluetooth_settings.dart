import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _channel = MethodChannel('com.k3engineering.dynamite_sampler/settings');

/// Platforms whose runtime Bluetooth permission can be changed in OS settings.
bool get supportsBluetoothSettings =>
    !kIsWeb &&
    switch (defaultTargetPlatform) {
      .android || .iOS || .macOS => true,
      _ => false,
    };

Future<void> openBluetoothSettings() =>
    _channel.invokeMethod<void>('openBluetoothSettings');
