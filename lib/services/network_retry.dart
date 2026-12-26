import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import "app_log.dart";

final _externalRetryKey = Object();

/// A download consumer owns the bounded retry budget for this async operation.
bool get externallyRetried {
  AppLog.instance.trace(
    'lib/services/network_retry.dart::externallyRetried.get',
  );
  return Zone.current[_externalRetryKey] == true;
}

Future<T> withExternalNetworkRetry<T>(Future<T> Function() action) {
  AppLog.instance.trace(
    'lib/services/network_retry.dart::withExternalNetworkRetry',
  );
  return runZoned(action, zoneValues: {_externalRetryKey: true});
}

bool retryableStatus(int? status) {
  AppLog.instance.trace("lib/services/network_retry.dart::retryableStatus");
  return status == 408 ||
      status == 425 ||
      status == 429 ||
      status != null &&
          status >= 500 &&
          status <= 599 &&
          status != 501 &&
          status != 505;
}

bool retryableTransport(Object error) {
  AppLog.instance.trace("lib/services/network_retry.dart::retryableTransport");

  if (error is HandshakeException || error is TlsException) return false;
  if (error is DioException) {
    if (error.error is HandshakeException || error.error is TlsException) {
      return false;
    }
    return switch (error.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout ||
      DioExceptionType.connectionError => true,
      DioExceptionType.badResponse => retryableStatus(
        error.response?.statusCode,
      ),
      DioExceptionType.unknown =>
        error.error != null && retryableTransport(error.error!),
      _ => false,
    };
  }
  return error is SocketException ||
      error is TimeoutException ||
      error is HttpException;
}

/// Expected connectivity failures; protocol and certificate errors stay visible.
bool expectedTransportFailure(Object error) {
  AppLog.instance.trace(
    'lib/services/network_retry.dart::expectedTransportFailure',
  );
  if (error is HttpException) {
    return error.message.startsWith('Connection closed ');
  }
  if (error is DioException) {
    if (error.type == DioExceptionType.unknown) {
      final cause = error.error;
      return cause != null && expectedTransportFailure(cause);
    }
    return error.type == DioExceptionType.cancel ||
        error.type != DioExceptionType.badResponse && retryableTransport(error);
  }
  return error is SocketException || error is TimeoutException;
}

/// A single remote response must not suspend the client indefinitely.
const _maxRetryAfter = Duration(seconds: 60);

Duration? serverRetryAfter(String? value) {
  AppLog.instance.trace("lib/services/network_retry.dart::serverRetryAfter");

  final text = value?.trim();
  if (text == null || text.isEmpty) return null;
  final now = DateTime.now().toUtc();
  if (RegExp(r'^[0-9]+$').hasMatch(text)) {
    final seconds = int.tryParse(text);
    if (seconds == null || seconds > _maxRetryAfter.inSeconds) {
      return _maxRetryAfter;
    }
    return Duration(seconds: seconds);
  }
  try {
    final delay = HttpDate.parse(text).difference(now);
    if (delay.isNegative) return Duration.zero;
    return delay > _maxRetryAfter ? _maxRetryAfter : delay;
  } on HttpException {
    return null;
  }
}

Duration retryDelay(int attempt, String? retryAfter) {
  AppLog.instance.trace("lib/services/network_retry.dart::retryDelay");

  final backoff = Duration(seconds: 1 << attempt);
  final server = serverRetryAfter(retryAfter) ?? Duration.zero;
  return server > backoff ? server : backoff;
}

/// A close signal interrupts even a long server cooldown and cancels its timer.
Future<void> waitToRetry(
  Duration delay, {
  Future<void>? closed,
  Future<void> Function()? checkpoint,
}) async {
  AppLog.instance.trace("lib/services/network_retry.dart::waitToRetry");

  final watch = Stopwatch()..start();
  final closing = closed?.then<bool>((_) {
    AppLog.instance.trace(
      "lib/services/network_retry.dart::waitToRetry.closure#1",
    );
    return true;
  });
  while (true) {
    await checkpoint?.call();
    final left = delay - watch.elapsed;
    if (left <= Duration.zero) return;
    final ready = Completer<void>();
    final timer = Timer(
      checkpoint != null && left > const Duration(milliseconds: 100)
          ? const Duration(milliseconds: 100)
          : left,
      ready.complete,
    );
    try {
      final stopped = await Future.any<bool>([
        ready.future.then((_) {
          AppLog.instance.trace(
            "lib/services/network_retry.dart::waitToRetry.closure#2",
          );
          return false;
        }),
        if (closing != null) closing,
      ]);
      if (stopped) throw StateError('HTTP client closed');
    } finally {
      timer.cancel();
    }
  }
}
