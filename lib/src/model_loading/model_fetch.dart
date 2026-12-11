/// Downloading one model file from an ordered list of hosts, with retries,
/// timeouts, progress and SHA-256 verification.
///
/// Pure Dart (no Flutter), so the runtime loader (native and web) and the
/// build-time `download_models` command share it. The HTTP GET itself is a
/// [ModelFetcher] (the platform's built-in one by default).
library;

import 'dart:async';
import 'dart:typed_data';

import 'model_errors.dart';
import 'model_http.dart';
import 'model_manifest.dart';
import 'model_sha256.dart';

export 'model_sha256.dart' show sha256Hex;

/// Thrown by [ModelDownloader.fetch] when every source failed.
class ModelFetchFailure implements Exception {
  /// Creates a failure.
  const ModelFetchFailure(this.attempts);

  /// Every attempt, in order (never empty).
  final List<ModelAttempt> attempts;

  /// The overall reason.
  ModelErrorReason get reason => overallReason(attempts);

  @override
  String toString() => 'ModelFetchFailure: ${summarizeAttempts(attempts)}';
}

/// Downloads single files over HTTP from ordered sources.
class ModelDownloader {
  /// Creates a downloader.
  ///
  /// Each source gets up to [attemptsPerHost] attempts. Failures that may go
  /// away (network errors, timeouts, HTTP 408, 429 and 5xx, a wrong SHA-256)
  /// are retried after [retryDelay], then twice as long, and so on (1 s, 2 s,
  /// 4 s by default). Any other HTTP status (403, 404, ...) moves to the next
  /// source at once. [timeout] is the longest silence allowed while
  /// connecting or between two chunks; [headerTimeout] (default: [timeout])
  /// is the longest wait for the response headers. Every GET goes through
  /// [fetcher] (default: [ModelFetcher.platform] with both timeouts).
  ///
  /// When the connection is cut after part of a file arrived and [fetcher]
  /// is a [ModelRangeFetcher] (the built-in ones are), the next attempt asks
  /// for the rest only. Such an attempt does not use up one of
  /// [attemptsPerHost], up to [maxResumesPerHost] times per source, so a
  /// link that drops every few minutes still finishes a large file.
  ModelDownloader({
    ModelFetcher? fetcher,
    this.attemptsPerHost = 3,
    this.timeout = const Duration(seconds: 30),
    this.retryDelay = const Duration(seconds: 1),
    Duration? headerTimeout,
    this.maxResumesPerHost = 20,
  }) : headerTimeout = headerTimeout ?? timeout,
       _fetcher = fetcher {
    if (attemptsPerHost < 1) {
      throw ArgumentError.value(
        attemptsPerHost,
        'attemptsPerHost',
        'must be >= 1',
      );
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
    if (this.headerTimeout <= Duration.zero) {
      throw ArgumentError.value(
        headerTimeout,
        'headerTimeout',
        'must be positive',
      );
    }
    if (maxResumesPerHost < 0) {
      throw ArgumentError.value(
        maxResumesPerHost,
        'maxResumesPerHost',
        'must be >= 0',
      );
    }
  }

  /// Attempts per source, including the first.
  final int attemptsPerHost;

  /// Longest silence allowed while connecting or between two chunks.
  final Duration timeout;

  /// Longest wait for the response headers of one GET.
  final Duration headerTimeout;

  /// Wait before the first retry at a source; doubled for every further
  /// retry.
  final Duration retryDelay;

  /// How many attempts per source may continue a cut download without
  /// using up one of [attemptsPerHost].
  final int maxResumesPerHost;

  final ModelFetcher? _fetcher;

  /// Downloads [file] from [sources] in order and returns its verified
  /// bytes.
  ///
  /// [onBytes] receives the bytes received so far of the current attempt.
  /// Throws a [ModelFetchFailure] with every attempt when no source served
  /// the right bytes, or with no attempt when [sources] is empty.
  Future<Uint8List> fetch(
    ModelFile file,
    List<ModelSource> sources, {
    void Function(int received)? onBytes,
  }) async {
    final sink = MemoryModelSink();
    await fetchInto(file, sources, sink, onBytes: onBytes);
    return sink.takeBytes();
  }

  /// Downloads [file] from [sources] into [sink] and checks its size and
  /// SHA-256 while it streams in. With a file sink the file is never held
  /// whole in memory.
  ///
  /// When an attempt is cut after part of the file arrived and the fetcher
  /// is a [ModelRangeFetcher], the next attempt at the same source asks for
  /// the rest only (`Range: bytes=<received>-`) and the hash continues. A
  /// server that answers 200 instead restarts the file from zero; so does a
  /// wrong SHA-256. [onResume] receives the offset of every attempt that
  /// continued a file. [onBytes] receives the bytes held so far.
  ///
  /// On success [sink] holds exactly the verified file. Throws a
  /// [ModelFetchFailure] as [fetch] does; [sink] then holds an unverified
  /// prefix, or nothing.
  Future<void> fetchInto(
    ModelFile file,
    List<ModelSource> sources,
    ModelSink sink, {
    void Function(int received)? onBytes,
    void Function(int offset)? onResume,
  }) async {
    final attempts = <ModelAttempt>[];
    if (sources.isEmpty) {
      throw ModelFetchFailure([
        ModelAttempt(
          host: 'hosts',
          reason: ModelErrorReason.notFound,
          detail: 'None of the configured hosts carries ${file.name}.',
        ),
      ]);
    }
    final expected = file.sha256.toLowerCase();
    final fetcher =
        _fetcher ??
        ModelFetcher.platform(timeout: timeout, headerTimeout: headerTimeout);
    for (final source in sources) {
      await sink.reset();
      final state = _Progress();
      var resumes = 0;
      var progressed = false;
      for (var attempt = 1; attempt <= attemptsPerHost; attempt++) {
        if (progressed) {
          await Future<void>.delayed(retryDelay);
        } else if (attempt > 1) {
          await Future<void>.delayed(retryDelay * (1 << (attempt - 2)));
        }
        final before = sink.length;
        progressed = false;
        try {
          await _attempt(fetcher, source, file, sink, state, onBytes, onResume);
          final actual = state.hash.closeHex();
          state.hash = ModelSha256();
          if (actual == expected && sink.length == file.sizeBytes) return;
          attempts.add(
            ModelAttempt(
              host: source.label,
              uri: source.uri,
              reason: ModelErrorReason.checksumMismatch,
              detail:
                  'SHA-256 mismatch: expected $expected, got $actual '
                  '(${sink.length} bytes, expected ${file.sizeBytes}).',
            ),
          );
          await sink.reset();
        } on _Failed catch (failed) {
          attempts.add(failed.attempt);
          if (!failed.retryable) break;
          if (fetcher is ModelRangeFetcher &&
              sink.length > before &&
              resumes < maxResumesPerHost) {
            resumes++;
            progressed = true;
            attempt--;
          }
        }
      }
    }
    throw ModelFetchFailure(List.unmodifiable(attempts));
  }

  /// One GET of [source] into [sink], continuing the hash in [state] when
  /// the fetcher resumes at `sink.length`.
  Future<void> _attempt(
    ModelFetcher fetcher,
    ModelSource source,
    ModelFile file,
    ModelSink sink,
    _Progress state,
    void Function(int received)? onBytes,
    void Function(int offset)? onResume,
  ) async {
    final uri = source.uri;
    ModelAttempt failure(
      ModelErrorReason reason,
      String detail, [
      int? status,
    ]) => ModelAttempt(
      host: source.label,
      uri: uri,
      reason: reason,
      detail: detail,
      statusCode: status,
    );

    Future<void> restart() async {
      await sink.reset();
      state.hash = ModelSha256();
    }

    final offset = sink.length;
    if (offset == 0) state.hash = ModelSha256();
    final ranged = fetcher is ModelRangeFetcher && offset > 0 ? fetcher : null;
    final ModelFetchResponse response;
    try {
      response =
          await (ranged != null
                  ? ranged.getFrom(uri, offset)
                  : fetcher.get(uri))
              .timeout(headerTimeout);
    } on TimeoutException {
      throw _Failed(
        failure(
          ModelErrorReason.timeout,
          'No response within ${_seconds(headerTimeout)}.',
        ),
      );
    } on Exception catch (e) {
      throw _Failed(failure(ModelErrorReason.offline, 'Network error: $e'));
    }

    final status = response.statusCode;
    // A browser hides `Content-Range` from a cross-origin page unless the
    // host exposes it; a 206 whose length is exactly the rest of the file is
    // then taken as the continuation.
    final continues =
        ranged != null &&
        status == 206 &&
        (response.rangeStart == offset ||
            (response.rangeStart == null &&
                response.contentLength == file.sizeBytes - offset));
    if (status != 200 && !continues) {
      unawaited(response.body.listen(null).cancel().catchError((_) {}));
      // A range answer that does not continue the file (a wrong offset, or
      // 416 because the server's file changed): start the file again.
      final badRange = status == 206 || status == 416;
      if (badRange) await restart();
      final retryable =
          status == 408 || status == 429 || status >= 500 || badRange;
      throw _Failed(
        failure(
          status == 404
              ? ModelErrorReason.notFound
              : ModelErrorReason.httpError,
          status == 404
              ? 'HTTP 404: no such file.'
              : badRange
              ? 'HTTP $status to a request for bytes $offset- (expected a '
                    '206 from $offset); starting the file again.'
              : 'HTTP $status.',
          status,
        ),
        retryable: retryable,
      );
    }
    if (continues) {
      onResume?.call(offset);
    } else if (offset > 0) {
      // The whole file again (no range support): drop what we had.
      await restart();
    }

    final size = file.sizeBytes;
    final start = sink.length;
    try {
      await for (final chunk in response.body.timeout(timeout)) {
        if (sink.length + chunk.length > size) {
          // More bytes than the file has: wrong content. Stop here rather
          // than fill memory or the disk.
          throw const _TooLong();
        }
        try {
          final pending = sink.add(chunk);
          if (pending != null) await pending;
        } on Object catch (e, stack) {
          throw _SinkFailed(e, stack);
        }
        state.hash.add(chunk);
        onBytes?.call(sink.length);
      }
    } on _SinkFailed catch (failed) {
      // Storing failed (a full disk): not the network's fault, and not
      // something a retry fixes. The caller reports it.
      Error.throwWithStackTrace(failed.error, failed.stack);
    } on _TooLong {
      await restart();
      throw _Failed(
        failure(
          ModelErrorReason.checksumMismatch,
          'The host sent more than the expected $size bytes.',
        ),
      );
    } on TimeoutException {
      throw _Failed(
        failure(
          ModelErrorReason.timeout,
          'The download stalled for more than ${_seconds(timeout)}.',
        ),
      );
    } on Exception catch (e) {
      throw _Failed(_cut(failure, sink.length, size, start, '$e'));
    }
    final declared = response.contentLength;
    if (sink.length < size &&
        declared != null &&
        sink.length - start < declared) {
      // Fewer bytes than the response itself announced: cut off. A complete
      // response that is simply shorter than the file is the wrong file,
      // and fails the SHA-256 check in the caller.
      throw _Failed(
        _cut(failure, sink.length, size, start, 'the body ended early'),
      );
    }
  }

  /// A connection that broke after the host answered. The host was
  /// reachable, so this is not [ModelErrorReason.offline] (which would tell
  /// the user to check their connection or permissions): it is reported as
  /// [ModelErrorReason.httpError], the closest existing reason, and
  /// [isConnectionCut] tells it apart.
  static ModelAttempt _cut(
    ModelAttempt Function(ModelErrorReason, String, [int?]) failure,
    int received,
    int size,
    int start,
    String cause,
  ) {
    final attempt = failure(
      ModelErrorReason.httpError,
      'The connection was cut after $received of $size bytes '
      '(${received - start} in this attempt): $cause',
    );
    _cutAttempts[attempt] = true;
    return attempt;
  }

  static String _seconds(Duration d) => d.inMilliseconds % 1000 == 0
      ? '${d.inSeconds} s'
      : '${d.inMilliseconds} ms';
}

final Expando<bool> _cutAttempts = Expando<bool>('connection cut');

/// Whether [attempt] is a download whose connection was cut after the host
/// answered (reported as [ModelErrorReason.httpError]).
bool isConnectionCut(ModelAttempt attempt) => _cutAttempts[attempt] ?? false;

/// Where [ModelDownloader.fetchInto] puts the bytes.
abstract class ModelSink {
  /// Bytes held so far.
  int get length;

  /// Appends [chunk]. A returned future is awaited before the next chunk is
  /// read (backpressure for a file).
  Future<void>? add(List<int> chunk);

  /// Drops every byte: the download starts again from zero.
  Future<void> reset();
}

/// A [ModelSink] backed by a `.part` file (native platforms only).
abstract class ModelPartSink implements ModelSink {
  /// The `.part` file path.
  String get path;

  /// Flushes and closes the file.
  Future<void> close();

  /// Closes and deletes the file.
  Future<void> discard();
}

/// The in-memory sink of [ModelDownloader.fetch].
class MemoryModelSink implements ModelSink {
  BytesBuilder _builder = BytesBuilder(copy: false);

  @override
  int get length => _builder.length;

  @override
  Future<void>? add(List<int> chunk) {
    _builder.add(chunk);
    return null;
  }

  @override
  Future<void> reset() async => _builder = BytesBuilder(copy: false);

  /// The bytes, once.
  Uint8List takeBytes() => _builder.takeBytes();
}

class _Progress {
  ModelSha256 hash = ModelSha256();
}

class _SinkFailed implements Exception {
  const _SinkFailed(this.error, this.stack);

  final Object error;
  final StackTrace stack;
}

class _TooLong implements Exception {
  const _TooLong();
}

class _Failed implements Exception {
  const _Failed(this.attempt, {this.retryable = true});

  final ModelAttempt attempt;
  final bool retryable;
}
