/// How every AI prompt in the app asks for formulas to be written.
///
/// The quiz and flashcard screens render plain [Text], not TeX. A reply that
/// writes `$\frac{P}{\sin(180/N)}$` shows the student the markup itself, so
/// formulas are requested in Unicode, which reads correctly with no renderer.
const String kFormulaStyleRule = '''
FORMULAS AND MATH
Write formulas and math in plain text with Unicode symbols, never LaTeX, never \$...\$ or \\frac.
Use: × ÷ · ± √ π θ ω α β γ δ Δ σ τ μ ρ η Σ ≈ ≠ ≤ ≥ ° ² ³ ⁻¹ and subscripts as plain letters (V1, D_p).
Examples: "D = P / sin(180°/N)", "σ = P·D / (2t)", "hp = T·n / 63 025", "A = π·d²/4".
Always give units with values. Fractions of an inch may be written 1/2 in or 0.5 in.''';

/// How a calculation's explanation is laid out, shared by the quiz prompts.
///
/// "Given / Formula / Solution / Result" in four lines showed the arithmetic
/// but taught nothing: a student who got it wrong still did not know why the
/// formula applies or which slip produced their option. The labels are also
/// what [QuizExplanationText] picks out and sets in bold, so they must stay
/// exactly as written here.
const String kWorkedSolutionFormat = '''
WORKED SOLUTION (the explanation of every calculation)
Teach the method, not only the arithmetic. Write these labelled lines, each on its own line, in this order:
Concept: 1–2 plain sentences on what is being found and WHY the formula works — the principle behind it.
Given: every given value as symbol = value unit (meaning), comma-separated.
Find: the unknown, with its symbol and unit.
Formula: the formula used. If a value must be converted first (rpm to rad/s, in to ft, hp to W, °C to K), add a "Convert:" line after it.
Step 1:, Step 2:, … one operation per step, showing the substitution AND the intermediate result. Keep 4–5 significant figures until the end.
Answer: the final value with its unit, rounded the same way as the options.
Check: one quick sanity check — units, order of magnitude, or a rough approximation.
Common mistake: for multiple choice only, which wrong option a typical slip produces and what that slip is. Leave the line out if no option matches a real slip; never invent one.
Last line: "See page N."
Never write "the answer is".
Example:
Concept: Each turn of the sprocket pulls N pitches of chain past it, so the chain travels P·N inches per revolution; multiplying by the speed gives inches per minute, and ÷12 converts that to feet per minute.
Given: P = 0.75 in (chain pitch), N = 20 (teeth), n = 400 rpm (sprocket speed)
Find: V, the chain speed in fpm
Formula: V = P·N·n / 12
Step 1: P·N = 0.75 × 20 = 15 in per revolution
Step 2: 15 × 400 = 6000 in/min
Step 3: V = 6000 / 12 = 500 fpm
Answer: V = 500 fpm
Check: 15 in is 1.25 ft per revolution, and 1.25 × 400 = 500 fpm.
Common mistake: 6000 fpm skips the inch-to-foot conversion (÷12).
See page 3.''';
