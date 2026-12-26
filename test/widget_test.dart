import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/main.dart';

void main() {
  for (final width in [600.0, 800.0, 1024.0, 1280.0]) {
    testWidgets('App renders home screen cleanly at ${width.toInt()}px width',
        (WidgetTester tester) async {
      tester.view.physicalSize = Size(width, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(const PakDownloadManagerApp());
      await tester.pump();
      expect(find.text('Pak Download Manager'), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  }
}
