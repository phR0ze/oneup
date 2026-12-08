import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'const.dart';
import 'ui/layout.dart';
import 'providers/appstate.dart';

void main() {
  // The bundled Roboto font's license, shown with the others on the licenses page
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(['Roboto'],
      await rootBundle.loadString('assets/fonts/roboto/OFL.txt'));
  });
  runApp(MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {

    return ChangeNotifierProvider(
      create: (context) => AppState(),

      child: MaterialApp(
        title: Const.appName,
        debugShowCheckedModeBanner: true,
        theme: ThemeData(useMaterial3: true, colorScheme: Const.lightColorScheme, fontFamily: 'Roboto'),
        home: Layout(),
      ),
    );
  }
}
