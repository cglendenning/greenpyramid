import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import {
  buildDerivePyramidHabitsPrompt,
  normalizePyramidHabits,
  pyramidHabitsTool,
} from './setup_derivation.js';

const categories = [
  { name: 'Health', essence: 'My body carries me.', maxAllowed: 2 },
  { name: 'Music', maxAllowed: 1 },
];

test('D-148: one tool call covers exactly the requested categories, one or two habits each', () => {
  const tool = pyramidHabitsTool(categories);
  const list = tool.input_schema.properties.categories;
  assert.equal(list.minItems, 2);
  assert.equal(list.maxItems, 2);
  assert.deepEqual(list.items.properties.name.enum, ['Health', 'Music']);
  assert.equal(list.items.properties.habits.minItems, 1);
  assert.equal(list.items.properties.habits.maxItems, 2);
  assert.equal(list.items.properties.habits.items.maxLength, 40);
});

test('D-148: the prompt carries each category\'s cap and stated reason, and the shared quality rules', () => {
  const { system, user } = buildDerivePyramidHabitsPrompt({ categories });
  assert.match(user, /'Health' \(at most 2\): their own words for why it matters: "My body carries me\."/);
  assert.match(user, /'Music' \(at most 1\): no stated reason yet/);
  assert.match(system, /hard limit of 40 characters/);
  assert.match(system, /Never a range/);
  assert.match(system, /across all categories/);
  assert.match(system, /Call propose_pyramid_habits once/);
});

test('D-068: each category is trimmed to its own cap', () => {
  const result = normalizePyramidHabits(
    { categories: [
      { name: 'Health', habits: ['Walk 20 minutes', ' Stretch ', 'Drink water'] },
      { name: 'Music', habits: ['Play guitar', 'Sing'] },
    ] },
    categories,
  );
  assert.deepEqual(result, { Health: ['Walk 20 minutes', 'Stretch'], Music: ['Play guitar'] });
});

test('D-148: a category the model skipped invalidates the answer', () => {
  assert.throws(
    () => normalizePyramidHabits({ categories: [{ name: 'Health', habits: ['Walk'] }] }, categories),
    /missing_habits:Music/,
  );
});

test('D-148: /deriveHabits keeps the single-category form for older app builds', () => {
  const source = readFileSync(new URL('../index.js', import.meta.url), 'utf8');
  const start = source.indexOf("app.post('/deriveHabits'");
  const route = source.slice(start, source.indexOf('app.post(', start + 1));
  assert.match(route, /if \(Array\.isArray\(categories\)\)/);
  assert.match(route, /habitsByCategory: normalizePyramidHabits/);
  assert.match(route, /res\.json\(\{ habits: toolUse\.input\.habits \}\)/);
});
