import 'package:flutter_test/flutter_test.dart';
import 'package:lotti/features/ai/util/nvidia_builtin_seeding.dart';
import 'package:lotti/features/ai/util/urdu_to_english.dart';

void main() {
  group('toCleanEnglish', () {
    test('never loses input when no translation can be had', () async {
      // Unit tests run without --dart-define=NVIDIA_API_KEY, so there is no
      // built-in model: every input must come back exactly as given.
      expect(hasBuiltInNvidia, isFalse);
      for (final input in [
        '',
        ' ',
        'a',
        'کل صبح دس بجے کلائنٹ کو ویڈیو بھیجنی ہے',
        'kal subha 10 baje client ko video bhejni hai',
        'Already English.',
      ]) {
        expect(await toCleanEnglish(input), input);
      }
    });

    test('is a no-op when switched off', () async {
      final before = UrduToEnglish.enabled;
      addTearDown(() => UrduToEnglish.enabled = before);
      UrduToEnglish.enabled = false;
      expect(await toCleanEnglish('kal milte hain'), 'kal milte hain');
    });

    test('defaults on for this build', () {
      expect(UrduToEnglish.enabled, isTrue);
      expect(UrduToEnglish.timeout, const Duration(seconds: 20));
    });
  });

  test('hasArabicScript tells Urdu script from Latin text', () {
    expect(UrduToEnglish.hasArabicScript('ویڈیو بھیجنی ہے'), isTrue);
    expect(UrduToEnglish.hasArabicScript('video bhejni hai'), isFalse);
    expect(UrduToEnglish.hasArabicScript('Send the video at 10'), isFalse);
  });
}
