/// Text normalization applied right before the text is handed to the platform
/// TTS engine.
///
/// Android engines (Google TTS in particular) treat the period in an initial
/// like `Robert J. Green` as a sentence boundary, so the name is read as
/// "Robert J — pause — Green". The same happens with dotted initialisms and
/// most abbreviations. Engines also read article leftovers (`##`, `[12]`,
/// `https://…`) literally.
///
/// The normalizer rewrites only what is spoken; the article text stored and
/// displayed keeps its original punctuation.
class TtsTextNormalizer {
  const TtsTextNormalizer._();

  /// Abbreviations that are expanded to what they actually mean. Applied
  /// before the dotted-initialism rule so `e.g.` is not read as "e g".
  static const Map<String, String> _replacements = {
    r'\bMr\.': 'Mister',
    r'\bMrs\.': 'Missus',
    r'\bMs\.': 'Miz',
    r'\bDr\.': 'Doctor',
    r'\bProf\.': 'Professor',
    r'\bRev\.': 'Reverend',
    r'\bSen\.': 'Senator',
    r'\bRep\.': 'Representative',
    r'\bGov\.': 'Governor',
    r'\bGen\.': 'General',
    r'\bLt\.': 'Lieutenant',
    r'\bCol\.': 'Colonel',
    r'\bCapt\.': 'Captain',
    r'\bSgt\.': 'Sergeant',
    r'\bJr\.': 'Junior',
    r'\bSr\.': 'Senior',
    r'\bSt\.': 'Saint',
    r'\bvs\.': 'versus',
    r'\betc\.': 'et cetera',
    r'\bapprox\.': 'approximately',
    r'\bFig\.': 'Figure',
    r'\bNo\.': 'Number',
    r'\bInc\.': 'Incorporated',
    r'\bLtd\.': 'Limited',
    r'\bDept\.': 'Department',
    r'\bUniv\.': 'University',
    r'\bAve\.': 'Avenue',
    r'\bBlvd\.': 'Boulevard',
    r'\bRd\.': 'Road',
    r'\bJan\.': 'January',
    r'\bFeb\.': 'February',
    r'\bMar\.': 'March',
    r'\bApr\.': 'April',
    r'\bJun\.': 'June',
    r'\bJul\.': 'July',
    r'\bAug\.': 'August',
    r'\bSept?\.': 'September',
    r'\bOct\.': 'October',
    r'\bNov\.': 'November',
    r'\bDec\.': 'December',
    r'\be\.g\.': 'for example',
    r'\bi\.e\.': 'that is',
  };

  static String normalize(String input) {
    var text = input.trim();
    if (text.isEmpty) return text;

    // Article/markdown leftovers.
    text = text.replaceFirst(RegExp(r'^#{1,6}\s*'), '');
    text = text.replaceFirst(RegExp(r'^[•\-*]\s+'), '');
    text = text.replaceAllMapped(RegExp(r'\*+([^*]+)\*+'), (m) => m[1]!);
    text = text.replaceAll(RegExp(r'\[[^\]]{0,40}\]'), ' ');

    // Abbreviations first (they contain periods that the later rules would
    // otherwise mangle).
    _replacements.forEach((pattern, replacement) {
      text = text.replaceAll(RegExp(pattern), replacement);
    });

    // Dotted initialisms: "U.S.A." -> "U S A", "p.m." -> "p m".
    text = text.replaceAllMapped(
      RegExp(r'\b(?:[A-Za-z]\.){2,}'),
      (m) => m[0]!.replaceAll('.', ' ').trim(),
    );

    // A single initial in front of a name: "Robert J. Green" -> "Robert J Green"
    // and a trailing initial at the end of a sentence.
    text = text.replaceAllMapped(RegExp(r'\b([A-Z])\.(?=\s+[A-Z])'), (m) => m[1]!);
    text = text.replaceAllMapped(RegExp(r'\b([A-Z])\.(?=\s*$)'), (m) => m[1]!);

    // Pauses and separators that engines read with the wrong intonation.
    text = text.replaceAll(RegExp(r'…|\.\.\.'), ', ');
    text = text.replaceAll(RegExp(r'\s*[—–]\s*'), ', ');
    text = text.replaceAll('·', ', ');
    text = text.replaceAll(RegExp(r'\s*&\s*'), ' and ');
    text = text.replaceAll('%', ' percent');

    // Links are not readable as-is.
    text = text.replaceAll(RegExp(r'https?://\S+'), 'link');
    text = text.replaceAll(RegExp(r'\bwww\.\S+'), 'link');

    // Keep single spaces and a sane pause budget.
    text = text.replaceAll(RegExp(r'\u00a0'), ' ');
    text = text.replaceAllMapped(RegExp(r'\s+([,.;:!?])'), (m) => m[1]!);
    text = text.replaceAll(RegExp(r'[ \t]+'), ' ');
    return text.trim();
  }
}
