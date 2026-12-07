import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

class SourceCache {
  const SourceCache(
    this.namespace, {
    this.capacityBytes = 4 * 1024 * 1024,
    this.maxEntries = 16,
    this.maxAge = const Duration(days: 14),
  });

  final String namespace;
  final int capacityBytes;
  final int maxEntries;
  final Duration maxAge;

  static final _entryName = RegExp(r'^[0-9a-f]{64}$');
  static final _writes = <String, Future<void>>{};
  static final _lastSweep = <String, DateTime>{};
  static final _activeEntry = <String, String>{};

  Future<File> _file(String source) async {
    final support = await getApplicationSupportDirectory();
    final key = sha256.convert(utf8.encode(source));
    return File('${support.path}/$namespace/$key');
  }

  Future<({RandomAccessFile file, DateTime savedAt})?> open(
    String source,
  ) async {
    try {
      final file = await _file(source);
      _activeEntry[file.parent.path] = file.path;
      final stat = await file.stat();
      final now = DateTime.now();
      final lastSweep = _lastSweep[file.parent.path];
      if (lastSweep == null ||
          now.difference(lastSweep) >= const Duration(minutes: 30)) {
        _lastSweep[file.parent.path] = now;
        unawaited(
          _serialize(file.parent, () => _prune(file.parent, keep: file.path)),
        );
      }
      if (stat.type != FileSystemEntityType.file || stat.size > capacityBytes) {
        return null;
      }
      return (file: await file.open(), savedAt: stat.modified);
    } on Exception {
      return null;
    }
  }

  Future<({Uint8List bytes, DateTime savedAt})?> read(String source) async {
    final entry = await open(source);
    if (entry == null) return null;
    try {
      return (
        bytes: await entry.file.read(await entry.file.length()),
        savedAt: entry.savedAt,
      );
    } on FileSystemException {
      return null;
    } finally {
      await entry.file.close();
    }
  }

  Future<bool> write(
    String source,
    List<int> bytes, {
    DateTime? savedAt,
  }) async {
    if (bytes.length > capacityBytes) return false;
    final File file;
    try {
      file = await _file(source);
    } on Exception {
      return false;
    }
    var saved = false;
    await _serialize(file.parent, () async {
      await file.parent.create(recursive: true);
      final staging = await file.parent.createTemp('.write-');
      try {
        final temporary = await File(
          '${staging.path}/data',
        ).writeAsBytes(bytes, flush: true);
        if (savedAt != null) await temporary.setLastModified(savedAt);
        await temporary.rename(file.path);
        saved = true;
      } finally {
        await staging.delete(recursive: true);
      }
      await _prune(file.parent, keep: file.path);
    });
    return saved && await file.exists();
  }

  Future<void> remove(String source) async {
    try {
      final file = await _file(source);
      await _serialize(file.parent, () async {
        if (await file.exists()) await file.delete();
        await _prune(file.parent, keep: '');
      });
    } on Exception {
      // Old cache cleanup is optional when storage is unavailable.
    }
  }

  Future<void> _serialize(
    Directory directory,
    Future<void> Function() task,
  ) async {
    final path = directory.path;
    final work = (_writes[path] ?? Future<void>.value()).then((_) async {
      try {
        await task();
      } on FileSystemException {
        // Playback can continue when the on-disk cache is unavailable.
      }
    });
    _writes[path] = work;
    try {
      await work;
    } finally {
      if (identical(_writes[path], work)) _writes.remove(path);
    }
  }

  Future<void> _prune(Directory directory, {required String keep}) async {
    final now = DateTime.now();
    final entries = <({File file, FileStat stat})>[];
    await for (final entity in directory.list(followLinks: false)) {
      final name = entity.uri.pathSegments
          .where((segment) => segment.isNotEmpty)
          .last;
      if (entity is File && _entryName.hasMatch(name)) {
        final stat = await entity.stat();
        if (stat.type == FileSystemEntityType.file) {
          entries.add((file: entity, stat: stat));
        }
      } else if (entity is Directory &&
          name.startsWith('.write-') &&
          now.difference((await entity.stat()).modified) >
              const Duration(days: 1)) {
        await entity.delete(recursive: true);
      }
    }
    final active = _activeEntry[directory.path];
    // Keep the selected source available offline. Discard the oldest writes first.
    entries.sort((a, b) {
      if (a.file.path == active) return -1;
      if (b.file.path == active) return 1;
      if (a.file.path == keep) return -1;
      if (b.file.path == keep) return 1;
      return b.stat.modified.compareTo(a.stat.modified);
    });
    var bytes = 0;
    var count = 0;
    for (final entry in entries) {
      final selected =
          entry.file.path == active || (count == 0 && entry.file.path == keep);
      if ((!selected && now.difference(entry.stat.modified) > maxAge) ||
          count >= maxEntries ||
          bytes + entry.stat.size > capacityBytes) {
        await entry.file.delete();
      } else {
        count++;
        bytes += entry.stat.size;
      }
    }
  }
}
