/// The one HTTP GET the model loading core needs, as a hook.
///
/// [ModelFetcher.platform] is the built-in one: `dart:io`'s `HttpClient` on
/// Android, iOS, macOS, Linux, Windows and in the `download_models` command,
/// and the browser's `fetch` on the web. An app or a test passes its own
/// [ModelFetcher] to replace it.
library;

import 'model_http_stub.dart'
    if (dart.library.io) 'model_http_io.dart'
    if (dart.library.js_interop) 'model_http_web.dart'
    as platform;

/// The answer to one [ModelFetcher.get]: the status, the length when the
/// server sent one, and the body.
class ModelFetchResponse {
  /// Creates a response.
  const ModelFetchResponse({
    required this.statusCode,
    required this.body,
    this.contentLength,
    this.rangeStart,
  });

  /// The HTTP status code after redirects (200 when the file follows).
  final int statusCode;

  /// The body length the server announced, or null when it sent none.
  final int? contentLength;

  /// The body, chunk by chunk. It is listened to once; cancelling the
  /// subscription ends the request.
  final Stream<List<int>> body;

  /// For a 206 answer to [ModelRangeFetcher.getFrom], the offset of the
  /// first byte of [body] (from the `Content-Range` header); null for an
  /// answer that holds the whole file.
  final int? rangeStart;
}

/// Performs the HTTP GET of a model file.
///
/// Implement [get] to download through the app's own HTTP stack, proxy or
/// authentication, or to serve bytes in tests. [get] follows redirects
/// itself and returns the final response with any status; it throws an
/// [Exception] when there is no response at all (no network, DNS, TLS, a
/// refused connection). The caller retries, enforces its timeout and checks
/// the SHA-256.
abstract class ModelFetcher {
  /// Lets subclasses be constant.
  const ModelFetcher();

  /// The built-in fetcher of this platform. [timeout] bounds connecting and
  /// each silence between two chunks; [headerTimeout] (default: [timeout])
  /// bounds the wait for the response headers. It is a
  /// [ModelRangeFetcher], so a download that was cut resumes where it
  /// stopped.
  factory ModelFetcher.platform({
    Duration timeout = const Duration(seconds: 30),
    Duration? headerTimeout,
  }) => platform.createPlatformFetcher(timeout, headerTimeout ?? timeout);

  /// Starts a GET of [uri] and completes when the response headers arrive.
  Future<ModelFetchResponse> get(Uri uri);
}

/// A [ModelFetcher] that can also continue a file from a byte offset, with
/// an HTTP `Range: bytes=<start>-` request.
///
/// When a download is cut after part of the file arrived, the provider asks
/// a fetcher of this type for the rest only, so a large file is not sent
/// again from the start. With a plain [ModelFetcher] every retry starts
/// from zero. The built-in fetchers ([ModelFetcher.platform]) implement it.
///
/// It is a separate type, not a new method of [ModelFetcher], so fetchers
/// written for earlier versions keep compiling. To support it:
///
/// ```dart
/// class MyFetcher extends ModelFetcher implements ModelRangeFetcher {
///   @override
///   Future<ModelFetchResponse> get(Uri uri) => getFrom(uri, 0);
///
///   @override
///   Future<ModelFetchResponse> getFrom(Uri uri, int start) async {
///     final response = await myHttp.get(
///       uri,
///       headers: {if (start > 0) 'Range': 'bytes=$start-'},
///     );
///     return ModelFetchResponse(
///       statusCode: response.statusCode,
///       contentLength: response.contentLength,
///       rangeStart: parseContentRangeStart(response.headers['content-range']),
///       body: response.byteStream,
///     );
///   }
/// }
/// ```
abstract interface class ModelRangeFetcher implements ModelFetcher {
  /// Starts a GET of [uri] from byte [start] (0: the whole file) and
  /// completes when the response headers arrive.
  ///
  /// A server that honours the range answers 206: set
  /// [ModelFetchResponse.rangeStart] to the offset its `Content-Range`
  /// header gives. Any other answer is used as an answer to [get]: a 200
  /// restarts the file from zero.
  Future<ModelFetchResponse> getFrom(Uri uri, int start);
}

/// The first byte offset in an HTTP `Content-Range: bytes <first>-<last>/<size>`
/// header, or null when [header] is null or not of that form.
int? parseContentRangeStart(String? header) {
  if (header == null) return null;
  final match = RegExp(
    r'^\s*bytes\s+(\d+)-\d+/(?:\d+|\*)\s*$',
    caseSensitive: false,
  ).firstMatch(header);
  return match == null ? null : int.tryParse(match.group(1)!);
}

/// A network failure reported by a built-in [ModelFetcher].
class ModelNetworkException implements Exception {
  /// Creates an exception.
  const ModelNetworkException(this.message, this.uri);

  /// What failed.
  final String message;

  /// The URL that was requested.
  final Uri uri;

  @override
  String toString() => '$message (${uri.toString()})';
}
