/// Picks the labels out of a worked solution so the screen can set them bold.
///
/// Pure Dart, apart from the widget that uses it, so it can be tested without
/// pulling in the PDF engine.
library;

final _solutionLabel = RegExp(
  r'^(Concept|Given|Find|Formula|Convert|Step \d+|Solution|Result|Answer|'
  r'Check|Common mistake|Closest option):',
  multiLine: true,
);

/// Splits explanation text so the labels of a worked solution can be styled.
///
/// Only a label at the start of a line counts: "the result: 5 in" inside a
/// sentence stays plain. The labels are the ones kWorkedSolutionFormat asks
/// the model for, plus the older Solution/Result pair still in saved quizzes.
List<({String text, bool isLabel})> splitSolutionLabels(String text) {
  final out = <({String text, bool isLabel})>[];
  var at = 0;
  for (final m in _solutionLabel.allMatches(text)) {
    if (m.start > at)
      out.add((text: text.substring(at, m.start), isLabel: false));
    out.add((text: m.group(0)!, isLabel: true));
    at = m.end;
  }
  if (at < text.length) out.add((text: text.substring(at), isLabel: false));
  return out;
}
