/// Splits a paragraph into sentence-sized chunks for text-to-speech.
///
/// Engines such as HayaiTTS (sherpa-onnx Kokoro) synthesize an entire
/// utterance before playing it, so a long paragraph means several seconds of
/// silence before the first word. Speaking sentence by sentence starts the
/// audio after the first sentence and keeps synthesizing the rest meanwhile.
///
/// The splitter is deliberately conservative: it never splits an initial
/// ("Robert J. Green"), a common abbreviation ("Dr.", "e.g.", "p.m.") or a
/// decimal number, and it merges very short fragments into the next chunk so
/// the reader does not sound choppy.
library;

class TtsChunk {
  const TtsChunk(this.text, this.start);

  /// Text to speak (trimmed at both ends).
  final String text;

  /// Character offset of [text] inside the paragraph it came from.
  final int start;

  @override
  String toString() => 'TtsChunk($start, "${text.length > 40 ? '${text.substring(0, 40)}…' : text}")';
}

/// Sentences shorter than this are merged into the following sentence.
const int kMinChunkChars = 40;

const Set<String> _abbreviations = {
  'mr', 'mrs', 'ms', 'dr', 'prof', 'rev', 'sen', 'rep', 'gov', 'gen', 'lt',
  'col', 'capt', 'sgt', 'jr', 'sr', 'st', 'vs', 'etc', 'approx', 'fig', 'no',
  'inc', 'ltd', 'co', 'dept', 'univ', 'ave', 'blvd', 'rd', 'jan', 'feb', 'mar',
  'apr', 'jun', 'jul', 'aug', 'sep', 'sept', 'oct', 'nov', 'dec', 'am', 'pm',
  'al', 'cf', 'viz',
};

List<TtsChunk> splitTtsSentences(String paragraph) {
  final text = paragraph;
  if (text.trim().isEmpty) return const [];

  final ends = <int>[]; // index just past the terminating punctuation run
  for (var i = 0; i < text.length; i++) {
    final ch = text[i];
    if (ch != '.' && ch != '!' && ch != '?' && ch != '…') continue;

    // Absorb repeated terminators ("?!", "...") and closing quotes/brackets.
    var j = i + 1;
    while (j < text.length &&
        (text[j] == '.' ||
            text[j] == '!' ||
            text[j] == '?' ||
            text[j] == '…' ||
            text[j] == '"' ||
            text[j] == '”' ||
            text[j] == '’' ||
            text[j] == ')' ||
            text[j] == ']')) {
      j++;
    }
    // Must be followed by whitespace or the end of the text.
    if (j < text.length && !_isSpace(text[j])) {
      i = j - 1;
      continue;
    }

    if (!_isRealSentenceEnd(text, i, j)) {
      i = j - 1;
      continue;
    }

    ends.add(j);
    i = j - 1;
  }

  if (ends.isEmpty || ends.last != text.length) ends.add(text.length);

  final chunks = <TtsChunk>[];
  var start = 0;
  for (final end in ends) {
    final raw = text.substring(start, end);
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      start = end;
      continue;
    }
    final offset = start + (raw.length - raw.trimLeft().length);
    if (chunks.isNotEmpty && chunks.last.text.length < kMinChunkChars) {
      final previous = chunks.removeLast();
      final merged = text.substring(previous.start, offset + trimmed.length);
      chunks.add(TtsChunk(merged.trim(), previous.start));
    } else {
      chunks.add(TtsChunk(trimmed, offset));
    }
    start = end;
  }

  // Trailing whitespace-only remainder.
  return chunks;
}

bool _isSpace(String c) => c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\u00a0';

/// Rejects periods that belong to an initial, an abbreviation or a number.
bool _isRealSentenceEnd(String text, int punctIndex, int afterPunct) {
  final ch = text[punctIndex];
  if (ch == '!' || ch == '?') return true;

  // Ellipsis is a pause, not a sentence boundary we want to split on.
  if (ch == '…') return true;

  // Decimal number: 3.5, 1.2.3
  if (punctIndex > 0 &&
      punctIndex + 1 < text.length &&
      _isDigit(text[punctIndex - 1]) &&
      _isDigit(afterPunct < text.length ? text[afterPunct] : ' ')) {
    return false;
  }

  final token = _wordBefore(text, punctIndex);
  if (token.isEmpty) return true;

  // A single letter is an initial: "Robert J. Green".
  if (token.length == 1) return false;

  if (_abbreviations.contains(token.toLowerCase())) return false;

  // Require the next non-space character to look like the start of a sentence.
  var k = afterPunct;
  while (k < text.length && _isSpace(text[k])) {
    k++;
  }
  if (k >= text.length) return true;
  final next = text[k];
  return !(next.toLowerCase() == next && next.toUpperCase() != next);
}

String _wordBefore(String text, int index) {
  var k = index - 1;
  while (k >= 0 && (text[k].toLowerCase() != text[k].toUpperCase() || text[k] == '’' || text[k] == '\'')) {
    k--;
  }
  return text.substring(k + 1, index);
}

bool _isDigit(String c) => c.codeUnitAt(0) >= 48 && c.codeUnitAt(0) <= 57;
