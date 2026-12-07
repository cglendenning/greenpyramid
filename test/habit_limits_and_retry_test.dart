import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:life_ops/services/setup_service.dart';

void main() {
  group('D-068: adding a habit explains the limit before any typing', () {
    test('a category at two habits is blocked, naming the category', () {
      final reason = SetupService.habitAddBlockedReason(
          'Boundaries', {'Boundaries': ['A', 'B'], 'Freedom': ['C']});
      expect(reason, contains('Boundaries already has two habits'));
      expect(reason, contains('Remove one'));
    });

    test('a pyramid at ten habits is blocked, whichever category', () {
      final habits = {
        for (var i = 0; i < 5; i++) 'Category $i': ['a$i', 'b$i'],
        'Alignment': <String>[],
      };
      final reason = SetupService.habitAddBlockedReason('Alignment', habits);
      expect(reason, contains('already has ten habits'));
    });

    test('below both limits, adding is allowed', () {
      expect(
          SetupService.habitAddBlockedReason(
              'Alignment', {'Alignment': ['Breathe'], 'Freedom': ['C']}),
          isNull);
    });

    test('the limits match R-HABITS', () {
      expect(SetupService.maxHabitsPerCategory, 2);
      expect(SetupService.maxTotalHabits, 10);
    });
  });

  group('D-148: setup errors are clear and Retry is safe', () {
    final source = File('lib/screens/setup_screen.dart').readAsStringSync();

    String method(String signature, String next) {
      final start = source.indexOf(signature);
      expect(start, greaterThan(-1), reason: '$signature not found');
      return source.substring(start, source.indexOf(next, start));
    }

    test('Add checks the limit before opening the input dialog', () {
      final body = method('void _addHabit(', 'final controller');
      expect(body, contains('SetupService.habitAddBlockedReason('));
      expect(body, contains("_showNotice('Remove a habit first'"));
    });

    test('limit and validation messages are dismissible notices, not the '
        'persistent error line', () {
      expect(source, isNot(contains('_error = invalid')));
      expect(
          method('Future<void> _onBuildMyPyramidTapped()', '\n  }'),
          contains("_showNotice('Check your habits'"));
      expect(method('Future<void> _confirmCategories()', 'setState(() => _busy = true)'),
          contains("_showNotice('Check your categories'"));
    });

    test('changing habits clears a stale error', () {
      expect(RegExp(r'_error = null;\s*_habitsByCategory').allMatches(source).length,
          greaterThanOrEqualTo(3));
    });

    test('Retry names what it repeats and says nothing is lost', () {
      expect(source, contains('child: Text(_retryLabel)'));
      expect(source, contains('Retry repeats only the step that failed.'));
      final labels = method('String get _retryLabel', '\n  }\n');
      for (final label in [
        'Retry writing the statement',
        'Retry proposing categories',
        'Retry the reply',
        'Retry missing habits',
        'Retry building my pyramid',
      ]) {
        expect(labels, contains(label));
      }
    });

    test(
        'D-148: every missing category is proposed in one call, with caps '
        'reserved up front so they cannot sum past the total', () {
      final start = source.indexOf('Future<void> _loadAllHabits()');
      final body = source.substring(start, source.indexOf('\n  }', start));
      expect(RegExp(r'_proposeHabitsPaced\(').allMatches(body).length, 1);
      expect(body, contains('requests.add(HabitProposalRequest('));
      expect(body, contains('totalCommitted += maxAllowed;'));
      expect(body.indexOf('requests.add('),
          lessThan(body.indexOf('_proposeHabitsPaced(')));
    });

    test('with every category filled, habits Retry re-runs the build', () {
      final start = source.indexOf('Future<void> _retryCurrentPhase()');
      final body = source.substring(start, source.indexOf('bool get _habitsMissing', start));
      expect(body, contains('if (_habitsMissing)'));
      expect(body, contains('await _onBuildMyPyramidTapped();'));
    });
  });
}
