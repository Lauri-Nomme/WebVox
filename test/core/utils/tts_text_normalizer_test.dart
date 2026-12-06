import 'package:flutter_test/flutter_test.dart';
import 'package:webvox/core/utils/tts_text_normalizer.dart';

void main() {
  group('TtsTextNormalizer', () {
    test('keeps a middle initial attached to the name', () {
      expect(
        TtsTextNormalizer.normalize('Robert J. Green wrote this.'),
        'Robert J Green wrote this.',
      );
    });

    test('keeps the last initial of a name attached to the sentence', () {
      expect(
        TtsTextNormalizer.normalize('The report was written by Robert J.'),
        'The report was written by Robert J',
      );
    });

    test('spells out dotted initialisms instead of pausing', () {
      expect(
        TtsTextNormalizer.normalize('The U.S. and the U.K. disagreed.'),
        'The U S and the U K disagreed.',
      );
      expect(
        TtsTextNormalizer.normalize('J.R.R. Tolkien wrote it.'),
        'J R R Tolkien wrote it.',
      );
      expect(TtsTextNormalizer.normalize('At 8 p.m. sharp.'), 'At 8 p m sharp.');
    });

    test('expands titles and abbreviations', () {
      expect(
        TtsTextNormalizer.normalize('Dr. Smith met Mrs. Doe.'),
        'Doctor Smith met Missus Doe.',
      );
      expect(
        TtsTextNormalizer.normalize('No. 5, etc. and e.g. this.'),
        'Number 5, et cetera and for example this.',
      );
    });

    test('expands month abbreviations', () {
      expect(
        TtsTextNormalizer.normalize('Signed on Jan. 5 and shipped Sept. 9.'),
        'Signed on January 5 and shipped September 9.',
      );
    });

    test('does not touch decimals, versions or numbers', () {
      expect(
        TtsTextNormalizer.normalize('It grew 3.5 percent in v2.1.'),
        'It grew 3.5 percent in v2.1.',
      );
    });

    test('rewrites pauses and separators', () {
      expect(
        TtsTextNormalizer.normalize('Wait… then go — now.'),
        'Wait, then go, now.',
      );
      expect(TtsTextNormalizer.normalize('Tom & Jerry · 5 min'), 'Tom and Jerry, 5 min');
    });

    test('strips article leftovers and citations', () {
      expect(TtsTextNormalizer.normalize('## Part 1: the night[12]'), 'Part 1: the night');
      expect(TtsTextNormalizer.normalize('• bullet point'), 'bullet point');
      expect(TtsTextNormalizer.normalize('**bold** text'), 'bold text');
    });

    test('replaces links with a readable word', () {
      expect(
        TtsTextNormalizer.normalize('See https://example.com/a/b for details.'),
        'See link for details.',
      );
    });
  });
}
