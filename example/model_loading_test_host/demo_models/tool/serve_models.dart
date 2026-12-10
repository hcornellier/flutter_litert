// Serves the demo model files on http://127.0.0.1:47123 until stopped:
//
//     dart run tool/serve_models.dart
//
// `download_models` and the web integration test read them from here (see
// lib/src/demo_model_server.dart for the paths). It exits at once when a
// server already answers on the port.
import 'dart:io';

import 'package:demo_models/src/demo_model_manifest.dart';
import 'package:demo_models/src/demo_model_server.dart';

Future<void> main() async {
  try {
    final server = await DemoModelServer.start();
    stdout.writeln(
      'Serving demo model files on $demoModelServer '
      '(port ${server.port}). Ctrl+C stops it.',
    );
  } on SocketException catch (e) {
    stderr.writeln('Cannot listen on $demoModelServer: ${e.message}');
    exitCode = 1;
  }
}
