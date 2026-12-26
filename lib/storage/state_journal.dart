part of 'app_storage.dart';

/// The snapshot is a checkpoint; only flushed, checked journal frames commit.
/// A checkpoint is installed before retiring any of its journal records.
class _StateJournal {
  _StateJournal(this.directory, this.revision, this.hasSnapshot)
    : _needsCheckpoint = hasSnapshot && revision == 0 {
    AppLog.instance.trace('lib/storage/state_journal.dart::_StateJournal.new');
  }

  static const metadataKey = '_xmplusStorage';
  static const maxJournalBytes = 8 * 1024 * 1024;
  static const maxJournalRecords = 4096;
  // Length, payload hash, header hash, newline. Check the header before using
  // its length, so a damaged length cannot masquerade as an incomplete append.
  static const headerBytes = 137;
  final String directory;
  int revision;
  bool hasSnapshot;
  bool _needsCheckpoint;
  int _length = 0, _records = 0;
  bool _failed = false;
  bool _retirementPending = false;
  int _checkpointRetryBytes = 0, _checkpointRetryRecords = 0;

  static Future<(Map<String, dynamic>, int)> readSnapshot(File file) async {
    AppLog.instance.trace(
      'lib/storage/state_journal.dart::_StateJournal.readSnapshot',
    );
    final length = await file.length();
    if (length > AppStorage.maxStateBytes + 1024) {
      throw const FormatException('Snapshot too large');
    }
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map<String, dynamic>)
      throw const FormatException('Snapshot root');
    final metadata = decoded.remove(metadataKey);
    if (metadata == null) {
      if (length > AppStorage.maxStateBytes)
        throw const FormatException('Snapshot too large');
      return (decoded, 0);
    }
    if (metadata is! Map ||
        metadata['format'] != 1 ||
        metadata['revision'] is! int ||
        (metadata['revision'] as int) < 1 ||
        metadata['sha256'] !=
            sha256.convert(utf8.encode(jsonEncode(decoded))).toString()) {
      throw const FormatException('Snapshot checkpoint');
    }
    return (decoded, metadata['revision'] as int);
  }

  Future<void> replay(Map<String, dynamic> state) async {
    AppLog.instance.trace(
      'lib/storage/state_journal.dart::_StateJournal.replay',
    );
    final file = File(p.join(directory, 'state.journal'));
    if (!await file.exists()) return;
    final input = await file.open(mode: FileMode.append);
    try {
      final length = await input.length();
      if (!hasSnapshot && length != 0)
        throw const FormatException('Missing snapshot');
      var offset = 0;
      int? previous;
      final checkpoint = revision;
      while (offset < length) {
        await input.setPosition(offset);
        if (length - offset < headerBytes) break;
        final header = await input.read(headerBytes);
        final prefix = header.sublist(0, 72);
        if (header[136] != 10 ||
            ascii.decode(header.sublist(72, 136)) !=
                sha256.convert(prefix).toString()) {
          throw const FormatException('Journal header checksum');
        }
        final size = int.parse(ascii.decode(header.sublist(0, 8)), radix: 16);
        if (size < 1 || size > AppStorage.maxStateBytes * 2) {
          throw const FormatException('Journal frame size');
        }
        if (length - offset - headerBytes < size + 1) break;
        final bytes = await input.read(size);
        if (await input.readByte() != 10 ||
            sha256.convert(bytes).toString() !=
                ascii.decode(header.sublist(8, 72))) {
          throw const FormatException('Journal payload checksum');
        }
        final record = jsonDecode(utf8.decode(bytes));
        if (record is! List ||
            record.length != 2 ||
            record[0] is! int ||
            record[1] is! List ||
            record[0] < 1 ||
            (previous != null &&
                record[0] != previous + 1 &&
                !(previous <= checkpoint && record[0] == checkpoint + 1))) {
          throw const FormatException('Journal revision');
        }
        final nextRevision = record[0] as int;
        if (nextRevision > revision) {
          if (nextRevision != revision + 1)
            throw const FormatException('Journal gap');
          apply(state, record[1] as List);
          revision = nextRevision;
        }
        previous = nextRevision;
        offset += headerBytes + size + 1;
        _records++;
      }
      // Only a short final frame is uncommitted. Fully present invalid frames
      // fail closed, including frames already covered by a checkpoint.
      if (offset != length) {
        await input.truncate(offset);
        await input.flush();
      }
      _length = offset;
    } finally {
      await input.close();
    }
  }

  Future<void> commit(
    Map<String, dynamic> next,
    List<List<dynamic>> changes,
  ) async {
    AppLog.instance.trace(
      'lib/storage/state_journal.dart::_StateJournal.commit',
    );
    if (_failed)
      throw const StorageException('recovery_required', '资料写入状态不确定，请重新打开资料目录');
    final nextRevision = revision + 1;
    final payload = utf8.encode(jsonEncode([nextRevision, changes]));
    final prefix = ascii.encode(
      '${payload.length.toRadixString(16).padLeft(8, '0')}${sha256.convert(payload)}',
    );
    final frame = BytesBuilder(copy: false)
      ..add(prefix)
      ..add(ascii.encode('${sha256.convert(prefix)}\n'))
      ..add(payload)
      ..addByte(10);
    final journalFile = File(p.join(directory, 'state.journal'));
    if (_retirementPending) {
      try {
        await _retireJournal();
      } catch (_) {
        // Only covered records may be retired. Once a new frame is appended,
        // wait until the next normal checkpoint before trying cleanup again.
        _length = await journalFile.length();
        _retirementPending = false;
      }
    }
    if (!hasSnapshot ||
        revision == 0 ||
        _needsCheckpoint ||
        _length + frame.length > maxJournalBytes + _checkpointRetryBytes ||
        _records >= maxJournalRecords + _checkpointRetryRecords) {
      await _checkpoint(next, utf8.encode(jsonEncode(next)), nextRevision);
      return;
    }
    final output = await journalFile.open(mode: FileMode.append);
    try {
      if (await output.length() != _length)
        throw const FormatException('Journal changed while locked');
      try {
        await output.writeFrom(frame.takeBytes());
        await output.flush();
      } catch (error, stack) {
        try {
          await output.truncate(_length);
          await output.flush();
        } catch (rollbackError, rollbackStack) {
          _failed = true;
          AppLog.instance.write(
            AppLogLevel.error,
            'storage',
            'Rolling back profile journal failed',
            error: rollbackError,
            stackTrace: rollbackStack,
            promptUser: true,
          );
          Error.throwWithStackTrace(
            const StorageException(
              'recovery_required',
              '资料提交回滚失败，请保留资料目录并重新打开',
            ),
            stack,
          );
        }
        Error.throwWithStackTrace(error, stack);
      }
      // Flush is the commit point. A close error cannot undo a durable frame.
      revision = nextRevision;
      _length += headerBytes + payload.length + 1;
      _records++;
    } finally {
      try {
        await output.close();
      } catch (error, stack) {
        AppLog.instance.write(
          AppLogLevel.warning,
          'storage',
          'Closing profile journal failed',
          error: error,
          stackTrace: stack,
        );
      }
    }
  }

  Future<void> _checkpoint(
    Map<String, dynamic> next,
    List<int> bytes,
    int nextRevision,
  ) async {
    AppLog.instance.trace(
      'lib/storage/state_journal.dart::_StateJournal._checkpoint',
    );
    final temporary = File(p.join(directory, 'state.${const Uuid().v4()}.tmp'));
    final metadata = jsonEncode({
      'format': 1,
      'revision': nextRevision,
      'sha256': sha256.convert(bytes).toString(),
    });
    try {
      final output = await temporary.open(mode: FileMode.writeOnly);
      try {
        // Reuse the already encoded state rather than encode/copy it again.
        await output.writeFrom(bytes, 0, bytes.length - 1);
        await output.writeFrom(utf8.encode(',"$metadataKey":$metadata}'));
        await output.flush();
      } finally {
        await output.close();
      }
      await AppStorage._replaceFile(
        temporary.path,
        p.join(directory, 'state.json'),
      );
      revision = nextRevision;
      hasSnapshot = true;
      _needsCheckpoint = false;
      if (_length == 0) return;
      // A checkpoint is durable even if retiring its covered journal fails.
      _retirementPending = true;
      try {
        await _retireJournal();
      } catch (error, stack) {
        AppLog.instance.write(
          AppLogLevel.warning,
          'storage',
          'Retiring checkpointed profile journal failed',
          error: error,
          stackTrace: stack,
        );
        try {
          _length = await File(p.join(directory, 'state.journal')).length();
          _checkpointRetryBytes = _length;
          _checkpointRetryRecords = _records;
          // Keep at most two normal journal intervals if cleanup remains
          // unavailable. The current checkpoint is already durable; require
          // reopening before accepting further writes rather than growing
          // the journal or rewriting the full snapshot on every transaction.
          if (_length >= maxJournalBytes * 2 ||
              _records >= maxJournalRecords * 2) {
            _failed = true;
          }
        } catch (_) {
          _failed = true;
        }
      }
    } finally {
      try {
        if (await temporary.exists()) await temporary.delete();
      } catch (error, stack) {
        AppLog.instance.write(
          AppLogLevel.warning,
          'storage',
          'Removing profile temporary file failed',
          error: error,
          stackTrace: stack,
        );
      }
    }
  }

  Future<void> _retireJournal() async {
    AppLog.instance.trace(
      'lib/storage/state_journal.dart::_StateJournal._retireJournal',
    );
    final journal = await File(p.join(directory, 'state.journal'))
        .open(mode: FileMode.append);
    try {
      await journal.truncate(0);
      await journal.flush();
      _length = 0;
      _records = 0;
      _retirementPending = false;
      _checkpointRetryBytes = 0;
      _checkpointRetryRecords = 0;
    } finally {
      await journal.close();
    }
  }

  Future<void> removeTemporaryFiles() async {
    AppLog.instance.trace(
      'lib/storage/state_journal.dart::_StateJournal.removeTemporaryFiles',
    );
    final pattern = RegExp(
      r'^state\.[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.tmp$',
    );
    try {
      await for (final entry in Directory(directory).list()) {
        if (entry is File && pattern.hasMatch(p.basename(entry.path))) {
          try {
            await entry.delete();
          } on FileSystemException catch (error, stack) {
            AppLog.instance.write(
              AppLogLevel.warning,
              'storage',
              'Removing profile temporary file failed',
              error: error,
              stackTrace: stack,
            );
          }
        }
      }
    } on FileSystemException catch (error, stack) {
      AppLog.instance.write(
        AppLogLevel.warning,
        'storage',
        'Removing profile temporary file failed',
        error: error,
        stackTrace: stack,
      );
    }
  }

  static Object? copy(Object? value) {
    // Trace-exempt hot path: one invocation per persisted value.
    if (value is _DraftMap || value is _DraftList) return value;
    if (value is Map<String, dynamic>) return _DraftMap(value);
    if (value is List) return _DraftList(value);
    return value;
  }

  static bool equal(Object? a, Object? b) {
    // Trace-exempt hot path: ordered JSON comparison during list splice diff.
    if (identical(a, b)) return true;
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      final keys = b.keys.iterator;
      for (final entry in a.entries) {
        if (!keys.moveNext() ||
            keys.current != entry.key ||
            !equal(entry.value, b[entry.key]))
          return false;
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!equal(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b && a.runtimeType == b.runtimeType;
  }

  static int diff(
    Object? before,
    Object? after,
    List<dynamic> path,
    List<List<dynamic>> changes,
  ) {
    // Trace-exempt hot path: one invocation per compared persisted value.
    if (identical(before, after)) return 0;
    var delta = 0;
    if (before is Map && after is Map) {
      for (final key in before.keys) {
        if (!after.containsKey(key)) {
          changes.add([
            'delete',
            [...path, key],
          ]);
          delta -= _encodedLength(key) + 1 + _encodedLength(before[key]);
        }
      }
      for (final entry in after.entries) {
        final child = [...path, entry.key];
        if (!before.containsKey(entry.key)) {
          changes.add(['set', child, entry.value]);
          delta += _encodedLength(entry.key) + 1 + _encodedLength(entry.value);
        } else {
          delta += diff(before[entry.key], entry.value, child, changes);
        }
      }
      delta +=
          (after.isEmpty ? 0 : after.length - 1) -
          (before.isEmpty ? 0 : before.length - 1);
      // Map order is observable (progress eviction uses keys.first). Account
      // for removal/reinsertion even if all values remain identical.
      final natural = [
        for (final key in before.keys)
          if (after.containsKey(key)) key,
        for (final key in after.keys)
          if (!before.containsKey(key)) key,
      ];
      final order = after.keys.toList();
      var retained = 0;
      for (final key in natural) {
        if (retained < order.length && key == order[retained]) retained++;
      }
      if (retained < order.length) {
        // Re-inserting one progress key writes that key only, even in a map
        // with thousands of entries. The retained prefix stays in place.
        changes.add(['order', path, order.sublist(retained)]);
      }
    } else if (before is List && after is List) {
      if (before.length == after.length) {
        for (var i = 0; i < before.length; i++) {
          delta += diff(before[i], after[i], [...path, i], changes);
        }
      } else {
        var start = 0, end = 0;
        while (start < before.length &&
            start < after.length &&
            equal(before[start], after[start])) {
          start++;
        }
        while (end < before.length - start &&
            end < after.length - start &&
            equal(
              before[before.length - end - 1],
              after[after.length - end - 1],
            )) {
          end++;
        }
        changes.add([
          'splice',
          path,
          start,
          before.length - start - end,
          after.sublist(start, after.length - end),
        ]);
        for (var i = start; i < before.length - end; i++) {
          delta -= _encodedLength(before[i]);
        }
        for (var i = start; i < after.length - end; i++) {
          delta += _encodedLength(after[i]);
        }
        delta +=
            (after.isEmpty ? 0 : after.length - 1) -
            (before.isEmpty ? 0 : before.length - 1);
      }
    } else if (!equal(before, after)) {
      changes.add(['set', path, after]);
      delta += _encodedLength(after) - _encodedLength(before);
    }
    return delta;
  }

  static int _encodedLength(Object? value) {
    // Trace-exempt hot path: only changed values are encoded for size accounting.
    return utf8.encode(jsonEncode(value)).length;
  }

  static void apply(Map<String, dynamic> state, List changes) {
    // Trace-exempt hot path: one invocation per replayed transaction.
    for (final change in changes) {
      if (change is! List || change.length < 2 || change[1] is! List) {
        throw const FormatException('Journal operation');
      }
      final path = change[1] as List;
      dynamic node = state;
      for (var i = 0; i < path.length - 1; i++) {
        node = node[path[i]];
      }
      switch (change[0]) {
        case 'set':
          if (change.length != 3 || path.isEmpty)
            throw const FormatException('Journal set');
          node[path.last] = change[2];
        case 'delete':
          if (change.length != 2 ||
              path.isEmpty ||
              node is! Map ||
              !node.containsKey(path.last)) {
            throw const FormatException('Journal delete');
          }
          node.remove(path.last);
        case 'splice':
          final target = path.isEmpty ? state : node[path.last];
          if (change.length != 5 ||
              target is! List ||
              change[2] is! int ||
              change[3] is! int ||
              change[4] is! List ||
              change[2] < 0 ||
              change[3] < 0 ||
              change[2] + change[3] > target.length) {
            throw const FormatException('Journal splice');
          }
          target.replaceRange(
            change[2] as int,
            (change[2] as int) + (change[3] as int),
            change[4] as List,
          );
        case 'order':
          final target = path.isEmpty ? state : node[path.last];
          if (change.length != 3 || target is! Map || change[2] is! List) {
            throw const FormatException('Journal order');
          }
          final keys = change[2] as List;
          if (keys.length > target.length ||
              keys.toSet().length != keys.length) {
            throw const FormatException('Journal keys');
          }
          for (final key in keys) {
            if (key is! String || !target.containsKey(key))
              throw const FormatException('Journal key');
            final value = target.remove(key);
            target[key] = value;
          }
        default:
          throw const FormatException('Journal opcode');
      }
    }
  }
}

/// Transaction views isolate existing frozen containers on first access.
/// Newly assigned values keep ordinary aliasing until commit freezes them.
class _DraftMap extends MapBase<String, dynamic> {
  _DraftMap(this._base) : _values = Map<String, dynamic>.of(_base);

  final Map<String, dynamic> _base;
  final Map<String, dynamic> _values;

  @override
  dynamic operator [](Object? key) {
    final value = _values[key];
    if (key is String &&
        _values.containsKey(key) &&
        identical(value, _base[key])) {
      return _values[key] = _StateJournal.copy(value);
    }
    return value;
  }

  @override
  void operator []=(String key, dynamic value) {
    _values[key] = value;
  }

  @override
  Iterable<String> get keys => _values.keys;

  @override
  bool containsKey(Object? key) => _values.containsKey(key);

  @override
  dynamic remove(Object? key) {
    final value = this[key];
    _values.remove(key);
    return value;
  }

  @override
  void clear() {
    _values.clear();
  }
}

class _DraftList extends ListBase<dynamic> {
  _DraftList(this._base) : _values = List<dynamic>.of(_base);

  final List _base;
  final List<dynamic> _values;

  @override
  int get length => _values.length;

  @override
  set length(int value) {
    _values.length = value;
  }

  @override
  dynamic operator [](int index) {
    final value = _values[index];
    if (index < _base.length && identical(value, _base[index])) {
      return _values[index] = _StateJournal.copy(value);
    }
    return value;
  }

  @override
  void operator []=(int index, dynamic value) {
    _values[index] = value;
  }

  @override
  void add(dynamic value) {
    _values.add(value);
  }

  @override
  void addAll(Iterable<dynamic> values) {
    _values.addAll(values);
  }
}
