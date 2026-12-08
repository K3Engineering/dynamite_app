import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/widgets/scroll_affordances.dart';

void main() {
  Widget app({required Widget home, TargetPlatform platform = .android}) {
    return MaterialApp(
      theme: ThemeData(platform: platform),
      scrollBehavior: const ScrollAffordanceBehavior(),
      home: Scaffold(body: home),
    );
  }

  Future<void> oneSecondFlashSettles(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 1100));
    await tester.pump(const Duration(milliseconds: 300));
  }

  Scrollbar scrollbar(WidgetTester tester) {
    return tester.widget<Scrollbar>(
      find.byType(Scrollbar, skipOffstage: false),
    );
  }

  testWidgets('phone flash is transient and respects a fitting list', (
    tester,
  ) async {
    final length = ValueNotifier(1);
    final list = ValueListenableBuilder<int>(
      valueListenable: length,
      builder: (context, count, _) => ListView.builder(
        itemCount: count,
        itemBuilder: (context, index) => const SizedBox(height: 400),
      ),
    );
    await tester.pumpWidget(app(home: list));
    await oneSecondFlashSettles(tester);
    expect(scrollbar(tester).thumbVisibility, isNull);

    // BLE/session lists can mount empty and start overflowing much later.
    length.value = 3;
    await tester.pump();
    // Notification delivery happens after the wrapper's build in this frame.
    await tester.pump();
    expect(scrollbar(tester).thumbVisibility, isTrue);
    await oneSecondFlashSettles(tester);
    expect(scrollbar(tester).thumbVisibility, isNull);
  });

  testWidgets('hidden IndexedStack tabs flash when they become visible', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(home: const IndexedStack(children: [SizedBox.shrink(), _TallList()])),
    );
    await oneSecondFlashSettles(tester);
    expect(scrollbar(tester).thumbVisibility, isNull);

    await tester.pumpWidget(
      app(
        home: const IndexedStack(
          index: 1,
          children: [SizedBox.shrink(), _TallList()],
        ),
      ),
    );
    await tester.pump();
    expect(scrollbar(tester).thumbVisibility, isTrue);
  });

  testWidgets('desktop also gets an appearance flash', (tester) async {
    await tester.pumpWidget(app(home: const _TallList(), platform: .windows));
    await tester.pump();
    expect(scrollbar(tester).thumbVisibility, isTrue);
  });
}

class _TallList extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) {
    return ListView(
      children: const [SizedBox(height: 1200), SizedBox(height: 1200)],
    );
  }
}
