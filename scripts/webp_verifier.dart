import 'dart:convert';
import 'dart:io';

import 'package:previewimages/features/conversion/webp_verification.dart';

void main(List<String> arguments) {
  if (arguments.length != 3) {
    exitCode = 64;
    return;
  }
  final failure = verifyWebp(arguments[0], arguments[1],
      lossless: arguments[2] == 'lossless');
  stdout.add(utf8.encode(failure ?? 'OK'));
}
