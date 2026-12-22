import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'api.dart';
import 'diary.dart';
import 'nutrition.dart';

class DiaryScreen extends StatefulWidget {
  const DiaryScreen({super.key, required this.diary, required this.client});

  final Diary diary;
  final http.Client client;

  @override
  State<DiaryScreen> createState() => _DiaryScreenState();
}

class _DiaryScreenState extends State<DiaryScreen> {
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

  @override
  Widget build(BuildContext context) {
    final entries = widget.diary.entries(DateTime.now());
    final sums = totals(entries.map((e) => e.nutrients));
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
          if (entries.isEmpty)
            const ListTile(title: Text('Nothing logged today')),
          for (final entry in entries)
            ListTile(
              title: Text(entry.name),
              subtitle: Text(
                [
                  if (entry.grams != null) '${entry.grams!.round()} g',
                  if (entry.nutrients['energy_kcal'] case final kcal?)
                    amount('energy_kcal', kcal),
                ].join(' · '),
              ),
              trailing: IconButton(
                tooltip: 'Delete ${entry.name}',
                icon: const Icon(Icons.delete_outline),
                onPressed: () => setState(() => widget.diary.delete(entry.id)),
              ),
            ),
          if (sums.isNotEmpty) const Divider(),
          for (final e in sums.entries)
            ListTile(
              dense: true,
              title: Text(label(e.key)),
              subtitle: e.value.known < entries.length
                  ? Text(
                      'Incomplete: known for ${e.value.known} of '
                      '${entries.length} entries',
                    )
                  : null,
              trailing: Text(amount(e.key, e.value.sum)),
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

  void _save() {
    if (!_form.currentState!.validate()) return;
    _form.currentState!.save();
    widget.diary.add(
      DateTime.now(),
      widget.food.name,
      _grams,
      scale(widget.food.per100g, _grams),
    );
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.food.name),
    content: Form(
      key: _form,
      child: TextFormField(
        autofocus: true,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: const InputDecoration(labelText: 'Grams'),
        validator: (text) => parseAmount(text!, min: 0.1, max: 5000) == null
            ? 'Enter 0.1 to 5000'
            : null,
        onSaved: (text) => _grams = parseAmount(text!, max: 5000)!,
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

  Widget _number(
    String key,
    String text,
    double max, {
    bool required = false,
  }) => TextFormField(
    keyboardType: const TextInputType.numberWithOptions(decimal: true),
    decoration: InputDecoration(labelText: text),
    validator: (value) {
      if (value!.trim().isEmpty) return required ? 'Required' : null;
      return parseAmount(value, max: max) == null
          ? 'Enter 0 to ${max.round()}'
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
    widget.diary.add(DateTime.now(), _name, null, _nutrients);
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
