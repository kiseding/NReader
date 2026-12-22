import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:synchronized/synchronized.dart';

import '../constant/prefer_key.dart';
import 'agent_services.dart';

/// The search/AI navigation mode shared by settings and the main page.
class AgentMode {
  AgentMode._();

  static const preferenceKey = PreferKey.aiMode;
  static final _enabled = ValueNotifier(false);
  static final _available = ValueNotifier(false);
  static final _writes = Lock();
  static ValueListenable<bool> get enabled => _enabled;
  static ValueListenable<bool> get available => _available;

  /// App startup calls this before the main page becomes available.
  static Future<void> load() async {
    try {
      final profiles = await AgentProfiles.load();
      _available.value = profiles.entries.any(_valid);
      final prefs = await SharedPreferences.getInstance();
      final requested = prefs.getBool(preferenceKey) ?? false;
      _enabled.value = requested && _available.value;
      if (requested && !_available.value) {
        await prefs.setBool(preferenceKey, false);
      }
    } on Object {
      _available.value = false;
      _enabled.value = false;
    }
  }

  /// A profile deletion and an in-flight switch must agree on the saved mode.
  static Future<void> updateProfiles(Iterable<AgentConfig> profiles) =>
      _writes.synchronized(() async {
        _available.value = profiles.any(_valid);
        if (_available.value || !_enabled.value) return;
        _enabled.value = false;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(preferenceKey, false);
      });

  static bool _valid(AgentConfig config) {
    try {
      config.validateForMode();
      return true;
    } on AgentFailure {
      return false;
    }
  }

  static Future<bool> setEnabled(bool value) => _writes.synchronized(() async {
    if (value && !_available.value) return false;
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(preferenceKey, value)) return false;
    _enabled.value = value;
    return true;
  });
}
