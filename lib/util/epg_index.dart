part of 'epg_util.dart';

typedef _ChannelBlock = ({int offset, int length, int rows, String digest});

class EpgIndex {
  EpgIndex._(
    this._programmes,
    this.logos,
    this._lastProgrammeEnd,
    this._displayNames,
  ) : _blocks = const {},
      _memory = null,
      _file = null;

  EpgIndex._indexed(
    this._blocks,
    this.logos,
    this._lastProgrammeEnd,
    this._displayNames, {
    Uint8List? bytes,
    RandomAccessFile? file,
  }) : _programmes = const {},
       _memory = bytes,
       _file = file;

  static const _magic = 0x32475045; // EPG2, little endian.
  static const _prefixSize = 12;
  static const _rowSize = 20;
  static const _nullTitle = 0xffffffff;
  static const _endian = Endian.little;

  final Map<String, List<EpgData>> _programmes;
  final Map<String, _ChannelBlock> _blocks;
  final Uint8List? _memory;
  final RandomAccessFile? _file;
  final EpgChannelLogos logos;
  final DateTime? _lastProgrammeEnd;
  // Caches made before XMLTV display names were indexed lack this metadata.
  final Map<String, String?>? _displayNames;
  final _schedules = <String, FutureOr<List<EpgData>>>{};
  Future<void> _pendingRead = Future.value();
  bool _readFailed = false;

  bool get hasProgrammes => _programmes.isNotEmpty || _blocks.isNotEmpty;

  bool covers(DateTime time) => _lastProgrammeEnd?.isAfter(time) ?? false;

  Set<String> _candidateIds(Channel channel) {
    final names = [channel.tvgName, channel.title];
    return <String>{
      ?channel.id,
      for (final name in names) ?_displayNames?[name?.trim().toLowerCase()],
      // Some guides put a channel's name directly in programme@channel.
      ...names.whereType<String>(),
    };
  }

  List<EpgData>? _cachedProgrammesFor(Channel channel) {
    for (final id in _candidateIds(channel)) {
      if (!_blocks.containsKey(id)) {
        final rows = _programmes[id];
        if (rows != null && rows.isNotEmpty) return rows;
        continue;
      }
      // A higher-priority ID still loading must win over any name match.
      final rows = _schedules[id];
      if (rows is! List<EpgData> || rows.isEmpty) return null;
      _schedules.remove(id);
      _schedules[id] = rows;
      return rows;
    }
    return null;
  }

  Future<List<EpgData>> programmesFor(Channel channel) async {
    for (final id in _candidateIds(channel)) {
      final schedule = await _schedule(id);
      if (schedule.isNotEmpty) return schedule;
    }
    return const [];
  }

  FutureOr<List<EpgData>> _schedule(String name) {
    final block = _blocks[name];
    if (block == null) {
      return _programmes[name] ?? const <EpgData>[];
    }
    final existing = _schedules.remove(name);
    if (existing != null) return _schedules[name] = existing;
    if (_schedules.length >= 8) _schedules.remove(_schedules.keys.first);
    final pending = _readSchedule(block);
    _schedules[name] = pending;
    return pending.then((rows) {
      if (identical(_schedules[name], pending)) _schedules[name] = rows;
      return rows;
    });
  }

  Future<List<EpgData>> _readSchedule(_ChannelBlock block) async {
    try {
      final memory = _memory;
      final Uint8List bytes;
      if (memory != null) {
        bytes = Uint8List.sublistView(
          memory,
          block.offset,
          block.offset + block.length,
        );
      } else {
        final read = _pendingRead.then((_) async {
          final file = _file!;
          await file.setPosition(block.offset);
          return file.read(block.length);
        });
        // RandomAccessFile allows only one outstanding operation.
        _pendingRead = read.then<void>((_) {}, onError: (Object _) {});
        bytes = await read;
      }
      if (bytes.length != block.length ||
          sha256.convert(bytes).toString() != block.digest) {
        throw const FormatException('Corrupt EPG channel block');
      }
      final data = ByteData.sublistView(bytes);
      final titles = <int, String>{};
      final titleStart = block.rows * _rowSize;
      String? titleAt(int offset) {
        if (offset == _nullTitle) return null;
        return titles.putIfAbsent(offset, () {
          final start = titleStart + offset;
          final length = data.getUint32(start, _endian);
          return utf8.decode(
            Uint8List.sublistView(bytes, start + 4, start + 4 + length),
          );
        });
      }

      return List.generate(block.rows, (i) {
        final offset = i * _rowSize;
        return EpgData(
          startAt: _time(data.getInt64(offset, _endian)),
          endAt: _time(data.getInt64(offset + 8, _endian)),
          title: titleAt(data.getUint32(offset + 16, _endian)),
        );
      }, growable: false);
    } catch (error) {
      _readFailed = true;
      LogUtil.v('读取频道节目单失败: $error');
      return const [];
    }
  }

  Future<void> close() async {
    if (_file == null) return;
    await _pendingRead;
    await _file.close();
  }

  Uint8List encode() {
    final body = BytesBuilder(copy: false);
    final ranges = <String, List<Object>>{};
    for (final entry in _programmes.entries) {
      final titles = BytesBuilder(copy: false);
      final titleRefs = <String, int>{};
      final rows = ByteData(entry.value.length * _rowSize);
      var offset = 0;
      for (final row in entry.value) {
        final title = row.title;
        final ref = title == null
            ? _nullTitle
            : titleRefs.putIfAbsent(title, () {
                final ref = titles.length;
                final bytes = utf8.encode(title);
                final size = ByteData(4)..setUint32(0, bytes.length, _endian);
                titles
                  ..add(size.buffer.asUint8List())
                  ..add(bytes);
                return ref;
              });
        rows
          ..setInt64(offset, row.startAt!.millisecondsSinceEpoch, _endian)
          ..setInt64(offset + 8, row.endAt!.millisecondsSinceEpoch, _endian)
          ..setUint32(offset + 16, ref, _endian);
        offset += _rowSize;
      }
      final block =
          (BytesBuilder(copy: false)
                ..add(rows.buffer.asUint8List())
                ..add(titles.takeBytes()))
              .takeBytes();
      ranges[entry.key] = [
        body.length,
        block.length,
        entry.value.length,
        sha256.convert(block).toString(),
      ];
      body.add(block);
    }
    final metadata = utf8.encode(
      jsonEncode({
        'end': _lastProgrammeEnd?.millisecondsSinceEpoch,
        'logosById': logos._byId.map((id, url) => MapEntry(id, url.toString())),
        'logosByName': logos._byName.map(
          (name, url) => MapEntry(name, url.toString()),
        ),
        if (_displayNames != null) 'displayNames': _displayNames,
        'channels': ranges,
      }),
    );
    final prefix = ByteData(_prefixSize)
      ..setUint32(0, _magic, _endian)
      ..setUint32(4, metadata.length, _endian)
      ..setUint32(8, body.length, _endian);
    return (BytesBuilder(copy: false)
          ..add(prefix.buffer.asUint8List())
          ..add(metadata)
          ..add(body.takeBytes()))
        .takeBytes();
  }

  // A file-backed index keeps its original descriptor across atomic replacement.
  // This allows in-flight lookups to finish against the matching snapshot.
  static Future<EpgIndex?> open(RandomAccessFile file) async {
    var keep = false;
    try {
      final prefix = await file.read(_prefixSize);
      if (!_isBinary(prefix)) return null;
      final metadataEnd = _metadataEnd(prefix, await file.length());
      final metadata = await file.read(metadataEnd - _prefixSize);
      if (metadata.length != metadataEnd - _prefixSize) {
        throw const FormatException('Truncated EPG metadata');
      }
      final index = _decodeMetadata(
        metadata,
        metadataEnd,
        await file.length(),
        file: file,
      );
      keep = true;
      return index;
    } finally {
      if (!keep) await file.close();
    }
  }

  static EpgIndex decode(Uint8List bytes) {
    if (!_isBinary(bytes)) {
      throw const FormatException('Unknown EPG index format');
    }
    final end = _metadataEnd(bytes, bytes.length);
    return _decodeMetadata(
      Uint8List.sublistView(bytes, _prefixSize, end),
      end,
      bytes.length,
      bytes: bytes,
    );
  }

  static bool _isBinary(Uint8List bytes) =>
      bytes.length >= 4 &&
      ByteData.sublistView(bytes).getUint32(0, _endian) == _magic;

  static int _metadataEnd(Uint8List prefix, int length) {
    if (prefix.length < _prefixSize) {
      throw const FormatException('Truncated EPG index');
    }
    final data = ByteData.sublistView(prefix);
    final end = _prefixSize + data.getUint32(4, _endian);
    if (end + data.getUint32(8, _endian) != length) {
      throw const FormatException('Invalid EPG index length');
    }
    return end;
  }

  static EpgIndex _decodeMetadata(
    Uint8List metadata,
    int offset,
    int length, {
    Uint8List? bytes,
    RandomAccessFile? file,
  }) {
    final json = jsonDecode(utf8.decode(metadata)) as Map<String, dynamic>;
    final sections = json['channels'] as Map<String, dynamic>;
    final blocks = <String, _ChannelBlock>{};
    var cursor = offset;
    for (final entry in sections.entries) {
      final block = entry.value as List;
      final start = offset + (block[0] as int);
      final size = block[1] as int;
      final rows = block[2] as int;
      if (start != cursor ||
          rows <= 0 ||
          size < rows * _rowSize ||
          start + size > length) {
        throw const FormatException('Invalid EPG channel range');
      }
      blocks[entry.key] = (
        offset: start,
        length: size,
        rows: rows,
        digest: block[3] as String,
      );
      cursor += size;
    }
    if (cursor != length) {
      throw const FormatException('Invalid EPG payload length');
    }
    final end = json['end'] as int?;
    return EpgIndex._indexed(
      blocks,
      _decodeLogos(json),
      end == null ? null : _time(end),
      (json['displayNames'] as Map<String, dynamic>?)?.cast<String, String?>(),
      bytes: bytes,
      file: file,
    );
  }

  static DateTime _time(int epochMs) =>
      DateTime.fromMillisecondsSinceEpoch(epochMs, isUtc: true);

  static EpgChannelLogos _decodeLogos(Map<String, dynamic> json) =>
      EpgChannelLogos()
        .._byId.addAll(
          (json['logosById'] as Map<String, dynamic>).map(
            (key, value) => MapEntry(key, Uri.parse(value as String)),
          ),
        )
        .._byName.addAll(
          (json['logosByName'] as Map<String, dynamic>).map(
            (key, value) => MapEntry(key, Uri.parse(value as String)),
          ),
        );

  static EpgIndex decodeLegacy(Uint8List bytes) {
    final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final groups = json['programmes'] as Map<String, dynamic>;
    final programmes = {
      for (final entry in groups.entries)
        entry.key: [
          for (final List<dynamic> row in entry.value as List)
            EpgData(
              startAt: _time(row[0] as int),
              endAt: _time(row[1] as int),
              title: row[2] as String?,
            ),
        ]..sort(_byStart),
    }..removeWhere((_, schedule) => schedule.isEmpty);
    final end = json['end'] as int?;
    return EpgIndex._(
      programmes,
      _decodeLogos(json),
      end == null ? null : _time(end),
      null,
    );
  }

  static int _byStart(EpgData a, EpgData b) => a.startAt!.compareTo(b.startAt!);
  static Future<EpgIndex> parse(Uint8List bytes, Uri source) async {
    final programmes = <String, List<EpgData>>{};
    final logos = EpgChannelLogos();
    final displayNames = <String, String?>{};
    DateTime? lastEnd;
    const chunkSize = 32768;
    Stream<List<int>> stream = Stream.fromIterable([
      for (var start = 0; start < bytes.length; start += chunkSize)
        Uint8List.sublistView(
          bytes,
          start,
          (start + chunkSize).clamp(0, bytes.length),
        ),
    ]);
    if (bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
      stream = stream.transform(gzip.decoder);
    }
    final nodes = stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .toXmlEvents()
        .selectSubtreeEvents(
          (event) => event.name == 'channel' || event.name == 'programme',
        )
        .toXmlNodes()
        .expand((batch) => batch.whereType<XmlElement>());

    await for (final node in nodes) {
      if (node.name.local == 'channel') {
        logos._readChannel(node, source);
        final id = node.getAttribute('id');
        if (id != null && id.trim().isNotEmpty) {
          for (final name in node.findElements('display-name')) {
            final key = name.innerText.trim().toLowerCase();
            if (key.isEmpty) continue;
            // A name shared by distinct IDs cannot identify a channel.
            displayNames.update(
              key,
              (old) => old == id ? id : null,
              ifAbsent: () => id,
            );
          }
        }
        continue;
      }
      final channel = node.getAttribute('channel');
      final programme = EpgData.fromXml(node);
      if (channel == null || programme == null) continue;
      (programmes[channel] ??= []).add(programme);
      final end = programme.endAt!;
      if (lastEnd == null || end.isAfter(lastEnd)) lastEnd = end;
    }
    for (final schedule in programmes.values) {
      schedule.sort(_byStart);
    }
    return EpgIndex._(programmes, logos, lastEnd, displayNames);
  }
}
