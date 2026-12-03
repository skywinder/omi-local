import 'package:flutter/widgets.dart';

/// Keep visited pages mounted and build a selected tab regardless of which control opened it.
class HomeTabPages {
  HomeTabPages(this._builders) : _pages = List<Widget?>.filled(_builders.length, null);

  final List<Widget Function()> _builders;
  final List<Widget?> _pages;

  int get length => _pages.length;
  bool needsLoading(int index) => index >= 0 && index < length && _pages[index] == null;

  void load(int index) {
    if (needsLoading(index)) _pages[index] = _builders[index]();
  }

  Widget buildStack(int selectedIndex) {
    load(selectedIndex);
    return IndexedStack(
      index: selectedIndex,
      children: [
        for (var i = 0; i < length; i++)
          TickerMode(
            enabled: i == selectedIndex,
            child: RepaintBoundary(child: _pages[i] ?? const SizedBox.shrink()),
          ),
      ],
    );
  }
}
