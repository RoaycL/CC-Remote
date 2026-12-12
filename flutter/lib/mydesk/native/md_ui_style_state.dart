import 'dart:convert';

import 'package:flutter/foundation.dart';

typedef _Choice = ({String id, int action, String label, String switchLabel});

class MdUiStyleState extends ChangeNotifier {
  MdUiStyleState({
    required this.translate,
    required String Function() read,
    required Future<String> Function(String) save,
  }) : _read = read,
       _save = save;
  final String Function(String) translate;
  final String Function() _read;
  final Future<String> Function(String) _save;

  List<_Choice> _choices = const [];
  String? _selected;
  bool _saving = false;
  String? get selected => _selected;
  Iterable<(String, String)> get options =>
      _choices.map((s) => (s.id, translate(s.label)));

  // Hosts without SwiftUI or a matching engine keep their existing layout.
  void load() {
    if (_choices.isNotEmpty) return;
    try {
      final data = jsonDecode(_read());
      if (data['option'] != 'md-ui-style') return;
      final choices = <_Choice>[
        for (final item in data['choices'])
          (
            id: item['id'] as String,
            action: item['action'] as int,
            label: item['label'] as String,
            switchLabel: item['switchLabel'] as String,
          ),
      ];
      final selected = data['selected'] as String;
      if (choices.length < 2 ||
          !choices.any((s) => s.id == selected) ||
          choices.any((s) => s.action < 100 || s.id.isEmpty) ||
          choices.map((s) => s.action).toSet().length != choices.length ||
          choices.map((s) => s.id).toSet().length != choices.length) {
        return;
      }
      _choices = choices;
      _selected = selected;
    } catch (_) {
      debugPrint('UI style catalog unavailable');
    }
  }

  List<Map<String, Object>> get menu => [
    for (final s in _choices)
      if (s.id != selected)
        {
          't': 'item',
          'id': s.action,
          'label': translate(s.switchLabel),
          'symbol': 'rectangle.3.group',
        },
  ];

  String? target(int action) {
    for (final s in _choices) {
      if (s.action == action && s.id != selected) return s.id;
    }
    return null;
  }

  Future<void> select(String id) async {
    if (_saving || id == selected || !_choices.any((s) => s.id == id)) return;
    _saving = true;
    try {
      if (await _save(id) != id) {
        throw StateError('UI style was not saved');
      }
      _selected = id;
      notifyListeners();
    } finally {
      _saving = false;
    }
  }
}
