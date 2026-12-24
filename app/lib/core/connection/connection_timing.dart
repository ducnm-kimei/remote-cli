// Only controlled step/result identifiers and timings belong in this log.
// Never pass response bodies, URLs, commands, credentials or exception messages.
Future<T> measureConnectionStep<T>(
  void Function(String) log,
  String step,
  Future<T> Function() run,
) async {
  final watch = Stopwatch()..start();
  var result = 'ok';
  try {
    return await run();
  } catch (_) {
    result = 'error';
    rethrow;
  } finally {
    log('step=$step result=$result elapsedMs=${watch.elapsedMilliseconds}');
  }
}
