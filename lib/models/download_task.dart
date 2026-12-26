import 'dart:collection';
import 'dart:convert';

import 'xmly_models.dart';
import "../services/app_log.dart";

enum DownloadState {
  queued,
  downloading,
  paused,
  processing,
  completed,
  failed,
  cancelled,
}

/// Only durable task data belongs here. Resolved URLs and HTTP headers stay in memory.
class DownloadTask {
  DownloadTask({
    required this.id,
    required this.accountIdentity,
    required this.track,
    required this.rootDirectory,
    required Map<String, dynamic> settings,
    required this.createdAt,
    this.state = DownloadState.queued,
    this.error,
    this.errorCode,
    this.warning,
    this.actualQuality,
    this.processingFailed = false,
    this.outputMissing = false,
    this.outputDeleted = false,
    this.receivedBytes = 0,
    this.totalBytes,
    this.bytesPerSecond = 0,
    this.finalPath,
    this.attemptedAccounts = const [],
  }) : settings = settings is _SettingsSnapshot
           ? settings
           : _snapshot(settings) {
    AppLog.instance.trace("lib/models/download_task.dart::DownloadTask.new");
  }

  final String id, accountIdentity, rootDirectory;
  final Track track;
  final Map<String, dynamic> settings;
  final DateTime createdAt;
  final DownloadState state;
  final int receivedBytes;
  final int? totalBytes;
  final bool processingFailed, outputMissing, outputDeleted;
  final String? error, warning, actualQuality, finalPath;
  final String? errorCode;
  final double bytesPerSecond;
  final List<String> attemptedAccounts;

  bool get deduplicates {
    AppLog.instance.trace(
      "lib/models/download_task.dart::DownloadTask.deduplicates.get",
    );
    return state != DownloadState.cancelled;
  }

  bool get active {
    AppLog.instance.trace(
      "lib/models/download_task.dart::DownloadTask.active.get",
    );
    return const {
      DownloadState.queued,
      DownloadState.downloading,
      DownloadState.processing,
    }.contains(state);
  }

  static const _keep = Object();
  DownloadTask copyWith({
    Track? track,
    DownloadState? state,
    Map<String, dynamic>? settings,
    String? rootDirectory,
    String? accountIdentity,
    List<String>? attemptedAccounts,
    Object? error = _keep,
    Object? errorCode = _keep,
    int? receivedBytes,
    Object? totalBytes = _keep,
    double? bytesPerSecond,
    Object? finalPath = _keep,
    Object? warning = _keep,
    Object? actualQuality = _keep,
    bool? processingFailed,
    bool? outputMissing,
    bool? outputDeleted,
  }) {
    AppLog.instance.trace(
      "lib/models/download_task.dart::DownloadTask.copyWith",
    );
    return DownloadTask(
      id: id,
      accountIdentity: accountIdentity ?? this.accountIdentity,
      track: track ?? this.track,
      rootDirectory: rootDirectory ?? this.rootDirectory,
      settings: settings ?? this.settings,
      createdAt: createdAt,
      state: state ?? this.state,
      error: identical(error, _keep) ? this.error : error as String?,
      errorCode: identical(errorCode, _keep)
          ? (identical(error, _keep) ? this.errorCode : null)
          : errorCode as String?,
      warning: identical(warning, _keep) ? this.warning : warning as String?,
      actualQuality: identical(actualQuality, _keep)
          ? this.actualQuality
          : actualQuality as String?,
      processingFailed: processingFailed ?? this.processingFailed,
      outputMissing: outputMissing ?? this.outputMissing,
      outputDeleted: outputDeleted ?? this.outputDeleted,
      receivedBytes: receivedBytes ?? this.receivedBytes,
      totalBytes: identical(totalBytes, _keep)
          ? this.totalBytes
          : totalBytes as int?,
      bytesPerSecond: bytesPerSecond ?? this.bytesPerSecond,
      finalPath: identical(finalPath, _keep)
          ? this.finalPath
          : finalPath as String?,
      attemptedAccounts: attemptedAccounts ?? this.attemptedAccounts,
    );
  }

  Map<String, dynamic> toJson() {
    AppLog.instance.trace("lib/models/download_task.dart::DownloadTask.toJson");
    return {
      'id': id,
      'accountIdentity': accountIdentity,
      'track': track.toJson(),
      'rootDirectory': rootDirectory,
      'settings': settings,
      'createdAt': createdAt.toUtc().toIso8601String(),
      'state': state.name,
      'error': error,
      if (errorCode != null) 'errorCode': errorCode,
      'receivedBytes': receivedBytes,
      'totalBytes': totalBytes,
      'warning': warning,
      'actualQuality': actualQuality,
      'processingFailed': processingFailed,
      'outputMissing': outputMissing,
      'outputDeleted': outputDeleted,
      'bytesPerSecond': bytesPerSecond,
      'finalPath': finalPath,
      'attemptedAccounts': attemptedAccounts,
    };
  }

  factory DownloadTask.fromJson(Map<String, dynamic> value) {
    AppLog.instance.trace(
      "lib/models/download_task.dart::DownloadTask.factory:fromJson",
    );

    int integer(String key, [int fallback = 0]) {
      AppLog.instance.trace(
        "lib/models/download_task.dart::DownloadTask.factory:fromJson.integer",
      );

      final number = value[key];
      if (number == null) return fallback;
      if (number is! int || number < 0) throw const FormatException('下载任务数字无效');
      return number;
    }

    final rate = value['bytesPerSecond'] ?? 0;
    if (value['id'] is! String ||
        (value['id'] as String).isEmpty ||
        value['accountIdentity'] is! String ||
        (value['accountIdentity'] as String).isEmpty ||
        value['rootDirectory'] is! String ||
        value['track'] is! Map ||
        value['settings'] is! Map ||
        rate is! num ||
        !rate.isFinite ||
        rate < 0) {
      throw const FormatException('下载任务资料无效');
    }
    try {
      // A state removed by an earlier version cannot keep the queue from loading.
      final state = DownloadState.values.where((item) {
        AppLog.instance.trace(
          "lib/models/download_task.dart::DownloadTask.factory:fromJson.closure#1",
        );
        return item.name == value['state'];
      }).firstOrNull;
      return DownloadTask(
        id: value['id'] as String,
        accountIdentity: value['accountIdentity'] as String,
        track: Track.fromJson(Map<String, dynamic>.from(value['track'] as Map)),
        rootDirectory: value['rootDirectory'] as String,
        settings: Map<String, dynamic>.from(value['settings'] as Map),
        createdAt: DateTime.parse(value['createdAt'] as String),
        state: state ?? DownloadState.paused,
        error: value['error'] as String?,
        errorCode: value['errorCode'] as String?,
        receivedBytes: integer('receivedBytes'),
        warning: value['warning'] as String?,
        actualQuality: value['actualQuality'] as String?,
        processingFailed: value['processingFailed'] as bool? ?? false,
        outputMissing: value['outputMissing'] as bool? ?? false,
        outputDeleted: value['outputDeleted'] as bool? ?? false,
        totalBytes: value['totalBytes'] == null ? null : integer('totalBytes'),
        bytesPerSecond: rate.toDouble(),
        finalPath: value['finalPath'] as String?,
        attemptedAccounts: List<String>.unmodifiable(
          (value['attemptedAccounts'] as List? ?? const []).cast<String>(),
        ),
      );
    } on XmlyException {
      throw const FormatException('下载任务资料无效');
    } on TypeError {
      throw const FormatException('下载任务资料无效');
    } on ArgumentError {
      throw const FormatException('下载任务资料无效');
    }
  }

  static Map<String, dynamic> _snapshot(Map<String, dynamic> settings) {
    AppLog.instance.trace(
      "lib/models/download_task.dart::DownloadTask._snapshot",
    );

    Object? freeze(Object? value) {
      AppLog.instance.trace(
        "lib/models/download_task.dart::DownloadTask._snapshot.freeze",
      );

      if (value is Map) {
        final result = <String, dynamic>{};
        for (final entry in value.entries) {
          if (entry.key is! String ||
              RegExp(
                r'(?:url|uri)$|^(?:headers?|cookie2?|token|device_?id|x-tk|credentials?|password)$',
                caseSensitive: false,
              ).hasMatch(entry.key as String)) {
            throw const FormatException('下载设置不能包含登录信息或媒体地址');
          }
          result[entry.key as String] = freeze(entry.value);
        }
        return Map<String, dynamic>.unmodifiable(result);
      }
      if (value is List) return List<dynamic>.unmodifiable(value.map(freeze));
      if (value == null ||
          value is String ||
          value is bool ||
          (value is num && value.isFinite))
        return value;
      throw const FormatException('下载设置无效');
    }

    // Check encodability at the boundary rather than during a later debit commit.
    jsonEncode(settings);
    return _SettingsSnapshot(freeze(settings) as Map<String, dynamic>);
  }
}

class _SettingsSnapshot extends MapView<String, dynamic> {
  _SettingsSnapshot(Map<String, dynamic> value) : super(value) {
    AppLog.instance.trace(
      "lib/models/download_task.dart::_SettingsSnapshot.new",
    );
  }
}
