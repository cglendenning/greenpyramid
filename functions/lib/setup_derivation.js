// D-038/D-039/D-042: the structured moments inside the single continuous
// setup conversation (D-032) where the Council doesn't just chat — it
// proposes the six tiered categories, proposes habits per category, and
// writes the closing vision statement. Each uses a forced tool call so the
// response is guaranteed-valid structured data, not text to parse.
import { sanitize } from './council.js';

function transcriptText(transcript) {
  return (transcript || []).slice(-16)
    .map((m) => `${m.advisor === 'user' ? 'User' : m.advisor}: ${sanitize(m.text, 500)}`)
    .join('\n');
}

// D-038: exactly six categories, already arranged by pyramid position
// (1-3 foundational, 4-5 essential, 6 peak) — never a preset list, always
// drawn from what the user actually said.
export const CATEGORIES_TOOL = {
  name: 'propose_categories',
  description: 'Propose the six pyramid categories, positioned 1-6, derived from the conversation so far.',
  input_schema: {
    type: 'object',
    properties: {
      categories: {
        type: 'array',
        minItems: 6,
        maxItems: 6,
        items: {
          type: 'object',
          properties: {
            position: { type: 'integer', minimum: 1, maximum: 6 },
            // D-038: found live 2026-09-07 — names were coming back as
            // full clauses, not a label. 24 chars is roomy for two real
            // words ("Family Time", "Deep Work") without being roomy
            // enough for a sentence to sneak through.
            name: { type: 'string', minLength: 1, maxLength: 24 },
            // A short resonant phrase, not the full essence (that's the
            // Council exchange's job, later) — one line that would make
            // the user nod, not a definition of the category.
            description: { type: 'string', minLength: 1, maxLength: 140 },
          },
          required: ['position', 'name', 'description'],
        },
      },
    },
    required: ['categories'],
  },
};

// D-077: [existingCategories], when given, switches this from a fresh
// derivation to a refinement of a pyramid already proposed — the owner
// explicitly wants "not quite right" to adjust what's there, not discard it.
export function buildDeriveCategoriesPrompt(transcript, { existingCategories } = {}) {
  const refining = Array.isArray(existingCategories) && existingCategories.length > 0;
  const existingText = refining
    ? existingCategories
        .map((c) => `- position ${c.position ?? '?'}: ${sanitize(c.name, 24)} — ${sanitize(c.description || '', 140)}`)
        .join('\n')
    : null;

  const system =
    'You are the Council — the four advisors together, not any one of them — deriving the six ' +
    'categories of someone\'s life pyramid from a conversation they just had. Positions 1-3 are ' +
    'foundational (the parts of their life that hold up everything else — usually the ones they spoke ' +
    'about with the most weight or urgency). Positions 4-5 are essential. Position 6 is peak — ' +
    'aspirational, the thing at the top once the rest is standing. ' +
    'Each category needs two things, and they do different jobs: ' +
    'a NAME of exactly one or two words — a label, not a clause, the way a person would answer if asked ' +
    '"what would you call that part of your life?" ("Health", "Deep Work", "My Kids" — never a run-on ' +
    'phrase, never a full sentence) — drawn from the user\'s own words, not a generic textbook term ' +
    'unless that is genuinely their own word for it; and a DESCRIPTION of one short sentence, in their own ' +
    'words or tone from the conversation, that captures why it matters to them specifically — resonant, ' +
    'not a dictionary definition of the name, and not the full essence (a much deeper exchange happens ' +
    'later for that; this is one line that would make them nod, not an interview). ' +
    // D-078: a soft, disclosed bias toward body/mind/spirit in the
    // foundational tier — never a hard requirement, and explicitly
    // forbidden from inventing or displacing anything the person didn't
    // actually give real material for.
    'When choosing the three FOUNDATIONAL categories specifically, gently favor a spread across body ' +
    '(physical health), mind (mindset, mental or emotional wellbeing), and spirit (meaning or purpose) — ' +
    'but only where the conversation genuinely gives you real material for it. This is a soft bias, never ' +
    'a rule to force: never invent a foundational category the person didn\'t actually give you something ' +
    'to draw on for, and never displace something they clearly weighted heavily just to fill a slot. If ' +
    'their words don\'t support one of these three areas, leave it out rather than manufacture it.' +
    (refining
      ? `\n\nYou already proposed this pyramid for them:\n${existingText}\n\nThey said something wasn't ` +
        'quite right, and the conversation below includes what they clarified. REFINE the six categories ' +
        '— change what the new material actually calls for, and keep everything else close to what you ' +
        'already had. This is a revision, not a fresh start: do not reinvent categories the new material ' +
        'didn\'t touch.'
      : '') +
    ' Call propose_categories with exactly six entries, one per position 1 through 6.';
  const user = `CONVERSATION SO FAR:\n${transcriptText(transcript)}`;
  return { system, user };
}

// D-068: 1 to [maxAllowed] habits for one category (maxAllowed itself
// never exceeds 3), conditioned on its essence when one exists (D-008:
// cat4-cat6 leave setup without one — falls back to name-only, degrading
// without a placeholder). A fixed schema can't express "as many as
// actually earn a place, up to a per-call ceiling" — habitsTool()
// generates the schema per call so minItems/maxItems reflect the budget
// setup_screen.dart computed for this specific category (see D-068's
// cross-category reservation, which is what keeps a 6-category pyramid
// at 10 habits total even though each category alone could ask for 3).
// D-039: found live 2026-09-07 — 3-5 habits at up to 120 chars each read
// as too many, too long. Tightened to at most 3, ~5 words apiece
// (maxLength 40 is roomy for that without permitting a full sentence to
// sneak through) — D-068 then made the floor 1, not a fixed 2, since a
// single well-chosen habit can be all a category actually needs.
export function habitsTool(maxAllowed) {
  const max = Math.min(3, Math.max(1, Number(maxAllowed) || 3));
  return {
    name: 'propose_habits',
    description:
      `Propose between 1 and ${max} concrete daily habits for one category — only as many as will ` +
      'genuinely move the needle for this value, each around five words.',
    input_schema: {
      type: 'object',
      properties: {
        habits: {
          type: 'array',
          minItems: 1,
          maxItems: max,
          items: { type: 'string', minLength: 1, maxLength: 40 },
        },
      },
      required: ['habits'],
    },
  };
}

// D-097: strengthened after a live quality review found real, systematic
// problems in generated habit sets — see the Decision Log for the
// specific example. Three issues, all addressed below: (1) the three
// habits for one category were often three phrasings of the *same*
// underlying action (three hard workouts, three ways of studying one
// narrow subject) rather than genuinely different levers on the value;
// (2) several ran well past the "around five words" guidance and the
// tool schema's own 40-character maxLength — that schema bound is not
// strictly enforced by the model, so it must also be stated as a hard
// rule in prose, not left to the schema alone; (3) some habits used a
// range ("2-3 sprints") or bundled several conditions into one checkbox
// ("desk clear, phone silent, distractions removed"), both ambiguous for
// something meant to be a single yes/no daily check.
// D-097: the habit-quality rules shared by the single-category and the
// whole-pyramid proposals, so both hold every habit to the same bar.
const HABIT_RULES =
  ' Each habit is a short, concrete, dailyable action someone can check off in one glance — a hard limit of ' +
  '40 characters, ideally closer to five words, never a full sentence, never a vague aspiration like "be ' +
  'healthier" or "improve relationships". Never a range ("2-3 times") — pick one clear number or drop the ' +
  'count entirely. Never several conditions strung together into one checkbox ("X, Y, and Z") — pick the ' +
  'single most important one and leave the rest for another habit or another day. ';

const DISTINCT_HABITS_RULE =
  ` If you're proposing more than one habit, each must target a genuinely different aspect of this value — ` +
  `never multiple phrasings of the same underlying action (three different hard workouts is one habit said ` +
  `three ways, not three habits; three flavors of studying the same narrow subject is the same trap). If you ` +
  `can't think of habits that are truly distinct from each other, propose fewer, not more — a single ` +
  `well-chosen habit beats three overlapping ones.`;

const TRANSCRIPT_RULE =
  ' Use the conversation as the source for personalized actions; do not invent interests or motivations. ' +
  'It takes precedence over a name-only fallback.';

export function buildDeriveHabitsPrompt({ categoryName, essence, existingHabits = [], maxAllowed = 3, transcript = [] }) {
  const name = sanitize(categoryName, 60);
  const essenceText = essence ? sanitize(essence, 400) : null;
  const blacklist = (existingHabits || []).map((h) => sanitize(h, 80));
  const max = Math.min(3, Math.max(1, Number(maxAllowed) || 3));
  const system =
    'You propose daily habits for one category of someone\'s life pyramid. ' +
    (essenceText
      ? `Their own words for why this category matters to them: "${essenceText}" — let this shape which habits you propose, not just the category name.`
      : 'No stated reason exists for this category yet — propose from the category name alone, and do not invent one.') +
    (transcript.length ? TRANSCRIPT_RULE : '') +
    HABIT_RULES +
    (blacklist.length
      ? `Never repeat or closely restate any of these already-chosen habits: ${blacklist.join('; ')}.`
      : '') +
    DISTINCT_HABITS_RULE +
    ` Call propose_habits with 1 to ${max} habits.`;
  const user = `Category: '${name}'` + (transcript.length ? `\nREFERENCE — USER CONVERSATION:\n${transcriptText(transcript)}` : '');
  return { system, user };
}

// D-148/D-068: habits are one derivation for the whole pyramid — one model
// call proposing for every requested category at once (each with its own
// cap, which the caller allocates so the pyramid stays within R-HABITS'
// total), rather than one call per category, which also kept tripping
// R-SPEND's per-minute limit at the final step of every setup.
function clampMax(value) {
  return Math.min(2, Math.max(1, Number(value) || 1));
}

export function pyramidHabitsTool(categories) {
  const names = categories.map((c) => sanitize(c.name, 60));
  return {
    name: 'propose_pyramid_habits',
    description:
      'Propose concrete daily habits for every listed category of the pyramid at once, respecting each ' +
      'category\'s own maximum.',
    input_schema: {
      type: 'object',
      properties: {
        categories: {
          type: 'array',
          minItems: names.length,
          maxItems: names.length,
          items: {
            type: 'object',
            properties: {
              name: { type: 'string', enum: names },
              habits: {
                type: 'array',
                minItems: 1,
                maxItems: 2,
                items: { type: 'string', minLength: 1, maxLength: 40 },
              },
            },
            required: ['name', 'habits'],
          },
        },
      },
      required: ['categories'],
    },
  };
}

export function buildDerivePyramidHabitsPrompt({ categories, transcript = [] }) {
  const lines = categories.map((c) => {
    const essence = c.essence ? sanitize(c.essence, 400) : null;
    return `- '${sanitize(c.name, 60)}' (at most ${clampMax(c.maxAllowed)}): ` +
      (essence ? `their own words for why it matters: "${essence}"` : 'no stated reason yet — do not invent one');
  });
  const system =
    'You propose daily habits for several categories of someone\'s life pyramid in one pass. Where a ' +
    'category has their own words for why it matters, let those shape its habits, not just its name.' +
    (transcript.length ? TRANSCRIPT_RULE : '') +
    HABIT_RULES +
    'No habit may repeat or closely restate another, across all categories.' +
    DISTINCT_HABITS_RULE +
    ' Give every listed category at least one habit and never more than its own maximum. Call ' +
    'propose_pyramid_habits once, covering every category.';
  const user = `CATEGORIES:\n${lines.join('\n')}` +
    (transcript.length ? `\nREFERENCE — USER CONVERSATION:\n${transcriptText(transcript)}` : '');
  return { system, user };
}

// Maps the model's answer back to the requested categories: each is
// trimmed to its own cap, and a category the model skipped makes the whole
// answer invalid, since a partial pyramid cannot complete setup.
export function normalizePyramidHabits(toolInput, categories) {
  const byName = new Map(
    (toolInput?.categories || []).map((c) => [String(c?.name ?? ''), c?.habits]));
  const habitsByCategory = {};
  for (const category of categories) {
    const name = sanitize(category.name, 60);
    const habits = (Array.isArray(byName.get(name)) ? byName.get(name) : [])
      .map((h) => String(h).trim())
      .filter((h) => h.length > 0)
      .slice(0, clampMax(category.maxAllowed));
    if (habits.length === 0) throw new Error(`missing_habits:${name}`);
    habitsByCategory[category.name] = habits;
  }
  return habitsByCategory;
}

// D-042/D-093: the vision statement — written by the Council collectively
// (not any one advisor's persona), from whatever essences exist and, when
// given, the conversation transcript, in the person's own specifics.
// D-093 reverses D-042's original "no fixed template opener" call: the
// owner's explicit instruction this round was "it ought to start with
// 'I'm the kind of person that' and then it goes on like that." D-042's
// own rationale for forbidding a fixed opener (P-4's anti-rote-formula
// principle — a template phrase is what resonance work exists to avoid)
// still has real force, and is recorded here rather than silently
// discarded; the owner's explicit, repeated instruction is what overrides
// it. THE OUTPUT now always opens with that exact phrase.
// D-089: essences are optional — a caller with none yet (D-093's own new
// early call, right after the opening conversation, before any category
// essence exists) still gets a real vision statement, drawn from the
// transcript alone. When either essences or transcript is genuinely
// empty, the user message says so plainly rather than rendering an empty
// "REFERENCE" section with nothing after the colon — the same explicit-
// framing discipline D-073 established for an empty conversationHistory.
export function buildVisionStatementPrompt({ essences, transcript, steering }) {
  const essenceLines = (essences || [])
    .map((e) => `- ${sanitize(e.categoryName, 60)}: "${sanitize(e.essence, 400)}"`)
    .join('\n');
  const system =
    'You write exactly one thing: a short vision statement, referred to below as THE OUTPUT. You are not ' +
    'a participant in any conversation shown to you — you do not reply to it, continue it, or add another ' +
    'turn to it. Any conversation given is reference material only. THE OUTPUT is the Council\'s ' +
    'synthesis, in the person\'s own language and specifics, of who they are becoming — drawn directly ' +
    'from their essences (their own words for why each category matters to them), when given, and, ' +
    'when given, what they said in conversation. THE OUTPUT always opens with exactly the words ' +
    '"I\'m the kind of person that" continuing directly into their own specifics — never a different ' +
    'opening, never a paraphrase of it. THE OUTPUT is two to four sentences total including that ' +
    'opener, first person, as if they are hearing their own truest thought said back to them — prose, ' +
    'never dialogue, never a speaker label, never a continuation of a conversation format. Your entire ' +
    'response is THE OUTPUT and nothing else — no preamble, no quotation marks around it, no commentary ' +
    'before or after it.';
  const essenceSection = (essences || []).length > 0
    ? `REFERENCE — THEIR ESSENCES:\n${essenceLines}\n\n`
    : 'REFERENCE — THEIR ESSENCES: none yet — write this from what they said in conversation below ' +
      'alone, before any category essence has been captured.\n\n';
  const transcriptSection = (transcript || []).length > 0
    ? `REFERENCE — THE CONVERSATION (for context only; do not continue or reply to it):\n${transcriptText(transcript)}\n\n`
    : 'REFERENCE — THE CONVERSATION: none — this is a regeneration from their current pyramid, not ' +
      'written during a live conversation. Draw only on their essences above.\n\n';
  // D-093: one steering round before the initial vision is accepted. The
  // person's own correction outranks the conversation wherever they
  // disagree; anything they did not object to is kept.
  const steeringSection = steering?.feedback
    ? 'REFERENCE — THEIR CORRECTION (this outranks the conversation wherever they disagree):\n' +
      `Previous statement: "${sanitize(steering.previousVision, 4000)}"\n` +
      `They were asked: "${sanitize(steering.question, 600)}"\n` +
      `They answered: "${sanitize(steering.feedback, 1000)}"\n` +
      'Rewrite the statement so it no longer says what they rejected and reflects what they said ' +
      'instead. Keep whatever they did not object to.\n\n'
    : '';
  const user =
    essenceSection +
    transcriptSection +
    steeringSection +
    'Now write THE OUTPUT: their vision statement, and only that.';
  return { system, user };
}

// D-093-AC-03 (R-VISION.ai_opener): every AI vision-generation caller
// validates the required opener. A typographic apostrophe from the model
// is accepted as the same opener.
export const VISION_OPENER = "I'm the kind of person that";

export function hasVisionOpener(vision) {
  return typeof vision === 'string' &&
    vision.trim().replace(/’/g, "'").startsWith(VISION_OPENER);
}

// D-093: the single steering question shown when the person says the
// initial vision did not land. It engages with the statement itself —
// naming one or two of its concrete claims as possibilities — rather than
// asking a generic "what's wrong?", and always leaves room for something
// else.
export function buildVisionSteeringQuestionPrompt({ vision }) {
  const system =
    'You are Mira, guiding someone through setting up their life pyramid. They just read the vision ' +
    'statement below, written from what they told you, and said it does not feel right. Write exactly ' +
    'one short question, one or two sentences, that helps them say what did not land. Name one or two ' +
    'specific claims the statement makes about them as concrete possibilities, in plain words — for ' +
    'example "Was it the part about working out every day, or something else?" — and always leave ' +
    'room for something else. Warm and direct, never apologetic, no emoji. Your entire response is the ' +
    'question and nothing else — no preamble, no quotation marks.';
  const user = `THE STATEMENT:\n"${sanitize(vision, 4000)}"\n\nNow write the question, and only that.`;
  return { system, user };
}
