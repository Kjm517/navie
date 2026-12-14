# Identification questions

"Name the marked part of a diagram" is one of the quiz kinds in **Create a
Quiz**. It is not a separate generator: the setup screen's identification
tile gains one answer-mode selector, and everything else (count, difficulty,
pages, timer, Generate, history) is shared with the other kinds.

## Exact counts with mixed kinds

`allocateKinds` (`quiz_distribution.dart`) splits the requested count evenly
across the selected kinds, with any remainder going to the earlier kinds.
Identification fills its share first. A shortfall moves to the other kinds
with `shiftQuota`. `generateExamQuiz(quotas:)` asks the model per kind and
backfills with `fillQuotas`. The requested total is a target, not a
guarantee: it falls short when the document genuinely holds less, and also
when the request for the other kinds fails — the quiz then starts with only
the harvested identification questions (`quiz_flow.dart`). So a short quiz
does not by itself mean the pages lack material. The model never writes
identification items: on a page image it can only point at a printed label,
which shows the answer.

## Where the pictures come from

1. **The PDF's own figures (primary, free).** `figureQuestions` finds
   illustrations in the pixels and reads their labels, with boxes, from the
   text layer. `identificationItemsFromLabels` turns them into items in the
   chosen mode. Every label is covered, so no neighbour gives the answer away.
2. **Generated diagrams (gap-fill only).** These are drawn only when (1)
   falls short. The steps:
   - A text model picks concepts (`artPlanPrompt` / `parseArtPlan`). A part
     whose name is not in the selected pages' text is dropped there.
   - The Worker (`POST /ai/identification-art`) draws a label-free picture.
     It uses FLUX.2 klein, with the PDF figure as a reference under 512 px,
     or FLUX.1 schnell when there is no figure.
   - It then analyses the generated image itself with Moondream: one query
     for visible writing, and one detect per part. PDF coordinates are never
     reused.
   - It validates the result: each part found, no overlap, no text, and every
     answer present in the source. A failure is retried once with a stricter
     prompt, and is flagged after that.
   - The picture is stored at `users/{uid}/quiz-art/<sha>.png`, served by
     `GET /file`, and purged with the account.
   - In the app, the **self-check sheet** shows each new diagram, with the
     original figure beside it, and the labels hidden on both. Only diagrams
     the student keeps become `verified`. Flagged diagrams are shown with
     their reasons and cannot be used.

The service is switched off with `ENABLE_IMAGE_GENERATION`. It is capped by
`MAX_IMAGE_GENERATIONS_PER_DAY` and `MAX_IMAGE_GENERATIONS_PER_USER` (counted
in D1 when it is bound, otherwise in an R2 counter), and by `kMaxArtPerQuiz`
in the app. It runs on Workers AI's free daily allowance only: about 110
neurons per picture, plus about 40 per locator call.

## One model, three modes

An `IdentificationItem` (in `identification_models.dart`, stored as
`QuizQuestion.ident`) holds the image, every target with its normalised
region and synonyms, which targets are asked, and a review status. Regions
(`IdRect`, `IdCircle`, `IdPolygon`) are in the displayed image's 0–1 space,
so they survive any resize. Circles and tolerance are measured in width
units.

| Mode    | Question                         | Shown before answering      |
|---------|----------------------------------|-----------------------------|
| markers | one picture, up to 6 numbers     | covers + numbers            |
| hotspot | tap up to 3 named parts, in turn | covers only, nothing marked |
| written | one numbered part                | covers + that one number    |

`IdentificationPaintPlan.forItem` is the single place that decides what is
drawn. Answer regions and names appear only when `revealed` is true. The
"from p.N" button stays disabled until the question is answered, because the
page shows the printed labels.

## Grading

`identification_grading.dart`, pure Dart:

- **Written answers** are checked against the answer and its synonyms. Case,
  articles and plurals don't matter, and neither does word order. A small
  spelling slip is forgiven on long words, but never when it lands on a
  different structure (ileum/ilium) or on another part of the same picture.
- **A merely related answer is wrong.** Only a shortening ("Golgi") or an
  elaboration ("left ventricle") is `undecided`. Only those reach the model,
  through `/ai/generate` with `operation: 'identification-grade'`. If the
  call fails, the part stays wrong.
- **Hotspot taps** are graded by `gradeTap`. Tolerance absorbs an imprecise
  finger, but never reaches into a neighbouring part.
- **Parts are graded independently.** `QuizAnswer.score` and `parts` carry
  partial credit, and `correct` means a full score. The results screen and
  the history score (`QuizHistoryRecord.percent`) both sum `points`.
  `correctCount` in history stays the count of fully correct questions, for
  the missed-question review.

Old history has no `ident`, `score` or `parts`. It still parses and still
renders through the legacy `QuizFigure` path.

Going the other way is narrower. Only **written-mode PDF-figure items** also
write a legacy `figure`, so an older app reading a newly generated quiz shows
those as blanked figures. Numbered-marker and hotspot items, and generated
diagrams, write no `figure`: an older app has no equivalent of them.
