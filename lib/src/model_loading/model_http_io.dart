import 'dart:async';
import 'dart:io';

import 'model_http.dart';

/// The built-in fetcher with `dart:io` (native platforms and the command
/// line).
ModelFetcher createPlatformFetcher(Duration timeout, Duration headerTimeout) =>
    _IoFetcher(headerTimeout);

/// A GET with `dart:io`'s [HttpClient]: one client per request, closed when
/// the body ends or is cancelled. The default proxy settings and User-Agent
/// are kept. Redirects are followed, up to 10. [getFrom] sends a `Range`
/// header, which redirects keep.
class _IoFetcher extends ModelFetcher implements ModelRangeFetcher {
  const _IoFetcher(this.timeout);

  /// The longest wait for the connection and for the response headers.
  final Duration timeout;

  static const int _maxRedirects = 10;

  @override
  Future<ModelFetchResponse> get(Uri uri) => getFrom(uri, 0);

  @override
  Future<ModelFetchResponse> getFrom(Uri uri, int start) async {
    final client = HttpClient()..connectionTimeout = timeout;
    final clock = Stopwatch()..start();
    final HttpClientResponse response;
    try {
      final request = await client.getUrl(uri).timeout(timeout);
      request
        ..followRedirects = true
        ..maxRedirects = _maxRedirects;
      if (start > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-');
      }
      response = await request.close().timeout(timeout);
    } on SocketException catch (e) {
      client.close(force: true);
      // The connection timeout is a timeout, as when the server is silent.
      if (clock.elapsed >= timeout) {
        throw TimeoutException('$uri: ${e.message}', timeout);
      }
      rethrow;
    } catch (_) {
      client.close(force: true);
      rethrow;
    }
    final length = response.contentLength;
    return ModelFetchResponse(
      statusCode: response.statusCode,
      contentLength: length < 0 ? null : length,
      rangeStart: response.statusCode == 206
          ? parseContentRangeStart(
              response.headers.value(HttpHeaders.contentRangeHeader),
            )
          : null,
      body: _body(response, client),
    );
  }

  static Stream<List<int>> _body(
    HttpClientResponse response,
    HttpClient client,
  ) {
    StreamSubscription<List<int>>? subscription;
    late final StreamController<List<int>> controller;
    controller = StreamController<List<int>>(
      onListen: () {
        subscription = response.listen(
          controller.add,
          onError: controller.addError,
          onDone: () {
            client.close();
            controller.close();
          },
        );
      },
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () {
        client.close(force: true);
        return subscription?.cancel();
      },
    );
    return controller.stream;
  }
}
