import 'package:flutter_test/flutter_test.dart';
import 'package:webvox/core/utils/tts_sentence_splitter.dart';

void main() {
  group('splitTtsSentences', () {
    test('keeps a sentence with initials and abbreviations together', () {
      const text =
          'Robert J. Green met the U.S. delegation at 8 p.m. on Jan. 5.';
      final chunks = splitTtsSentences(text);
      expect(chunks.length, 1);
      expect(chunks.single.text, text);
      expect(chunks.single.start, 0);
    });

    test('splits two sentences', () {
      const text =
          'The first sentence is long enough to stand on its own here. The second sentence also carries enough words to keep.';
      final chunks = splitTtsSentences(text);
      expect(chunks.length, 2);
      expect(chunks[0].text, 'The first sentence is long enough to stand on its own here.');
      expect(chunks[1].text, 'The second sentence also carries enough words to keep.');
      expect(chunks[1].start, text.indexOf('The second'));
    });

    test('does not split decimals', () {
      const text = 'The price rose 3.5 percent today and that was expected by most analysts.';
      expect(splitTtsSentences(text).length, 1);
    });

    test('merges a short fragment into the next sentence', () {
      const text = 'Yes. But the rest of this paragraph is long enough to be read in a single chunk by the engine.';
      final chunks = splitTtsSentences(text);
      expect(chunks.length, 1);
      expect(chunks.single.text, text);
    });

    test('honours question and exclamation marks', () {
      const text = 'Is this the first sentence of the paragraph? Yes, and here is another one that is long enough.';
      expect(splitTtsSentences(text).length, 2);
    });

    test('returns nothing for blank input', () {
      expect(splitTtsSentences('   '), isEmpty);
      expect(splitTtsSentences(''), isEmpty);
    });

    test('chunk offsets point into the original paragraph', () {
      const text =
          'First sentence here with plenty of words to avoid merging. Second sentence follows with enough words too.';
      final chunks = splitTtsSentences(text);
      for (final chunk in chunks) {
        expect(text.substring(chunk.start, chunk.start + chunk.text.length), chunk.text);
      }
    });
  });
}
