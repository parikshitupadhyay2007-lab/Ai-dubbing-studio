import 'package:flutter_test/flutter_test.dart';
import 'package:ai_dubbing_studio/services/duration_budget.dart';

void main() {
  test('word budget grows with the scene length', () {
    expect(DurationBudget.maxWords(1.0, 'en'), 2);
    expect(DurationBudget.maxWords(2.0, 'en'), 5);
    expect(DurationBudget.maxWords(2.0, 'hi'), 4);
    expect(DurationBudget.maxWords(0.2, 'en'), 1);
  });

  test('fits compares spoken word count with the budget', () {
    expect(DurationBudget.fits('Thank you', 1.0, 'en'), isTrue);
    expect(DurationBudget.fits('I really do not know what to say now', 1.0, 'en'),
        isFalse);
    expect(DurationBudget.fits('', 1.0, 'en'), isTrue);
  });

  test('tolerance accepts small overruns but not large ones', () {
    // 1.0 s -> 2 words; tolerance 1.25 -> 3 words allowed.
    expect(DurationBudget.fitsWithTolerance('one two three', 1.0, 'en'), isTrue);
    expect(DurationBudget.fitsWithTolerance('one two three four', 1.0, 'en'),
        isFalse);
  });
}
