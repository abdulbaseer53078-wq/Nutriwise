import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'api.dart';
import 'diary.dart';
import 'nutrition.dart';

class DiaryScreen extends StatefulWidget {
  const DiaryScreen({
    super.key,
    required this.diary,
    required this.client,
    this.now = DateTime.now,
  });

  final Diary diary;
  final http.Client client;

  /// The device's local time; replaced in tests.
  final DateTime Function() now;

  @override
  State<DiaryScreen> createState() => _DiaryScreenState();
}

class _DiaryScreenState extends State<DiaryScreen> with WidgetsBindingObserver {
  /// Fires once at the next midnight. None runs while the app is hidden.
  Timer? _midnight;

  /// The date of the entries last built.
  DateTime? _shown;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _schedule(widget.now());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _midnight?.cancel();
    super.dispose();
  }

  // Flutter reports no change of the device's clock or time zone. One made in
  // the settings is picked up here, on return; one made while the app stays in
  // front is only seen at the next rebuild or when the timer fires.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _refresh();
      case AppLifecycleState.hidden || AppLifecycleState.paused:
        _midnight?.cancel();
      case AppLifecycleState.inactive || AppLifecycleState.detached:
        break;
    }
  }

  static DateTime _date(DateTime time) =>
      DateTime(time.year, time.month, time.day);

  /// Rebuilds, and so reads the diary, only if the date is not the one shown.
  void _refresh() {
    final now = widget.now();
    if (_date(now) != _shown) setState(() {});
    _schedule(now);
  }

  void _schedule(DateTime now) {
    _midnight?.cancel();
    // By calendar, not 24 hours: a day with a clock change is longer or shorter.
    final next = DateTime(now.year, now.month, now.day + 1);
    _midnight = Timer(next.difference(now), _refresh);
  }

  Future<void> _search() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            SearchScreen(diary: widget.diary, client: widget.client),
      ),
    );
    if (mounted) setState(() {});
  }

  Future<void> _quickEntry() async {
    await showDialog<void>(
      context: context,
      builder: (_) => QuickEntryDialog(diary: widget.diary),
    );
    if (mounted) setState(() {});
  }

  Future<void> _edit(Entry entry) async {
    await showDialog<void>(
      context: context,
      builder: (_) => EditEntryDialog(diary: widget.diary, entry: entry),
    );
    if (mounted) setState(() {});
  }

  Future<void> _delete(Entry entry) async {
    await _confirmAndDelete(
      context,
      widget.diary,
      entry.id,
      entry.problems.isEmpty
          ? 'Deleting it cannot be undone.'
          : 'It cannot be read in full. Deleting it cannot be undone.',
    );
    if (mounted) setState(() {});
  }

  Future<void> _showUndated() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => UndatedScreen(diary: widget.diary),
      ),
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final today = _shown = _date(widget.now());
    final entries = widget.diary.entries(today);
    final readable = [
      for (final e in entries)
        if (e.problems.isEmpty) e.nutrients!,
    ];
    final unreadable = entries.length - readable.length;
    final sums = totals(readable);
    final undated = widget.diary.undatedEntries().length;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Today'),
        actions: [
          IconButton(
            tooltip: 'Quick entry',
            icon: const Icon(Icons.edit),
            onPressed: _quickEntry,
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _search,
        icon: const Icon(Icons.search),
        label: const Text('Add food'),
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 88),
        children: [
          if (undated > 0)
            ListTile(
              leading: const Icon(Icons.warning_amber),
              title: Text(
                'Needs attention: $undated '
                '${undated == 1 ? 'entry' : 'entries'} with an unreadable date',
              ),
              onTap: _showUndated,
            ),
          if (entries.isEmpty)
            const ListTile(title: Text('Nothing logged today')),
          for (final entry in entries)
            ListTile(
              onTap: entry.problems.isEmpty ? () => _edit(entry) : null,
              title: Text(switch (entry.name) {
                null => 'Needs attention',
                '' => 'No name',
                final name => name,
              }),
              subtitle: Text(
                entry.problems.isNotEmpty
                    ? 'Needs attention: cannot read '
                          '${entry.problems.join(', ')}. Not in totals.'
                    : [
                        if (entry.grams != null) portion(entry.grams!),
                        if (entry.nutrients!['energy_kcal'] case final kcal?)
                          amount('energy_kcal', kcal),
                      ].join(' · '),
              ),
              trailing: IconButton(
                tooltip: 'Delete ${entry.name ?? 'unreadable entry'}',
                icon: const Icon(Icons.delete_outline),
                onPressed: () => _delete(entry),
              ),
            ),
          if (unreadable > 0)
            ListTile(
              dense: true,
              title: Text(
                'Entries needing attention, not in totals: $unreadable',
              ),
            ),
          if (sums.isNotEmpty) const Divider(),
          for (final e in sums.entries)
            ListTile(
              dense: true,
              title: Text(label(e.key)),
              subtitle: e.value.sum.isFinite && e.value.known == readable.length
                  ? null
                  : Text(
                      [
                        if (!e.value.sum.isFinite)
                          'Unavailable: numeric overflow',
                        if (e.value.known < readable.length)
                          'Incomplete: known for ${e.value.known} of '
                              '${readable.length} entries',
                      ].join('\n'),
                    ),
              trailing: Text(
                e.value.sum.isFinite
                    ? amount(e.key, e.value.sum)
                    : 'Unavailable',
              ),
            ),
        ],
      ),
    );
  }
}

class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key, required this.diary, required this.client});

  final Diary diary;
  final http.Client client;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  Future<List<Food>>? _results;

  void _submit(String query) {
    if (query.trim().length < 2) return;
    setState(() {
      _results = searchFoods(widget.client, query.trim());
    });
  }

  Future<void> _pick(Food food) async {
    final added = await showDialog<bool>(
      context: context,
      builder: (_) => PortionDialog(diary: widget.diary, food: food),
    );
    if (added == true && mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: TextField(
        autofocus: true,
        maxLength: 100,
        textInputAction: TextInputAction.search,
        decoration: const InputDecoration(
          hintText: 'Search foods',
          counterText: '',
        ),
        onSubmitted: _submit,
      ),
    ),
    body: _results == null
        ? const SizedBox()
        : FutureBuilder<List<Food>>(
            future: _results,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(
                  child: CircularProgressIndicator(semanticsLabel: 'Searching'),
                );
              }
              if (snapshot.hasError) {
                return const Center(
                  child: Text('Search failed. Check your connection.'),
                );
              }
              final foods = snapshot.data!;
              if (foods.isEmpty) {
                return const Center(child: Text('No foods found'));
              }
              return ListView(
                children: [
                  for (final food in foods)
                    ListTile(
                      title: Text(food.name),
                      subtitle: Text(switch (food.per100g['energy_kcal']) {
                        final kcal? =>
                          '${amount('energy_kcal', kcal)} per 100 g',
                        null => 'Calories unknown',
                      }),
                      onTap: () => _pick(food),
                    ),
                  const ListTile(
                    dense: true,
                    title: Text('Source: USDA FoodData Central'),
                  ),
                ],
              );
            },
          ),
  );
}

class PortionDialog extends StatefulWidget {
  const PortionDialog({super.key, required this.diary, required this.food});

  final Diary diary;
  final Food food;

  @override
  State<PortionDialog> createState() => _PortionDialogState();
}

class _PortionDialogState extends State<PortionDialog> {
  final _form = GlobalKey<FormState>();
  double _grams = 0;
  bool _failed = false;

  void _save() {
    if (!_form.currentState!.validate()) return;
    _form.currentState!.save();
    try {
      widget.diary.add(
        DateTime.now(),
        widget.food.name,
        _grams,
        scale(widget.food.per100g, _grams),
        origin: EntryOrigin.food,
      );
    } catch (_) {
      // Not logged: the error can hold diary contents.
      setState(() => _failed = true);
      return;
    }
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.food.name),
    scrollable: true,
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextFormField(
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
              labelText: 'Grams',
              errorMaxLines: 3,
            ),
            validator: (text) => parseAmount(text!, min: 0.1, max: 5000) == null
                ? amountError(text, 'Enter 0.1 to 5000')
                : null,
            onSaved: (text) => _grams = parseAmount(text!, max: 5000)!,
          ),
          if (_failed) const _SaveError('Could not save. Nothing was added.'),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _save, child: const Text('Add')),
    ],
  );
}

/// Logs a food by typing its numbers, without searching.
class QuickEntryDialog extends StatefulWidget {
  const QuickEntryDialog({super.key, required this.diary});

  final Diary diary;

  @override
  State<QuickEntryDialog> createState() => _QuickEntryDialogState();
}

class _QuickEntryDialogState extends State<QuickEntryDialog> {
  final _form = GlobalKey<FormState>();
  final Nutrients _nutrients = {};
  String _name = '';
  bool _failed = false;

  Widget _number(
    String key,
    String text,
    double max, {
    bool required = false,
  }) => TextFormField(
    keyboardType: const TextInputType.numberWithOptions(decimal: true),
    decoration: InputDecoration(labelText: text, errorMaxLines: 3),
    validator: (value) {
      if (value!.trim().isEmpty) return required ? 'Required' : null;
      return parseAmount(value, max: max) == null
          ? amountError(value, 'Enter 0 to ${max.round()}')
          : null;
    },
    onSaved: (value) {
      final number = parseAmount(value!, max: max);
      if (number != null) _nutrients[key] = number;
    },
  );

  void _save() {
    if (!_form.currentState!.validate()) return;
    _nutrients.clear();
    _form.currentState!.save();
    try {
      widget.diary.add(
        DateTime.now(),
        _name,
        null,
        _nutrients,
        origin: EntryOrigin.manual,
      );
    } catch (_) {
      // Not logged: the error can hold diary contents.
      setState(() => _failed = true);
      return;
    }
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Quick entry'),
    scrollable: true,
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextFormField(
            autofocus: true,
            maxLength: 100,
            decoration: const InputDecoration(labelText: 'Name'),
            validator: (value) => value!.trim().isEmpty ? 'Required' : null,
            onSaved: (value) => _name = value!.trim(),
          ),
          _number('energy_kcal', 'Calories (kcal)', 10000, required: true),
          _number('protein_g', 'Protein (g), optional', 1000),
          _number('carbohydrate_g', 'Carbohydrate (g), optional', 1000),
          _number('fat_g', 'Fat (g), optional', 1000),
          if (_failed) const _SaveError('Could not save. Nothing was added.'),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _save, child: const Text('Add')),
    ],
  );
}

/// Changes an entry that can be read. Only fields the user changes are saved,
/// so everything else stays exactly as stored.
class EditEntryDialog extends StatefulWidget {
  const EditEntryDialog({super.key, required this.diary, required this.entry});

  final Diary diary;
  final Entry entry;

  @override
  State<EditEntryDialog> createState() => _EditEntryDialogState();
}

class _EditEntryDialogState extends State<EditEntryDialog> {
  static const _labels = {
    'energy_kcal': 'Calories (kcal)',
    'protein_g': 'Protein (g)',
    'carbohydrate_g': 'Carbohydrate (g)',
    'fat_g': 'Fat (g)',
  };

  final _form = GlobalKey<FormState>();
  final Map<String, double?> _nutrients = {};
  String? _name;
  double? _grams;
  String? _failure;

  static String _text(double? value) =>
      value == null ? '' : '$value'.replaceFirst(RegExp(r'\.0$'), '');

  Widget _field(
    String label,
    String initial, {
    required String? Function(String) check,
    required void Function(String) changed,
    int? maxLength,
    bool number = true,
  }) => TextFormField(
    initialValue: initial,
    maxLength: maxLength,
    keyboardType: number
        ? const TextInputType.numberWithOptions(decimal: true)
        : null,
    decoration: InputDecoration(labelText: label, errorMaxLines: 3),
    // An untouched value is neither checked nor saved: an old entry may hold
    // one that would not be accepted today.
    validator: (value) => value == initial ? null : check(value!),
    onSaved: (value) {
      if (value != initial) changed(value!);
    },
  );

  void _save() {
    _name = null;
    _grams = null;
    _nutrients.clear();
    if (!_form.currentState!.validate()) return;
    _form.currentState!.save();
    try {
      widget.diary.update(
        widget.entry.id,
        name: _name,
        grams: _grams,
        nutrients: _nutrients,
      );
    } on ArgumentError {
      // The form has checked what was typed, so only rescaling is left.
      setState(
        () => _failure =
            'Could not save: these grams give more than 10000 kcal or 1000 g '
            'of protein, carbohydrate or fat. The entry is unchanged.',
      );
      return;
    } catch (_) {
      // Not logged: the error can hold diary contents.
      setState(() => _failure = 'Could not save. The entry is unchanged.');
      return;
    }
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final name = entry.name!;
    return AlertDialog(
      title: const Text('Edit entry'),
      scrollable: true,
      content: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _field(
              'Name',
              name,
              number: false,
              // A longer stored name must not be cut off by editing it.
              maxLength: name.characters.length > 100
                  ? name.characters.length
                  : 100,
              check: (value) => value.trim().isEmpty ? 'Required' : null,
              changed: (value) => _name = value.trim(),
            ),
            if (entry.grams != null) ...[
              _field(
                'Grams',
                _text(entry.grams),
                check: (value) =>
                    parseAmount(value, min: 0.1, max: 5000) == null
                    ? amountError(value, 'Enter 0.1 to 5000')
                    : null,
                changed: (value) => _grams = parseAmount(value, max: 5000),
              ),
              Text(
                entry.grams! > 0
                    ? 'Changing grams rescales amounts you do not edit.'
                    : 'The recorded portion is 0 g, so changing grams keeps '
                          'the amounts as they are.',
              ),
            ],
            for (final MapEntry(:key, value: max) in editableNutrients.entries)
              _field(
                _labels[key]!,
                _text(entry.nutrients![key]),
                check: (value) =>
                    value.trim().isEmpty || parseAmount(value, max: max) != null
                    ? null
                    : amountError(
                        value,
                        'Enter 0 to ${max.round()}, or leave blank',
                      ),
                // Blank means unknown, not zero.
                changed: (value) =>
                    _nutrients[key] = parseAmount(value, max: max),
              ),
            if (_failure case final failure?) _SaveError(failure),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}

class _SaveError extends StatelessWidget {
  const _SaveError(this.message);

  final String message;

  @override
  Widget build(BuildContext context) => Text(
    message,
    style: TextStyle(color: Theme.of(context).colorScheme.error),
  );
}

/// Deletes an entry only once the user confirms, and says so if that fails.
Future<void> _confirmAndDelete(
  BuildContext context,
  Diary diary,
  int id,
  String message,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Delete this entry?'),
      content: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Delete'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return;
  try {
    diary.delete(id);
  } catch (_) {
    // Not logged: the error can hold diary contents.
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Could not delete. The entry is still there.'),
      ),
    );
  }
}

/// A stored date for display: quoted if it is readable text, otherwise its
/// bytes in hex. Control and invisible characters count as unreadable.
String storedDate(String type, List<int> bytes) {
  const limit = 64;
  if (type == 'text' && bytes.length <= limit) {
    try {
      final text = utf8.decode(bytes);
      if (!text.contains(RegExp(r'[\p{C}\p{Zl}\p{Zp}]', unicode: true))) {
        return '"$text"';
      }
    } on FormatException {
      // Shown in hex below.
    }
  }
  final hex = [
    for (final b in bytes.take(limit)) b.toRadixString(16).padLeft(2, '0'),
  ].join(' ');
  final more = bytes.length > limit ? ' …' : '';
  return '${type == 'blob' ? 'binary' : 'text'}, ${bytes.length} bytes: '
      '$hex$more';
}

/// Entries that belong to no day. They can only be looked at and deleted.
class UndatedScreen extends StatefulWidget {
  const UndatedScreen({super.key, required this.diary});

  final Diary diary;

  @override
  State<UndatedScreen> createState() => _UndatedScreenState();
}

class _UndatedScreenState extends State<UndatedScreen> {
  Future<void> _delete(Entry entry) async {
    await _confirmAndDelete(
      context,
      widget.diary,
      entry.id,
      'Deleting it cannot be undone.',
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.diary.undatedEntries();
    return Scaffold(
      appBar: AppBar(title: const Text('Needs attention')),
      body: rows.isEmpty
          ? const Center(child: Text('Nothing needs attention'))
          : ListView.builder(
              itemCount: rows.length,
              itemBuilder: (context, index) {
                final (:entry, :dayType, :day) = rows[index];
                final name = switch (entry.name) {
                  null => 'Unreadable name',
                  '' => 'No name',
                  final name => name,
                };
                final amounts = [
                  if (entry.grams != null) portion(entry.grams!),
                  for (final e in (entry.nutrients ?? const {}).entries)
                    '${label(e.key)} ${amount(e.key, e.value)}',
                ].join(' · ');
                return ListTile(
                  title: Text(name),
                  subtitle: Text(
                    [
                      if (amounts.isNotEmpty) amounts,
                      if (entry.problems.isNotEmpty)
                        'Cannot read ${entry.problems.join(', ')}.',
                      'Stored date: ${storedDate(dayType, day)}',
                    ].join('\n'),
                  ),
                  trailing: IconButton(
                    tooltip: 'Delete $name',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => _delete(entry),
                  ),
                );
              },
            ),
    );
  }
}
