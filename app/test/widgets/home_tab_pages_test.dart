import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/pages/home/home_tab_pages.dart';

void main() {
  testWidgets('View All can select a cold tab directly and returning keeps its state', (tester) async {
    final selected = ValueNotifier<int>(0);
    addTearDown(selected.dispose);
    var loads = 0;
    final pages = HomeTabPages([
      () => TextButton(onPressed: () => selected.value = 1, child: const Text('View All')),
      () {
        loads++;
        return const TextField();
      },
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<int>(
            valueListenable: selected,
            builder: (_, index, _) => pages.buildStack(index),
          ),
        ),
      ),
    );
    expect(loads, 0);
    await tester.tap(find.text('View All'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'saved filter');
    selected.value = 0;
    await tester.pump();
    await tester.tap(find.text('View All'));
    await tester.pump();
    expect(find.text('saved filter'), findsOneWidget);
    expect(loads, 1);
  });
}
