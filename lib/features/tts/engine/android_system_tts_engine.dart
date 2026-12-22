import 'dart:async';
import 'dart:io';

import 'package:flutter_tts/flutter_tts.dart';
import 'package:lotti/features/tts/engine/tts_engine.dart';
import 'package:meta/meta.dart';
import 'package:path_provider/path_provider.dart';

/// On-device TTS through Android's own system speech engine (Google Speech
/// Services or whichever engine is installed). Free, no model download, and
/// it speaks Urdu with the system "ur-PK" voice.
///
/// Text written in Urdu (Arabic script) is spoken with the Urdu voice; other
/// text uses the requested language, falling back to English.
class AndroidSystemTtsEngine implements TtsEngine {
  AndroidSystemTtsEngine();

  static bool get isPlatformSupported => Platform.isAndroid;

  final FlutterTts _tts = FlutterTts();
  bool _initialized = false;
  Future<void> _queue = Future.value();
  String? _lastLanguage;

  /// The voice language the most recent [synthesizeToFile] call selected
  /// (for example `ur-PK` for Urdu script). Read-only; lets the end-to-end
  /// test check the language choice without changing it.
  @visibleForTesting
  String? get lastLanguage => _lastLanguage;

  static final RegExp _arabicScript = RegExp(r'[\u0600-\u06FF\u0750-\u077F]');

  @override
  bool get isSupported => true;

  Future<void> _init() async {
    if (_initialized) return;
    await _tts.awaitSynthCompletion(true);
    await _tts.setSpeechRate(0.5);
    await _tts.setPitch(1);
    _initialized = true;
  }

  Future<String> _pickLanguage(String text, String language) async {
    // App stays in English; Urdu-script text gets the Urdu voice, everything
    // else the English (or requested) voice.
    final urdu = _arabicScript.hasMatch(text);
    final candidates = <String>[
      if (urdu) 'ur-PK',
      if (!urdu && language.isNotEmpty && language != 'na') language,
      if (!urdu) 'en-US',
      'ur-PK',
      'en-US',
    ];
    for (final candidate in candidates) {
      try {
        final available = await _tts.isLanguageAvailable(candidate);
        if (available == true) return candidate;
      } on Object {
        // Try the next one.
      }
    }
    return 'en-US';
  }

  @override
  Future<File> synthesizeToFile({
    required String text,
    required String voiceId,
    required String modelDirectory,
    required String language,
  }) {
    final completer = Completer<File>();
    _queue = _queue.then((_) async {
      try {
        await _init();
        final picked = await _pickLanguage(text, language);
        _lastLanguage = picked;
        await _tts.setLanguage(picked);
        final dir = await getTemporaryDirectory();
        final path =
            '${dir.path}/system_tts_${DateTime.now().microsecondsSinceEpoch}.wav';
        final result = await _tts.synthesizeToFile(text, path, true);
        final file = File(path);
        if (result != 1 && !file.existsSync()) {
          throw StateError('Android TTS could not synthesize speech.');
        }
        // Synthesis may finish writing slightly after the callback.
        for (var i = 0; i < 50 && !file.existsSync(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        completer.complete(file);
      } on Object catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  @override
  Future<void> dispose() async {
    await _tts.stop();
  }
}
