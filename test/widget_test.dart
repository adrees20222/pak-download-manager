import 'package:flutter_test/flutter_test.dart';
import 'package:pak_download_manager/main.dart';

void main() {
  testWidgets('App renders home screen', (WidgetTester tester) async {
    await tester.pumpWidget(const PakDownloadManagerApp());
    expect(find.text('Pak Download Manager'), findsWidgets);
  });
}
