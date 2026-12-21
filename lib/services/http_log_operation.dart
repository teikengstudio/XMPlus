import 'dart:async';
import 'dart:collection';

import 'package:dio/dio.dart';

import '../models/xmly_models.dart';
import 'app_log.dart';
import 'network_retry.dart';

/// An awaited operation owns retries and authorization refreshes. Only its
/// terminal failure is reported, with the retained attempts as raw attachments.
class HttpLogOperation {
  HttpLogOperation._(this.name) {
    AppLog.instance.trace(
      'lib/services/http_log_operation.dart::HttpLogOperation._',
    );
  }

  static final _key = Object();
  static const _retainedFailures = 8;
  final String name;
  final _failures = ListQueue<Map<String, Object?>>();
  final _exchanges = ListQueue<String?>();
  int _attemptCount = 0, _failureCount = 0;
  bool _active = true, _reported = false;
  bool _promptUser = true;

  static HttpLogOperation? get current {
    AppLog.instance.trace(
      'lib/services/http_log_operation.dart::HttpLogOperation.current.get',
    );
    final operation = Zone.current[_key] as HttpLogOperation?;
    return operation?._active == true ? operation : null;
  }

  static Future<T> run<T>(
    String name,
    Future<T> Function() action, {
    bool independent = false,
  }) {
    AppLog.instance.trace(
      'lib/services/http_log_operation.dart::HttpLogOperation.run',
    );
    if (!independent && current != null) {
      return AppLog.instance.runWithErrorScope(action);
    }
    final operation = HttpLogOperation._(name);
    return AppLog.instance.runWithErrorScope(() {
      AppLog.instance.trace(
        'lib/services/http_log_operation.dart::HttpLogOperation.run.closure#1',
      );
      return runZoned(() async {
        AppLog.instance.trace(
          'lib/services/http_log_operation.dart::HttpLogOperation.run.closure#1.closure#1',
        );
        try {
          return await action();
        } catch (error, stack) {
          operation._reportFailure(error, stack);
          rethrow;
        } finally {
          operation._active = false;
          operation._failures.clear();
          operation._exchanges.clear();
        }
      }, zoneValues: {_key: operation});
    });
  }

  int startAttempt() {
    AppLog.instance.trace(
      'lib/services/http_log_operation.dart::HttpLogOperation.startAttempt',
    );
    return ++_attemptCount;
  }

  void failedAttempt(
    int attempt,
    Object error, {
    required String kind,
    required bool promptUser,
    int? status,
    int? apiCode,
    String? exchange,
  }) {
    AppLog.instance.trace(
      'lib/services/http_log_operation.dart::HttpLogOperation.failedAttempt',
    );
    if (!_active) return;
    _failureCount++;
    _promptUser = promptUser;
    if (_failures.length == _retainedFailures) {
      _failures.removeFirst();
      _exchanges.removeFirst();
    }
    _exchanges.add(exchange);
    _failures.add(
      Map.unmodifiable({
        'attempt': attempt,
        'kind': kind,
        'exceptionType': '${error.runtimeType}',
        if (error is DioException) ...{
          'dioType': error.type.name,
          if (error.error != null) 'causeType': '${error.error.runtimeType}',
        },
        'expectedTransport':
            (kind == 'transport' || kind == 'timeout') &&
            expectedTransportFailure(error),
        if (status != null) 'httpStatus': status,
        if (apiCode != null) 'apiCode': apiCode,
      }),
    );
  }

  /// For producers which deliver a terminal failure through stored state or a
  /// stream instead of throwing it from the operation's Future.
  static bool reportFailure(
    Object error,
    StackTrace stack, {
    bool promptUser = true,
  }) {
    AppLog.instance.trace(
      'lib/services/http_log_operation.dart::HttpLogOperation.reportFailure',
    );
    return current?._reportFailure(error, stack, promptUser: promptUser) ??
        false;
  }

  bool _reportFailure(
    Object error,
    StackTrace stack, {
    bool promptUser = true,
  }) {
    AppLog.instance.trace(
      'lib/services/http_log_operation.dart::HttpLogOperation._reportFailure',
    );
    if (!_active || _failureCount == 0) return false;
    if (error is XmlyException &&
        const {
          'client_closed',
          'request_cancelled',
          'cache_closed',
          'cache_paused',
          'cache_source_changed',
          'closed',
          'challenge_invalid',
        }.contains(error.code)) {
      return true;
    }
    if (_reported || AppLog.instance.errorWasRecorded(error)) return true;
    _reported = true;
    final kind = _failures.last['kind'];
    final expiredMediaUrl =
        error is XmlyException &&
        error.code == 'media_unauthorized' &&
        _failures.last['httpStatus'] == 403;
    final paidContent = error is XmlyException && error.code == 'paid_content';
    final expectedNetwork =
        error is XmlyException &&
        const {'network', 'uncertain', 'network_error'}.contains(error.code) &&
        _failureCount == _failures.length &&
        _failures.every((failure) {
          AppLog.instance.trace(
            'lib/services/http_log_operation.dart::HttpLogOperation._reportFailure.closure#1',
          );
          return failure['expectedTransport'] == true;
        });
    AppLog.instance.write(
      AppLogLevel.error,
      kind == 'api' ? 'api' : 'network',
      'HTTP operation failed',
      data: {
        'httpOperation': {
          'operation': name,
          'outcome': 'failed',
          'attemptCount': _attemptCount,
          'failedAttemptCount': _failureCount,
          'failures': _failures.toList(growable: false),
          if (_failureCount > _failures.length)
            'omittedFailures': _failureCount - _failures.length,
        },
      },
      httpExchanges: _exchanges.whereType<String>().toList(growable: false),
      error: error,
      stackTrace: stack,
      networkError: kind == 'transport' || kind == 'timeout',
      localOnly: expiredMediaUrl || paidContent,
      promptUser:
          promptUser &&
          _promptUser &&
          !expectedNetwork &&
          !(error is XmlyException &&
              const {
                'login_required',
                'login_expired',
                'paid_content',
                'permission_denied',
                'rate_limited',
                'media_unauthorized',
              }.contains(error.code)),
    );
    // The local record owns this occurrence so cache/proxy consumers do not
    // report the same expired URL again after authorization recovery is exhausted.
    if (expiredMediaUrl) AppLog.instance.inheritRecordedError(error);
    return true;
  }
}
