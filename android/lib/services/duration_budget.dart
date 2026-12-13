/// Estimates how many spoken words fit in a dialogue window.
///
/// Anime Japanese is very compact; Hindi and English translations usually take
/// longer to say. Without a budget the translation overruns the scene and
/// overlaps the next line. These rates are STARTING VALUES: log the real
/// synthesized duration against [maxWords] and tune them.
class DurationBudget {
  // Natural spoken words per second, per target language.
  static const double _enWordsPerSecond = 2.7;
  static const double _hiWordsPerSecond = 2.3;
  // The synthesizer may speed up a little (up to ~1.15x) before it sounds rushed.
  static const double _speedHeadroom = 1.10;
  // Small lead-in/out so speech does not touch the scene boundary.
  static const double _marginSeconds = 0.15;

  static int wordCount(String text) =>
      text.trim().isEmpty ? 0 : text.trim().split(RegExp(r'\s+')).length;

  static int maxWords(double windowSeconds, String targetLanguage) {
    final rate = targetLanguage.toLowerCase().startsWith('hi')
        ? _hiWordsPerSecond
        : _enWordsPerSecond;
    final usable = (windowSeconds - _marginSeconds).clamp(0.3, 600.0);
    final words = (usable * rate * _speedHeadroom).floor();
    return words < 1 ? 1 : words;
  }

  /// Like [fits] but allows a 25% overrun: small overruns are absorbed by the
  /// synthesizer (gap borrowing, slight speed-up), so only clear overruns are
  /// sent back to the language model (each retry costs seconds on a phone).
  static bool fitsWithTolerance(
          String text, double windowSeconds, String targetLanguage,
          {double tolerance = 1.25}) =>
      wordCount(text) <=
      (maxWords(windowSeconds, targetLanguage) * tolerance).ceil();

  static bool fits(String text, double windowSeconds, String targetLanguage) =>
      wordCount(text) <= maxWords(windowSeconds, targetLanguage);
}
