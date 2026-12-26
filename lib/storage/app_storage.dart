import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:synchronized/synchronized.dart';
import 'package:uuid/uuid.dart';
import 'package:win32/win32.dart' as win;

import '../services/app_log.dart';

part 'state_journal.dart';

class StorageException implements Exception {
  const StorageException(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() {
    AppLog.instance.trace(
      "lib/storage/app_storage.dart::StorageException.toString",
    );
    return message;
  }
}

/// A single writer owns the OS lock for the complete lifetime of this object.
class AppStorage {
  AppStorage._(this.directory, this._lockFile, this._state) {
    AppLog.instance.trace("lib/storage/app_storage.dart::AppStorage._");
  }

  static const maxStateBytes = 64 * 1024 * 1024;
  static final Set<String> _openDirectories = {};
  final String directory;
  final RandomAccessFile _lockFile;
  final Lock _writes = Lock();
  Map<String, dynamic> _state;
  int _stateBytes = 0;
  late final _StateJournal _journal;
  bool _closed = false;
  bool _lockClosed = false, _lockUnlocked = false;

  Map<String, dynamic> get state {
    AppLog.instance.trace("lib/storage/app_storage.dart::AppStorage.state.get");
    return _state;
  }

  static Future<AppStorage> open(String absoluteDirectory) {
    AppLog.instance.trace("lib/storage/app_storage.dart::AppStorage.open");
    return AppLog.instance.runWithErrorScope(() async {
      AppLog.instance.trace(
        "lib/storage/app_storage.dart::AppStorage.open.closure#1",
      );

      AppLog.instance.write(
        AppLogLevel.info,
        'storage',
        'Opening profile',
        data: {'directory': absoluteDirectory},
      );
      if (!p.isAbsolute(absoluteDirectory)) {
        throw const StorageException('directory', '请选择绝对路径的资料目录');
      }
      final Directory folder;
      String canonical;
      try {
        folder = await Directory(absoluteDirectory).create(recursive: true);
        canonical = p.normalize(await folder.resolveSymbolicLinks());
      } catch (error, stack) {
        AppLog.instance.write(
          AppLogLevel.error,
          'storage',
          'Opening profile failed',
          error: error,
          stackTrace: stack,
          promptUser: true,
        );
        rethrow;
      }
      if (Platform.isWindows) canonical = canonical.toLowerCase();
      if (!_openDirectories.add(canonical)) {
        throw const StorageException('locked', '数据目录已被另一实例使用');
      }
      RandomAccessFile? lock;
      try {
        lock = await File(p.join(canonical, 'state.lock'))
            .open(mode: FileMode.append);
        try {
          await lock.lock(FileLock.exclusive, 0, 1);
        } on FileSystemException catch (error, stack) {
          AppLog.instance.write(
            AppLogLevel.warning,
            'storage',
            'Acquiring profile lock failed',
            error: error,
            stackTrace: stack,
          );
          throw const StorageException('locked', '数据目录已被另一实例使用');
        }
        final file = File(p.join(canonical, 'state.json'));
        Map<String, dynamic> state;
        var checkpoint = 0;
        if (await file.exists()) {
          try {
            final decoded = await _StateJournal.readSnapshot(file);
            state = decoded.$1;
            checkpoint = decoded.$2;
            _validate(state);
          } catch (error, stack) {
            AppLog.instance.write(
              AppLogLevel.error,
              'storage',
              'Reading profile failed',
              error: error,
              stackTrace: stack,
              promptUser: true,
            );
            const replacement = StorageException(
              'corrupt',
              '资料文件损坏，请恢复备份或选择其他资料目录',
            );
            AppLog.instance.linkError(replacement, error);
            throw replacement;
          }
        } else {
          if (await File(p.join(canonical, 'state.backup')).exists()) {
            const error = StorageException(
              'recovery_required',
              '资料提交未完成，请保留资料目录并恢复备份',
            );
            AppLog.instance.write(
              AppLogLevel.error,
              'storage',
              'Profile recovery required',
              error: error,
              stackTrace: StackTrace.current,
              promptUser: true,
            );
            throw error;
          }
          state = {
            'schemaVersion': 1,
            'activeAccountId': null,
            'primaryAccountId': null,
            'settings': <String, dynamic>{},
            'accounts': <String, dynamic>{},
            'downloads': <dynamic>[],
            'library': <String, dynamic>{},
            'officialProgress': <String, dynamic>{},
            'queue': <String, dynamic>{},
          };
        }
        // Only sweep session data while holding the instance lock, before services start.
        for (final name in const ['captcha', 'playback-cache']) {
          final temporary = Directory(p.join(canonical, name));
          try {
            if (await temporary.exists())
              await temporary.delete(recursive: true);
          } on FileSystemException catch (error, stack) {
            AppLog.instance.write(
              AppLogLevel.warning,
              'storage',
              'Removing old session files failed',
              error: error,
              stackTrace: stack,
            );
          }
        }
        final storage = AppStorage._(canonical, lock, state);
        storage._journal = _StateJournal(
          canonical,
          checkpoint,
          await file.exists(),
        );
        try {
          await storage._journal.replay(state);
          _validate(state);
          storage._state = _freezeMap(state);
          storage._stateBytes = utf8.encode(jsonEncode(storage._state)).length;
          if (storage._stateBytes > maxStateBytes) {
            throw const StorageException('too_large', '资料超过大小限制');
          }
        } catch (error, stack) {
          if (error is StorageException) rethrow;
          AppLog.instance.write(
            AppLogLevel.error,
            'storage',
            'Reading profile journal failed',
            error: error,
            stackTrace: stack,
            promptUser: true,
          );
          const replacement = StorageException(
            'corrupt',
            '资料日志损坏，请恢复备份或选择其他资料目录',
          );
          AppLog.instance.linkError(replacement, error);
          throw replacement;
        }
        await storage._journal.removeTemporaryFiles();
        if ((storage.state['settings'] as Map).containsKey(
          'showRequestFailureBanner',
        )) {
          await storage.transaction((next) {
            AppLog.instance.trace(
              "lib/storage/app_storage.dart::AppStorage.open.closure#1.closure#1",
            );

            (next['settings'] as Map).remove('showRequestFailureBanner');
          });
        }
        AppLog.instance.write(AppLogLevel.info, 'storage', 'Profile opened');
        return storage;
      } catch (error, stack) {
        if (!AppLog.instance.errorWasRecorded(error) &&
            !(error is StorageException && error.code == 'locked')) {
          AppLog.instance.write(
            AppLogLevel.error,
            'storage',
            'Opening profile failed',
            error: error,
            stackTrace: stack,
            promptUser: true,
          );
        }
        try {
          await lock?.close();
        } catch (cleanupError, cleanupStack) {
          AppLog.instance.write(
            AppLogLevel.error,
            'storage',
            'Closing profile lock failed',
            error: cleanupError,
            stackTrace: cleanupStack,
            promptUser: true,
          );
        }
        _openDirectories.remove(canonical);
        rethrow;
      }
    });
  }

  Future<void> transaction(void Function(Map<String, dynamic>) update) {
    AppLog.instance.trace(
      "lib/storage/app_storage.dart::AppStorage.transaction",
    );
    return _writes.synchronized(() {
      AppLog.instance.trace(
        "lib/storage/app_storage.dart::AppStorage.transaction.closure#1",
      );
      return AppLog.instance.runWithErrorScope(() async {
        AppLog.instance.trace(
          "lib/storage/app_storage.dart::AppStorage.transaction.closure#1.closure#1",
        );

        if (AppLog.instance.level == AppLogLevel.debug) {
          AppLog.instance.write(
            AppLogLevel.debug,
            'storage',
            'Profile transaction',
            data: {'directory': directory, 'action': update.toString()},
          );
        }
        if (_closed) {
          const error = StorageException('closed', '资料目录已关闭');
          AppLog.instance.write(
            AppLogLevel.error,
            'storage',
            'Writing closed profile',
            error: error,
            stackTrace: StackTrace.current,
            promptUser: true,
          );
          throw error;
        }
        final next = _StateJournal.copy(_state) as Map<String, dynamic>;
        update(next);
        final changes = <List<dynamic>>[];
        late final Map<String, dynamic> frozen;
        late final int nextBytes;
        try {
          if (next.containsKey(_StateJournal.metadataKey)) {
            throw const StorageException('corrupt', '资料包含保留字段');
          }
          _validate(next, previous: _state);
          frozen = _freezeMap(next);
          nextBytes =
              _stateBytes +
              _StateJournal.diff(_state, frozen, const [], changes);
          if (changes.isEmpty) return;
        } catch (error, stack) {
          AppLog.instance.write(
            error is StorageException && error.code == 'secret_in_state'
                ? AppLogLevel.warning
                : AppLogLevel.error,
            'storage',
            'Encoding profile failed',
            error: error,
            stackTrace: stack,
            promptUser:
                !(error is StorageException && error.code == 'secret_in_state'),
          );
          rethrow;
        }
        if (nextBytes > maxStateBytes) {
          throw const StorageException('too_large', '资料超过大小限制，未保存更改');
        }
        try {
          await _journal.commit(frozen, changes);
          _state = frozen;
          _stateBytes = nextBytes;
        } catch (error, stack) {
          if (error is StorageException) rethrow;
          AppLog.instance.write(
            AppLogLevel.error,
            'storage',
            'Writing profile failed',
            error: error,
            stackTrace: stack,
            promptUser: true,
          );
          const replacement = StorageException(
            'write_failed',
            '资料保存失败，原有资料未被替换',
          );
          AppLog.instance.linkError(replacement, error);
          throw replacement;
        }
      });
    });
  }

  Future<void> close() {
    AppLog.instance.trace("lib/storage/app_storage.dart::AppStorage.close");
    return _writes.synchronized(() {
      AppLog.instance.trace(
        "lib/storage/app_storage.dart::AppStorage.close.closure#1",
      );
      return AppLog.instance.runWithErrorScope(() async {
        AppLog.instance.trace(
          "lib/storage/app_storage.dart::AppStorage.close.closure#1.closure#1",
        );

        if (_lockClosed) return;
        _closed = true;
        var unlockFailed = false;
        try {
          if (!_lockUnlocked) {
            await _lockFile.unlock(0, 1);
            _lockUnlocked = true;
          }
        } catch (error, stack) {
          unlockFailed = true;
          AppLog.instance.write(
            AppLogLevel.error,
            'storage',
            'Unlocking profile failed',
            error: error,
            stackTrace: stack,
            promptUser: true,
          );
          rethrow;
        } finally {
          try {
            await _lockFile.close();
            _lockClosed = true;
            _openDirectories.remove(directory);
          } catch (error, stack) {
            AppLog.instance.write(
              AppLogLevel.error,
              'storage',
              'Closing profile failed',
              error: error,
              stackTrace: stack,
              promptUser: true,
            );
            if (!unlockFailed) rethrow;
          }
        }
      });
    });
  }

  static void _validate(
    Map<String, dynamic> value, {
    Map<String, dynamic>? previous,
  }) {
    AppLog.instance.trace("lib/storage/app_storage.dart::AppStorage._validate");

    final root = value is _DraftMap ? value._values : value;
    if (root['schemaVersion'] != 1 ||
        root['settings'] is! Map ||
        root['accounts'] is! Map ||
        root['downloads'] is! List ||
        root['library'] is! Map ||
        (root.containsKey('history') && root['history'] is! Map) ||
        (root.containsKey('officialProgress') &&
            root['officialProgress'] is! Map) ||
        root['queue'] is! Map ||
        (root['activeAccountId'] != null &&
            root['activeAccountId'] is! String) ||
        (root['primaryAccountId'] != null &&
            root['primaryAccountId'] is! String)) {
      throw const StorageException('corrupt', '资料格式无效，未保存更改');
    }
    final cleanup = root['credentialCleanup'];
    if (cleanup != null &&
        (cleanup is! List ||
            cleanup.any((key) {
              // Trace-exempt hot path: one invocation per cleanup entry.
              return key is! String;
            }))) {
      throw const StorageException('corrupt', '凭据清理记录格式无效');
    }
    void inspect(Object? node, Object? before) {
      // Trace-exempt hot path: unchanged frozen subtrees were already validated.
      if (identical(node, before)) return;
      if (node is _DraftMap) node = node._values;
      if (node is _DraftList) node = node._values;
      if (node is Map) {
        for (final entry in node.entries) {
          if (entry.key is! String ||
              const {
                'token',
                'device_id',
                'deviceId',
                'cookie',
                'cookie2',
                'x-tk',
                'headers',
                'password',
                'verificationCode',
              }.contains(entry.key)) {
            throw const StorageException('secret_in_state', '登录秘密不能写入资料文件');
          }
          inspect(entry.value, before is Map ? before[entry.key] : null);
        }
      } else if (node is List) {
        for (var i = 0; i < node.length; i++) {
          inspect(
            node[i],
            before is List && i < before.length ? before[i] : null,
          );
        }
      } else if (node is num && !node.isFinite) {
        throw const StorageException('corrupt', '资料包含无效数字');
      }
    }

    inspect(value, previous);
    // Accept legacy libraries, but never retain their local favorites.
    final libraries = root['library'] as Map;
    final entries = libraries is _DraftMap ? libraries._values : libraries;
    for (final entry in entries.entries) {
      final library = entry.value;
      if (library is Map && library.containsKey('favorites')) {
        (((value['library'] as Map)[entry.key]) as Map).remove('favorites');
      }
    }
    // Keep the cloud-report outbox, not the legacy local history/read model.
    final history = value.remove('history') as Map?;
    if (history == null && root.containsKey('officialProgress')) return;
    final progress = value.putIfAbsent('officialProgress', () {
      AppLog.instance.trace(
        "lib/storage/app_storage.dart::AppStorage._validate.closure#2",
      );
      return <String, dynamic>{};
    }) as Map;
    for (final entry in history?.entries ?? const <MapEntry>[]) {
      final pending = entry.value is Map ? entry.value['pending'] : null;
      if (pending is! Map) continue;
      final current = progress.putIfAbsent(entry.key, () {
        // Trace-exempt hot path: one invocation per legacy progress entry.
        return <String, dynamic>{};
      }) as Map;
      for (final report in pending.entries) {
        current.putIfAbsent(report.key, () {
          // Trace-exempt hot path: one invocation per pending report.
          return report.value;
        });
      }
    }
  }

  static Map<String, dynamic> _freezeMap(Map<String, dynamic> value) {
    // Trace-exempt hot path: recursive freezing is covered by operation traces.
    final source = value is _DraftMap ? value._values : value;
    final base = value is _DraftMap ? value._base : null;
    final result = <String, dynamic>{};
    var unchanged = base != null && base.length == source.length;
    final keys = base?.keys.iterator;
    for (final entry in source.entries) {
      final item = base != null && identical(entry.value, base[entry.key])
          ? entry.value
          : _freeze(entry.value);
      result[entry.key] = item;
      if (keys != null &&
          (!keys.moveNext() ||
              keys.current != entry.key ||
              !identical(item, base![entry.key]))) {
        unchanged = false;
      }
    }
    return unchanged ? base! : Map.unmodifiable(result);
  }

  static Object? _freeze(Object? value) {
    // Trace-exempt hot path: one invocation per persisted value.
    if (value is Map<String, dynamic>) return _freezeMap(value);
    if (value is _DraftList) {
      final result = <dynamic>[];
      var unchanged = value._base.length == value._values.length;
      for (var i = 0; i < value._values.length; i++) {
        final item =
            i < value._base.length &&
                identical(value._values[i], value._base[i])
            ? value._values[i]
            : _freeze(value._values[i]);
        result.add(item);
        if (i >= value._base.length || !identical(item, value._base[i])) {
          unchanged = false;
        }
      }
      return unchanged ? value._base : List.unmodifiable(result);
    }
    if (value is Map) {
      return Map<String, dynamic>.unmodifiable({
        for (final entry in value.entries)
          entry.key as String: _freeze(entry.value),
      });
    }
    return value is List ? List.unmodifiable(value.map(_freeze)) : value;
  }

  static Future<void> _replaceFile(String temporary, String destination) async {
    AppLog.instance.trace(
      "lib/storage/app_storage.dart::AppStorage._replaceFile",
    );

    if (!Platform.isWindows) {
      await File(temporary).rename(destination);
      return;
    }
    _WindowsAtomic.replace(temporary, destination);
  }
}

/// win32 6.4 MoveFileEx returns Win32Result<bool>; ReplaceFileW is not exported
/// by that package, so only that missing call has a local FFI declaration.
class _WindowsAtomic {
  static final _replace = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<
        Int32 Function(
          Pointer<Utf16>,
          Pointer<Utf16>,
          Pointer<Utf16>,
          Uint32,
          Pointer<Void>,
          Pointer<Void>,
        ),
        int Function(
          Pointer<Utf16>,
          Pointer<Utf16>,
          Pointer<Utf16>,
          int,
          Pointer<Void>,
          Pointer<Void>,
        )
      >('ReplaceFileW');

  static String _longPath(String value) {
    AppLog.instance.trace(
      "lib/storage/app_storage.dart::_WindowsAtomic._longPath",
    );
    return value.startsWith(r'\\?\')
        ? value
        : value.startsWith(r'\\')
        ? '${r'\\?\UNC\'}${value.substring(2)}'
        : '${r'\\?\'}$value';
  }

  static void replace(String temporary, String destination) {
    AppLog.instance.trace(
      "lib/storage/app_storage.dart::_WindowsAtomic.replace",
    );

    using((arena) {
      AppLog.instance.trace(
        "lib/storage/app_storage.dart::_WindowsAtomic.replace.closure#1",
      );

      final source = _longPath(temporary).toNativeUtf16(allocator: arena);
      final target = _longPath(destination).toNativeUtf16(allocator: arena);
      if (!File(destination).existsSync()) {
        final moved = win.MoveFileEx(
          win.PCWSTR(source),
          win.PCWSTR(target),
          win.MOVEFILE_WRITE_THROUGH,
        );
        if (!moved.value) {
          final error = FileSystemException(
            'MoveFileEx failed',
            destination,
            OSError('Windows error', win.GetLastError().toInt()),
          );
          AppLog.instance.write(
            AppLogLevel.error,
            'storage',
            'Replacing profile failed',
            error: error,
            stackTrace: StackTrace.current,
            promptUser: true,
          );
          const replacement = StorageException(
            'write_failed',
            '资料保存失败，原有资料未被替换',
          );
          AppLog.instance.linkError(replacement, error);
          throw replacement;
        }
        return;
      }
      final backupPath = p.join(p.dirname(destination), 'state.backup');
      // Keep an old backup until replacement succeeds. The API requires the
      // backup name to be available; it is never our only live state here.
      final backupFile = File(backupPath);
      if (backupFile.existsSync()) backupFile.deleteSync();
      final backup = _longPath(backupPath).toNativeUtf16(allocator: arena);
      win.GetLastError();
      final result = _replace(target, source, backup, 0, nullptr, nullptr);
      final error = win.GetLastError();
      if (result == 0) {
        final original = FileSystemException(
          'ReplaceFileW failed',
          destination,
          OSError('Windows error', error.toInt()),
        );
        AppLog.instance.write(
          AppLogLevel.error,
          'storage',
          'Replacing profile failed',
          error: original,
          stackTrace: StackTrace.current,
          promptUser: true,
        );
        // 1176/1177 may move the old file. Supplying a backup lets us restore it.
        if (!File(destination).existsSync() && backupFile.existsSync()) {
          final restored = win.MoveFileEx(
            win.PCWSTR(backup),
            win.PCWSTR(target),
            win.MOVEFILE_WRITE_THROUGH,
          );
          if (!restored.value) {
            final recoveryError = FileSystemException(
              'MoveFileEx recovery failed',
              destination,
              OSError('Windows error', win.GetLastError().toInt()),
            );
            AppLog.instance.write(
              AppLogLevel.error,
              'storage',
              'Recovering profile failed',
              error: recoveryError,
              stackTrace: StackTrace.current,
              promptUser: true,
            );
            const replacement = StorageException(
              'recovery_required',
              '资料恢复失败，请保留资料目录和备份',
            );
            AppLog.instance.linkError(replacement, recoveryError);
            throw replacement;
          }
        }
        final replacement = StorageException(
          'write_failed',
          '资料保存失败（${error.toInt()}），原有资料未被替换',
        );
        AppLog.instance.linkError(replacement, original);
        throw replacement;
      }
      try {
        if (backupFile.existsSync()) backupFile.deleteSync();
      } on FileSystemException catch (error, stack) {
        AppLog.instance.write(
          AppLogLevel.warning,
          'storage',
          'Removing committed profile backup failed',
          error: error,
          stackTrace: stack,
        );
      }
    });
  }
}
