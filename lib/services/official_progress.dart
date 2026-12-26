// SPDX-License-Identifier: AGPL-3.0-or-later
// Port of xmly/progress.py. Never uses listening-time debit or reward issuance.
import 'dart:async';
import 'dart:convert';

import 'package:synchronized/synchronized.dart';

import '../api/xmly_client.dart';
import '../api/xmly_history.dart';
import '../models/xmly_models.dart';
import 'app_log.dart';

class _Session {
  _Session(this.identity, this.track, this.started) {
    AppLog.instance.trace("lib/services/official_progress.dart::_Session.new");
  }
  final String identity;
  final Track track;
  final int started;
  (double, int)? recorded;
}

class _SyncState {
  Duration lastSent = const Duration(seconds: -30);
  Duration retryAt = Duration.zero;
  int failures = 0;
  int lastSyncedAt = 0;
  String error = '';
}

/// Coalesces only actual playback observations, one newest record per album.
/// readPending/savePending must address the specified account's persistent map.
/// Automatic sync is disabled until the caller supplies an enabled consent flag.
class OfficialProgress {
  OfficialProgress({
    required XmlyClient? Function() client,
    required Map<String, dynamic> Function(String identity) readPending,
    required Future<void> Function(String identity, Map<String, dynamic>)
    savePending,
    bool Function()? enabled,
    DateTime Function()? clock,
    Duration Function()? monotonic,
  }) : _client = client,
       _readPending = readPending,
       _savePending = savePending,
       _enabled =
           enabled ??
           (() {
             AppLog.instance.trace(
               "lib/services/official_progress.dart::OfficialProgress.new.closure#1",
             );
             return false;
           }),
       _clock = clock ?? DateTime.now {
    AppLog.instance.trace(
      "lib/services/official_progress.dart::OfficialProgress.new",
    );

    final watch = Stopwatch()..start();
    _monotonic =
        monotonic ??
        (() {
          AppLog.instance.trace(
            "lib/services/official_progress.dart::OfficialProgress.new.closure#2",
          );
          return watch.elapsed;
        });
  }

  final XmlyClient? Function() _client;
  final Map<String, dynamic> Function(String identity) _readPending;
  final Future<void> Function(String identity, Map<String, dynamic>)
  _savePending;
  final bool Function() _enabled;
  final DateTime Function() _clock;
  late final Duration Function() _monotonic;
  final _stateLock = Lock(), _flushLock = Lock();
  final Map<String, _Session> _sessions = {};
  final Map<String, (double, int)> _observed = {};
  Future<void>? _running;
  Timer? _retryTimer;
  final Map<String, _SyncState> _syncStates = {};
  bool _closing = false;

  _SyncState _syncState(String identity) {
    AppLog.instance.trace(
      "lib/services/official_progress.dart::OfficialProgress._syncState",
    );
    return _syncStates.putIfAbsent(identity, _SyncState.new);
  }

  bool _recordFailure(Object error, StackTrace stack) {
    AppLog.instance.trace(
      "lib/services/official_progress.dart::OfficialProgress._recordFailure",
    );

    if (error is XmlyException &&
        const {
          'history_unavailable',
          'history_interrupted',
          'login_required',
          'login_expired',
          'confirmation_required',
          'usage_uncertain',
          'insufficient_quota',
          'cancelled',
          'client_closed',
        }.contains(error.code))
      return false;
    if (!AppLog.instance.errorWasRecorded(error)) {
      AppLog.instance.write(
        AppLogLevel.error,
        'history',
        'Playback progress synchronization failed',
        error: error,
        stackTrace: stack,
        promptUser: true,
      );
    }
    return AppLog.instance.errorWasRecorded(error);
  }

  static Map<String, dynamic> _copy(Map<String, dynamic> value) {
    AppLog.instance.trace(
      "lib/services/official_progress.dart::OfficialProgress._copy",
    );
    return jsonDecode(jsonEncode(value)) as Map<String, dynamic>;
  }

  void start(String device, Track track, String identity) {
    AppLog.instance.trace(
      "lib/services/official_progress.dart::OfficialProgress.start",
    );

    if (_closing) return;
    _sessions[device] = _Session(
      identity,
      track,
      _clock().millisecondsSinceEpoch,
    );
    _observed.remove(device);
  }

  Future<void> observe(
    String device,
    double position, {
    bool terminal = false,
    bool actual = false,
  }) async {
    AppLog.instance.trace(
      "lib/services/official_progress.dart::OfficialProgress.observe",
    );

    if (!position.isFinite || position < 0 || position > 2147483647) {
      throw ArgumentError('播放位置无效');
    }
    final session = _sessions[device];
    final client = _client();
    if (session == null || client == null || _closing) return;
    if (session.identity != client.identity) {
      _sessions.remove(device);
      _observed.remove(device);
      return;
    }
    if (actual) {
      final now = _clock().millisecondsSinceEpoch;
      _observed[device] = (
        position,
        now < session.started ? session.started : now,
      );
    }
    final observed = _observed[device];
    if (observed == null || observed.$2 <= session.started || !_enabled()) {
      if (terminal) {
        _sessions.remove(device);
        _observed.remove(device);
      }
      return;
    }
    final track = session.track;
    final album = track.albumId.isNotEmpty
        ? track.albumId
        : '${track.raw['album_id'] ?? track.raw['albumId'] ?? ''}';
    final key = album.isEmpty ? track.id : album;
    await _stateLock.synchronized(() async {
      AppLog.instance.trace(
        "lib/services/official_progress.dart::OfficialProgress.observe.closure#1",
      );

      final pending = _copy(_readPending(session.identity));
      if (!pending.containsKey(key) && pending.length >= 256) {
        _syncState(session.identity).error = '待同步进度已达上限，请连接网络后重试';
        return;
      }
      final previous = pending[key];
      if (previous is Map &&
          previous['ended_at_ms'] is int &&
          (previous['ended_at_ms'] as int) > observed.$2)
        return;
      final sameObservation =
          previous is Map &&
          previous['identity'] == session.identity &&
          previous['track'] is Map &&
          (previous['track'] as Map)['id'] == track.id &&
          previous['position'] == observed.$1 &&
          previous['started_at_ms'] == session.started &&
          previous['ended_at_ms'] == observed.$2;
      // Pause/buffer cannot replay an ambiguous POST or recreate an ACKed record.
      // Keep in-flight snapshots unchanged so their ACK can still remove them.
      if (!actual && !sameObservation) return;
      if (sameObservation) {
        if (previous['attempted'] == true ||
            previous['terminal'] == true ||
            !terminal)
          return;
        pending[key] = {...previous, 'terminal': true};
        await _savePending(session.identity, pending);
        return;
      }
      if (session.recorded == observed) return;
      final safeTrack = track.toJson();
      safeTrack['raw'] = {
        'album_id': album,
        if (track.raw.containsKey('direction'))
          'direction': track.raw['direction'],
      };
      pending[key] = {
        'identity': session.identity,
        'track': safeTrack,
        'position': observed.$1,
        'started_at_ms': session.started,
        'ended_at_ms': observed.$2,
        'terminal': terminal,
        'attempted': false,
      };
      // Durable before any history POST; account switching cannot lose records.
      await _savePending(session.identity, pending);
      session.recorded = observed;
    });
    if (terminal) {
      _sessions.remove(device);
      _observed.remove(device);
    }
    if (terminal ||
        _monotonic() - _syncState(session.identity).lastSent >=
            const Duration(seconds: 30))
      schedule();
  }

  void schedule() {
    AppLog.instance.trace(
      "lib/services/official_progress.dart::OfficialProgress.schedule",
    );

    if (_closing || !_enabled() || _running != null) return;
    final client = _client();
    if (client == null) return;
    final state = _syncState(client.identity);
    if (_monotonic() < state.retryAt) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    _running = AppLog.instance
        .runWithErrorScope(() {
          AppLog.instance.trace(
            "lib/services/official_progress.dart::OfficialProgress.schedule.closure#1",
          );
          return flush().catchError((Object error, StackTrace stack) {
            AppLog.instance.trace(
              "lib/services/official_progress.dart::OfficialProgress.schedule.closure#1.closure#1",
            );

            _recordFailure(error, stack);
            state.error = '进度保存或同步失败，已保留待同步云进度';
          });
        })
        .whenComplete(() {
          AppLog.instance.trace(
            "lib/services/official_progress.dart::OfficialProgress.schedule.closure#2",
          );

          _running = null;
          final client = _client();
          if (_closing || !_enabled() || client == null) return;
          final state = _syncState(client.identity);
          if (_monotonic() < state.retryAt) {
            final retryable = _readPending(client.identity).values
                .whereType<Map>()
                .any((entry) {
                  AppLog.instance.trace(
                    'lib/services/official_progress.dart::OfficialProgress.schedule.closure#2.closure#1',
                  );
                  return entry['identity'] == client.identity &&
                      entry['attempted'] != true;
                });
            if (retryable) {
              _retryTimer?.cancel();
              _retryTimer = Timer(state.retryAt - _monotonic(), () {
                AppLog.instance.trace(
                  'lib/services/official_progress.dart::OfficialProgress.schedule.closure#2.closure#2',
                );
                _retryTimer = null;
                schedule();
              });
            }
            return;
          }
          if (state.error.isNotEmpty) return;
          final eligible = _readPending(client.identity).values
              .whereType<Map>()
              .any((entry) {
                AppLog.instance.trace(
                  'lib/services/official_progress.dart::OfficialProgress.schedule.closure#2.closure#3',
                );
                return entry['identity'] == client.identity &&
                    entry['attempted'] != true &&
                    (entry['terminal'] == true ||
                        _monotonic() - state.lastSent >=
                            const Duration(seconds: 30));
              });
          if (eligible) schedule();
        });
  }

  Map<String, dynamic> snapshot() {
    AppLog.instance.trace(
      "lib/services/official_progress.dart::OfficialProgress.snapshot",
    );

    final client = _client();
    final pending = client == null ? 0 : _readPending(client.identity).length;
    final state = client == null ? null : _syncState(client.identity);
    return {
      'status': _running != null
          ? 'syncing'
          : state?.error.isNotEmpty == true
          ? 'failed'
          : pending > 0
          ? 'pending'
          : 'synced',
      'pending': pending,
      'error': state?.error ?? '',
      'last_synced_at': state?.lastSyncedAt ?? 0,
      'enabled': _enabled(),
    };
  }

  /// Possibly delivered writes are never replayed by observation or restart.
  /// Only an explicit retry=true permits re-submission after a POST attempt.
  Future<void> flush({bool retry = false}) {
    AppLog.instance.trace(
      "lib/services/official_progress.dart::OfficialProgress.flush",
    );
    return AppLog.instance.runWithErrorScope(() {
      AppLog.instance.trace(
        "lib/services/official_progress.dart::OfficialProgress.flush.closure#1",
      );
      return _flushLock.synchronized(() async {
        AppLog.instance.trace(
          "lib/services/official_progress.dart::OfficialProgress.flush.closure#1.closure#1",
        );

        final client = _client();
        if (client == null || !_enabled()) {
          if (retry) {
            throw const XmlyException('history_unavailable', '请先登录并开启历史同步');
          }
          return;
        }
        bool sameClient() {
          AppLog.instance.trace(
            "lib/services/official_progress.dart::OfficialProgress.flush.closure#1.closure#1.sameClient",
          );
          return identical(client, _client());
        }

        bool active() {
          AppLog.instance.trace(
            "lib/services/official_progress.dart::OfficialProgress.flush.closure#1.closure#1.active",
          );
          return _enabled() && sameClient();
        }

        final identity = client.identity;
        final state = _syncState(identity);
        if (!retry && _monotonic() < state.retryAt) return;
        final history = XmlyHistory(client, clock: _clock);
        state.lastSent = _monotonic();
        final pending = _copy(_readPending(identity));
        var failed = false, unconfirmed = false;
        Object? recordedFailure;
        for (final key in pending.keys) {
          if (!active()) break;
          final raw = pending[key];
          if (raw is! Map<String, dynamic> || raw['identity'] != identity) {
            failed = true;
            state.error = '待同步云进度格式无效，已保留记录';
            continue;
          }
          if (!retry && raw['attempted'] == true) continue;
          var entry = _copy(raw);
          try {
            // Read-only preflight failures leave this snapshot retryable.
            final track = Track.fromJson(
              entry['track'] as Map<String, dynamic>,
            );
            final position = (entry['position'] as num).toDouble();
            final started = entry['started_at_ms'] as int;
            final ended = entry['ended_at_ms'] as int;
            final album = track.albumId.isNotEmpty
                ? track.albumId
                : '${track.raw['album_id'] ?? ''}';
            if (album.isEmpty) {
              failed = true;
              state.error = '部分声音缺少专辑信息，已保留待同步记录；其他进度继续同步';
              continue;
            }
            final official = await history.progress(albumId: album);
            if (!active()) break;
            if (official != null &&
                (official['updated_at'] as num) * 1000 > ended) {
              await _removeIfUnchanged(identity, key, entry);
              state.failures = 0;
              state.retryAt = Duration.zero;
              continue;
            }
            final marked = await _stateLock.synchronized(() async {
              AppLog.instance.trace(
                "lib/services/official_progress.dart::OfficialProgress.flush.closure#1.closure#1.closure#1",
              );

              if (!active()) return false;
              final current = _copy(_readPending(identity));
              if (jsonEncode(current[key]) != jsonEncode(entry)) return false;
              entry = {...entry, 'attempted': true};
              current[key] = entry;
              await _savePending(identity, current);
              return true;
            });
            if (!active()) break;
            if (!marked) continue;
            await history.sync(track, position, started, ended);
            // Revoking consent blocks new writes, not cleanup of an existing ACK.
            if (!sameClient()) break;
            await _removeIfUnchanged(identity, key, entry);
            state.lastSyncedAt = ended;
            state.failures = 0;
            state.retryAt = Duration.zero;
          } on Exception catch (error, stack) {
            if (_recordFailure(error, stack)) recordedFailure = error;
            // Preserve the original absolute wall-clock bounds and pending record.
            failed = true;
            unconfirmed |=
                error is XmlyException && error.code == 'history_unconfirmed';
            state.error = '收听进度同步失败，已保留待同步云进度';
            if (error is XmlyException &&
                const {
                  'network',
                  'uncertain',
                  'rate_limited',
                  'history_unconfirmed',
                }.contains(error.code)) {
              // Back off the account, not the snapshot replaced by playback.
              // A fresh observation may send later; an attempted POST stays blocked.
              if (state.failures < 6) state.failures++;
              var delay = Duration(
                minutes: (1 << (state.failures - 1)).clamp(1, 30),
              );
              if (error.retryAfter != null && error.retryAfter! > delay) {
                delay = error.retryAfter!;
              }
              state.retryAt = _monotonic() + delay;
              break;
            }
          } on TypeError catch (error, stack) {
            if (_recordFailure(error, stack)) recordedFailure = error;
            failed = true;
            state.error = '待同步云进度格式无效，已保留记录';
          } on ArgumentError catch (error, stack) {
            if (_recordFailure(error, stack)) recordedFailure = error;
            failed = true;
            state.error = '待同步声音或进度信息无效，已保留记录；其他进度继续同步';
          }
        }
        if (sameClient() && _readPending(identity).isEmpty) state.error = '';
        if (!active()) {
          if (retry) {
            throw const XmlyException(
              'history_interrupted',
              '账号或同步设置已变更，请重新操作',
            );
          }
          return;
        }
        if (retry && failed) {
          final failure = XmlyException(
            unconfirmed ? 'history_unconfirmed' : 'history_sync_failed',
            '历史同步失败，进度已保留',
          );
          if (recordedFailure != null) {
            AppLog.instance.linkError(failure, recordedFailure);
          }
          throw failure;
        }
      });
    });
  }

  Future<void> _removeIfUnchanged(
    String identity,
    String key,
    Map<String, dynamic> entry,
  ) {
    AppLog.instance.trace(
      "lib/services/official_progress.dart::OfficialProgress._removeIfUnchanged",
    );
    return _stateLock.synchronized(() async {
      AppLog.instance.trace(
        "lib/services/official_progress.dart::OfficialProgress._removeIfUnchanged.closure#1",
      );

      final pending = _copy(_readPending(identity));
      if (jsonEncode(pending[key]) != jsonEncode(entry)) return;
      pending.remove(key);
      await _savePending(identity, pending);
    });
  }

  Future<void> close() async {
    AppLog.instance.trace(
      "lib/services/official_progress.dart::OfficialProgress.close",
    );

    _closing = true;
    _retryTimer?.cancel();
    await _running;
    await flush();
    _sessions.clear();
    _observed.clear();
  }
}
