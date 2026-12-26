// Ported from xmly/usage.py (AGPL-3.0-or-later); see LICENSE/NOTICE.
import 'package:synchronized/synchronized.dart';

import '../api/xmly_client.dart';
import '../models/xmly_models.dart';
import '../storage/app_storage.dart';
import 'app_log.dart';

/// Best-effort local listening-time accounting.
///
/// Listening-time operations never throw: a failure is kept for a later retry
/// and must not affect playback, downloads, account changes or user messaging.
class UsageLedger {
  UsageLedger({
    required this.storage,
    required this.clientFor,
    Duration Function()? monotonic,
  }) : _monotonic = monotonic ?? _elapsedClock() {
    AppLog.instance.trace("lib/services/usage_ledger.dart::UsageLedger.new");
  }

  static const _maxSeconds = 2147483647;
  final AppStorage storage;
  final XmlyClient Function(String identity) clientFor;
  final Duration Function() _monotonic;
  final Map<String, Lock> _locks = {};
  final Lock _watchChanges = Lock();
  _Listening? _watch;

  static Duration Function() _elapsedClock() {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger._elapsedClock",
    );

    final watch = Stopwatch()..start();
    return () {
      AppLog.instance.trace(
        "lib/services/usage_ledger.dart::UsageLedger._elapsedClock.closure#1",
      );
      return watch.elapsed;
    };
  }

  Lock _lock(String identity) {
    AppLog.instance.trace("lib/services/usage_ledger.dart::UsageLedger._lock");
    return _locks.putIfAbsent(identity, Lock.new);
  }

  Map<String, dynamic> _ledger(String identity) {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger._ledger",
    );

    final account = (storage.state['accounts'] as Map)[identity];
    if (account is! Map) return const <String, dynamic>{};
    final ledger = account['ledger'];
    return ledger is Map<String, dynamic> ? ledger : const <String, dynamic>{};
  }

  Future<void> _write(
    String identity,
    void Function(Map<String, dynamic>) update,
  ) async {
    AppLog.instance.trace("lib/services/usage_ledger.dart::UsageLedger._write");
    try {
      await storage.transaction((state) {
        AppLog.instance.trace(
          "lib/services/usage_ledger.dart::UsageLedger._write.closure#1",
        );

        final account = (state['accounts'] as Map)[identity];
        if (account is! Map) return;
        final ledger = account.putIfAbsent('ledger', () {
          AppLog.instance.trace(
            "lib/services/usage_ledger.dart::UsageLedger._write.closure#1.closure#1",
          );
          return <String, dynamic>{};
        });
        if (ledger is Map<String, dynamic>) update(ledger);
      });
    } catch (_) {}
  }

  double _debt(String identity) {
    AppLog.instance.trace("lib/services/usage_ledger.dart::UsageLedger._debt");

    final value = _ledger(identity)['usage_seconds'];
    return value is num && value.isFinite && value >= 0 ? value.toDouble() : 0;
  }

  /// Manual balance lookup. Failures are local-only and return null.
  Future<Quota?> queryQuota(String identity) {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger.queryQuota",
    );
    return _lock(identity).synchronized(() async {
      AppLog.instance.trace(
        "lib/services/usage_ledger.dart::UsageLedger.queryQuota.closure#1",
      );

      try {
        final client = clientFor(identity);
        if (client.identity != identity) return null;
        return await AppLog.instance.runWithErrorScope(() {
          AppLog.instance.trace(
            "lib/services/usage_ledger.dart::UsageLedger.queryQuota.closure#1.closure#1",
          );
          return client.queryQuota();
        }, localOnly: true);
      } catch (_) {
        return null;
      }
    });
  }

  /// Debiting a completed download is best-effort and never blocks it.
  Future<void> debitDownload({
    required String identity,
    required Duration duration,
  }) async {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger.debitDownload",
    );

    if (identity == 'anonymous') return;
    final seconds = (duration.inMilliseconds / 1000).ceil();
    if (seconds < 1 || seconds > _maxSeconds) return;
    try {
      await AppLog.instance.runWithErrorScope(() async {
        AppLog.instance.trace(
          "lib/services/usage_ledger.dart::UsageLedger.debitDownload.closure#1",
        );

        final client = clientFor(identity);
        if (client.identity != identity) return;
        await client.withBalanceChange(() async {
          AppLog.instance.trace(
            "lib/services/usage_ledger.dart::UsageLedger.debitDownload.closure#1.closure#1",
          );
          await client.debitSeconds(seconds);
        });
      }, localOnly: true);
    } catch (_) {}
  }

  Future<void> _sample(String identity) async {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger._sample",
    );

    try {
      final watch = _watch;
      if (watch == null || watch.identity != identity) return;
      _captureElapsed(watch);
      if (watch.unsaved == 0) return;
      final amount = watch.unsaved;
      var persisted = false;
      await _write(identity, (ledger) {
        AppLog.instance.trace(
          "lib/services/usage_ledger.dart::UsageLedger._sample.closure#1",
        );

        final current = ledger['usage_seconds'];
        final total =
            (current is num && current.isFinite && current >= 0
                ? current.toDouble()
                : 0) +
            amount;
        ledger['usage_seconds'] = total;
        persisted = true;
      });
      if (persisted) watch.unsaved -= amount;
    } catch (_) {}
  }

  Future<void> _settle(String identity) async {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger._settle",
    );

    try {
      await _sample(identity);
      var seconds = _debt(identity).floor();
      while (seconds > 0) {
        final amount = seconds > _maxSeconds ? _maxSeconds : seconds;
        final client = clientFor(identity);
        if (client.identity != identity) return;
        await AppLog.instance.runWithErrorScope(() async {
          AppLog.instance.trace(
            "lib/services/usage_ledger.dart::UsageLedger._settle.closure#1",
          );

          await client.withBalanceChange(() async {
            AppLog.instance.trace(
              "lib/services/usage_ledger.dart::UsageLedger._settle.closure#1.closure#1",
            );
            await client.debitSeconds(amount);
          });
        }, localOnly: true);
        await _write(identity, (ledger) {
          AppLog.instance.trace(
            "lib/services/usage_ledger.dart::UsageLedger._settle.closure#2",
          );

          final current = ledger['usage_seconds'];
          final value = current is num && current.isFinite && current >= 0
              ? current.toDouble()
              : 0.0;
          ledger['usage_seconds'] = (value - amount).clamp(0, double.infinity);
        });
        final remaining = _debt(identity).floor();
        if (remaining >= seconds) return;
        seconds = remaining;
      }
    } catch (_) {}
  }

  Future<void> _settleAccount(String identity) async {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger._settleAccount",
    );
    await _lock(identity).synchronized(() async {
      AppLog.instance.trace(
        "lib/services/usage_ledger.dart::UsageLedger._settleAccount.closure#1",
      );
      await _settle(identity);
    });
  }

  /// Starts paused. Only actual playback state events may enable metering.
  Future<void> startWatch({
    required String identity,
    required bool requiresReward,
    bool prepaid = false,
    double speed = 1,
  }) async {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger.startWatch",
    );

    try {
      await _watchChanges.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/usage_ledger.dart::UsageLedger.startWatch.closure#1",
        );

        final validSpeed = speed.isFinite && speed >= 0.5 && speed <= 3
            ? speed
            : 1.0;
        final metered = requiresReward && !prepaid && identity != 'anonymous';
        await _stopWatch(settle: metered);
        if (!metered) return;
        _watch = _Listening(identity, validSpeed, _monotonic());
      });
    } catch (_) {}
  }

  /// No position argument: seeking can never produce billable seconds.
  /// Record device events immediately; periodic saves use [sampleCurrentState].
  void recordPlaybackState({
    required bool playing,
    required bool buffering,
    double? speed,
  }) {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger.recordPlaybackState",
    );

    try {
      final watch = _watch;
      if (watch == null) return;
      _captureElapsed(watch);
      watch.playing = playing && !buffering;
      if (speed != null && speed.isFinite && speed >= 0.5 && speed <= 3) {
        watch.speed = speed;
      }
    } catch (_) {}
  }

  /// Save the latest device state without replacing it with queued UI state.
  Future<void> sampleCurrentState({double? speed}) {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger.sampleCurrentState",
    );

    try {
      if (speed != null && speed.isFinite && speed >= 0.5 && speed <= 3) {
        final watch = _watch;
        if (watch != null) {
          _captureElapsed(watch);
          watch.speed = speed;
        }
      }
      return observe(
        playing: _watch?.playing ?? false,
        buffering: false,
        stateAlreadyRecorded: true,
      );
    } catch (_) {
      return Future<void>.value();
    }
  }

  Future<void> observe({
    required bool playing,
    required bool buffering,
    double? speed,
    bool stateAlreadyRecorded = false,
  }) async {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger.observe",
    );

    try {
      if (!stateAlreadyRecorded) {
        recordPlaybackState(
          playing: playing,
          buffering: buffering,
          speed: speed,
        );
      }
      final observedWatch = _watch;
      await _watchChanges.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/usage_ledger.dart::UsageLedger.observe.closure#1",
        );

        final watch = observedWatch;
        if (watch == null || !identical(watch, _watch)) return;
        await _lock(watch.identity).synchronized(() async {
          AppLog.instance.trace(
            "lib/services/usage_ledger.dart::UsageLedger.observe.closure#1.closure#1",
          );

          await _sample(watch.identity);
          if (!playing ||
              _monotonic() - watch.settledAt >= const Duration(seconds: 120)) {
            watch.settledAt = _monotonic();
            await _settle(watch.identity);
          }
        });
      });
    } catch (_) {}
  }

  void _captureElapsed(_Listening watch) {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger._captureElapsed",
    );

    final now = _monotonic();
    final elapsed = now > watch.sampledAt
        ? (now - watch.sampledAt).inMicroseconds / 1000000
        : 0.0;
    watch.unsaved += watch.playing ? elapsed * watch.speed : 0;
    watch.sampledAt = now;
  }

  /// Restore pauses producers first; the latest unsaved sample stays reachable.
  Future<void> captureForRestore() async {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger.captureForRestore",
    );

    try {
      await _watchChanges.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/usage_ledger.dart::UsageLedger.captureForRestore.closure#1",
        );

        final watch = _watch;
        if (watch == null) return;
        _captureElapsed(watch);
        watch.playing = false;
        await _lock(watch.identity).synchronized(() async {
          AppLog.instance.trace(
            "lib/services/usage_ledger.dart::UsageLedger.captureForRestore.closure#1.closure#1",
          );
          await _sample(watch.identity);
          _watch = null;
        });
      });
    } catch (_) {}
  }

  Future<void> stopWatch() {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger.stopWatch",
    );
    return _watchChanges.synchronized(_stopWatch);
  }

  Future<void> _stopWatch({bool settle = true}) async {
    AppLog.instance.trace(
      "lib/services/usage_ledger.dart::UsageLedger._stopWatch",
    );

    try {
      final watch = _watch;
      if (watch == null) return;
      _captureElapsed(watch);
      watch.playing = false;
      await _lock(watch.identity).synchronized(() async {
        AppLog.instance.trace(
          "lib/services/usage_ledger.dart::UsageLedger._stopWatch.closure#1",
        );

        await _sample(watch.identity);
        if (settle) await _settle(watch.identity);
      });
    } catch (_) {
    } finally {
      _watch = null;
    }
  }

  /// Best-effort settlement for one account or every loaded account.
  Future<void> settle([String? identity]) async {
    AppLog.instance.trace("lib/services/usage_ledger.dart::UsageLedger.settle");

    try {
      if (identity != null) {
        await _settleAccount(identity);
        return;
      }
      final identities = (storage.state['accounts'] as Map).keys
          .cast<String>()
          .toList();
      for (final id in identities) {
        await _settleAccount(id);
      }
    } catch (_) {}
  }
}

class _Listening {
  _Listening(this.identity, this.speed, this.sampledAt)
    : settledAt = sampledAt {
    AppLog.instance.trace("lib/services/usage_ledger.dart::_Listening.new");
  }
  final String identity;
  double speed;
  Duration sampledAt, settledAt;
  bool playing = false;
  double unsaved = 0;
}
