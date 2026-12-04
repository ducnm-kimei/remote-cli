import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void expectHealthyTextStyles(WidgetTester tester, Finder scope) {
  final root = tester.element(scope);
  var checked = 0;

  void visit(Element element) {
    if (element.widget is Text) {
      final style = DefaultTextStyle.of(element).style;
      expect(style, isNot(DefaultTextStyle.fallback().style));
      expect(style.decoration, isNot(TextDecoration.underline));
      expect(style.color?.toARGB32(), isNot(0xD0FF0000));
      checked++;
    }
    element.visitChildren(visit);
  }

  visit(root);
  expect(checked, greaterThan(0));
}
