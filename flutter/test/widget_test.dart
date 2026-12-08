import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:oneup/main.dart';

void main() {
  testWidgets('First launch with no saved server asks to connect', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});

    // Phone-sized surface; the desktop app bar overflows with the wide test font
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const MyApp());
    // Fixed pumps rather than pumpAndSettle: the dialog's focused field blinks its cursor forever
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('Welcome to OneUp'), findsOneWidget);
    expect(find.byType(Dialog), findsOneWidget); // Connect dialog opens on its own
  });
}
