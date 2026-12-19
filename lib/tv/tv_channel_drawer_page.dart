import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:easy_tv_live/entity/play_channel_list_model.dart';
import 'package:easy_tv_live/provider/theme_provider.dart';
import 'package:easy_tv_live/util/date_util.dart';
import 'package:easy_tv_live/util/epg_util.dart';
import 'package:easy_tv_live/util/iptv_catchup.dart';
import 'package:easy_tv_live/util/tv_performance.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_easyloading_plus/flutter_easyloading_plus.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';

import 'tv_panel_style.dart';

enum FocusColumn { group, channel, epg }

class TVChannelDrawerPage extends StatefulWidget {
  final PlayChannelListModel? channelListModel;
  final Map<int, int> channelCursors;
  final Function(Channel? newChannel)? onTapChannel;
  final bool Function(Channel channel, EpgData programme)? onPlayCatchup;
  final void Function(Channel channel, ChannelAspectRatio mode)? onAspectRatioChanged;
  final EpgData? catchupProgramme;
  final ValueListenable<VideoPlayerValue>? playerController;
  final bool isPlaying;
  final VoidCallback? onInteraction;
  final VoidCallback? onDismissed;

  const TVChannelDrawerPage({
    super.key,
    required this.channelCursors,
    this.channelListModel,
    this.onTapChannel,
    this.onPlayCatchup,
    this.onAspectRatioChanged,
    this.catchupProgramme,
    this.playerController,
    this.isPlaying = false,
    this.onInteraction,
    this.onDismissed,
  });

  static const _epgWidth = 280.0;

  static ({double width, bool showEpg}) layoutFor(BuildContext context, {required bool hasGroups}) {
    final screenWidth = MediaQuery.sizeOf(context).width;
    final channelPaneWidth = max(screenWidth * 0.4 + MediaQuery.paddingOf(context).left, 300.0);
    final showEpg = channelPaneWidth + _epgWidth < screenWidth && hasGroups;
    return (width: min(channelPaneWidth + (showEpg ? _epgWidth : 0), screenWidth), showEpg: showEpg);
  }

  @override
  State<TVChannelDrawerPage> createState() => _TVChannelDrawerPageState();
}

class _TVChannelDrawerPageState extends State<TVChannelDrawerPage> {
  static const _focusFill = TvPanelStyle.focusFill;
  static const _focusText = TvPanelStyle.focusText;
  static const _groupRowHeight = 54.0;
  static const _channelNameSize = 17.0;
  static const _channelNumberSize = 15.0;
  static const _badgeSize = 13.0;
  static const _aspectOptionsHeight = 46.0;
  static const _channelCopies = 33;
  static final _localLogos = Expando<Future<Set<String>>>();
  static const _programmeTimeStyle = TextStyle(fontSize: 13, height: 1.2);
  static const _programmeTitleStyle = TextStyle(fontSize: _channelNameSize, height: 1.25);
  static final _qualitySuffix = RegExp(
    r'[\s(（\[【]*(1080[PI]|2160[PI]|720[PI]|4320[PI]|576[PI]|480[PI]|FHD|UHD|[48]K|HD|SD)[\s)）\]】]*$',
    caseSensitive: false,
  );
  final _scrollController = ScrollController();
  final _scrollChannelController = ScrollController();
  final _epgScrollController = ScrollController();
  final _clock = ValueNotifier(DateTime.now());
  Timer? _clockTimer;
  DateTime? _nextProgrammeBoundary;
  List<EpgData> _epgData = [];
  int _selEPGIndex = 0;
  int _epgRequest = 0;
  bool _isLoadingEPG = false;
  Stopwatch? _firstGuideFrame = Stopwatch()..start();

  int _groupIndex = 0;
  int _channelIndex = 0;
  int _channelRowIndex = 0;

  final _focusNode = FocusNode();
  FocusColumn _currentFocusColumn = FocusColumn.channel;
  LocalHistoryEntry? _aspectMenu;
  int _aspectOption = 0;

  List<PlayModel> get _groups => widget.channelListModel?.playList ?? const [];
  List<Channel> get _channels => _groupIndex < _groups.length ? _groups[_groupIndex].channel ?? const [] : const [];
  Channel? get _highlightedChannel => _channelIndex < _channels.length ? _channels[_channelIndex] : null;

  bool get _isPlayingGroup => _groupIndex == widget.channelListModel?.playGroupIndex;
  bool get _isPlayingChannel => _isPlayingGroup && _channelIndex == widget.channelListModel?.playChannelIndex;

  int _restoreChannelCursor() {
    if (_channels.isEmpty) return 0;
    final playingIndex = _isPlayingGroup ? widget.channelListModel?.playChannelIndex : null;
    return (widget.channelCursors[_groupIndex] ?? playingIndex ?? 0).clamp(0, _channels.length - 1);
  }

  int get _middleChannelRow =>
      _channels.length > 1 ? (_channelCopies ~/ 2) * _channels.length + _channelIndex : _channelIndex;

  int? get _playingChannelRow {
    final index = widget.channelListModel?.playChannelIndex;
    final count = _channels.length;
    if (!_isPlayingGroup || index == null || index >= count || count == 0) return null;
    final forward = (index - _channelIndex) % count;
    return _channelRowIndex + (forward <= count ~/ 2 ? forward : forward - count);
  }

  double get _rowHeight {
    final scaler = MediaQuery.textScalerOf(context);
    final programmeHeight = scaler.scale(_programmeTimeStyle.fontSize!) * _programmeTimeStyle.height! +
        scaler.scale(_programmeTitleStyle.fontSize!) * _programmeTitleStyle.height!;
    return max(60.0, programmeHeight + 16);
  }

  bool _canReplay(EpgData programme, DateTime now) {
    final channel = _highlightedChannel;
    return channel != null && widget.onPlayCatchup != null && IptvCatchup.forProgramme(channel, programme, now) != null;
  }

  Future<void> _loadEPGMsg({bool debounce = true}) async {
    final channel = _highlightedChannel;
    final request = ++_epgRequest;
    final cached = channel == null ? null : EpgUtil.cachedEpg(channel);
    if (channel != null && cached != null) {
      _showSchedule(channel, cached, request);
      return;
    }
    setState(() {
      _epgData = [];
      _nextProgrammeBoundary = null;
      _selEPGIndex = 0;
      _isLoadingEPG = channel != null;
    });
    if (channel == null) return;

    final schedule = await EpgUtil.getEpg(
      channel,
      beforeNetworkLookup: !debounce ? null : () async {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        return mounted && request == _epgRequest;
      },
    );
    if (!mounted || request != _epgRequest) return;
    _showSchedule(channel, schedule, request);
  }

  void _showSchedule(Channel channel, EpgModel? schedule, int request) {
    setState(() {
      _epgData = schedule?.epgData ?? [];
      _updateProgrammeBoundary(_clock.value);
      _selEPGIndex = schedule?.preferredProgrammeIndex(
        _clock.value,
        replayStart: _isPlayingChannel ? widget.catchupProgramme?.startAt : null,
      ) ?? 0;
      _isLoadingEPG = false;
    });
    _centerRow(_epgScrollController, _selEPGIndex, animate: false);
    if (_firstGuideFrame != null && _epgData.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final elapsed = _firstGuideFrame;
        if (!mounted || request != _epgRequest || elapsed == null || !_epgScrollController.hasClients) return;
        _firstGuideFrame = null;
        TvPerformance.guideVisible(elapsed, channel: channel.serialNum);
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _groupIndex = widget.channelListModel?.playGroupIndex ?? 0;
    _channelIndex = _restoreChannelCursor();
    _channelRowIndex = _middleChannelRow;
    _scrollToGroup();
    _loadEPGMsg(debounce: false);
    _focusNode.requestFocus();
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final now = DateTime.now();
      _clock.value = now;
      final boundary = _nextProgrammeBoundary;
      if (boundary != null && !now.isBefore(boundary)) {
        setState(() => _updateProgrammeBoundary(now));
      }
    });
  }

  void _updateProgrammeBoundary(DateTime now) {
    if (_epgData.isEmpty) return;
    var next = DateTime(now.year, now.month, now.day + 1);
    for (final programme in _epgData) {
      final start = programme.startAt ?? _nextDailyTime(programme.start, now);
      final end = programme.endAt ?? _nextDailyTime(programme.end, now, offsetMinutes: 1);
      if (start != null && start.isAfter(now) && start.isBefore(next)) next = start;
      if (end != null && end.isAfter(now) && end.isBefore(next)) next = end;
    }
    _nextProgrammeBoundary = next;
  }

  DateTime? _nextDailyTime(String? label, DateTime now, {int offsetMinutes = 0}) {
    final parts = label?.split(':');
    if (parts == null || parts.length != 2) return null;
    final hour = int.tryParse(parts[0]);
    final minute = int.tryParse(parts[1]);
    if (hour == null || minute == null) return null;
    final minuteWithOffset = minute + offsetMinutes;
    final candidate = DateTime(now.year, now.month, now.day, hour, minuteWithOffset);
    return candidate.isAfter(now)
        ? candidate
        : DateTime(now.year, now.month, now.day + 1, hour, minuteWithOffset);
  }

  Future<Set<String>> _bundledLogos(BuildContext context) {
    final bundle = DefaultAssetBundle.of(context);
    return _localLogos[bundle] ??= AssetManifest.loadFromAssetBundle(bundle).then(
      (manifest) => manifest.listAssets().where((name) => name.startsWith('assets/channel_logos/')).toSet(),
      onError: (Object error, StackTrace stack) => <String>{},
    );
  }

  @override
  void didUpdateWidget(covariant TVChannelDrawerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.channelListModel == widget.channelListModel) return;
    _aspectMenu?.remove();
    _groupIndex = widget.channelListModel?.playGroupIndex ?? 0;
    _channelIndex = _restoreChannelCursor();
    _channelRowIndex = _middleChannelRow;
    _scrollToGroup();
    _centerRow(_scrollChannelController, _channelRowIndex, animate: false);
    _loadEPGMsg(debounce: false);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _centerRow(_scrollChannelController, _channelRowIndex, animate: false);
    _centerRow(_epgScrollController, _selEPGIndex, animate: false);
  }

  @override
  void dispose() {
    final menu = _aspectMenu;
    _aspectMenu = null;
    menu?.remove();
    _clockTimer?.cancel();
    _clock.dispose();
    _scrollController.dispose();
    _scrollChannelController.dispose();
    _epgScrollController.dispose();
    _focusNode.dispose();
    final onDismissed = widget.onDismissed;
    if (onDismissed != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => onDismissed());
    }
    super.dispose();
  }

  void _scrollToGroup() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final position = _scrollController.position;
      final offset = ((_groupIndex + 0.5) * _groupRowHeight - position.viewportDimension / 2).clamp(0.0, position.maxScrollExtent);
      _scrollController.animateTo(offset, duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
    });
  }

  void _centerRow(ScrollController controller, int index, {bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !controller.hasClients || !controller.position.hasContentDimensions) return;
      // The leading inset places row zero at the center, so each step is exactly one row.
      final offset = (index * _rowHeight).clamp(0.0, controller.position.maxScrollExtent);
      if (animate) {
        controller.animateTo(offset, duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
      } else {
        controller.jumpTo(offset);
      }
    });
  }

  void _handleKeyEvent(KeyEvent event) {
    final key = event.logicalKey;
    if (_aspectMenu != null) {
      _handleAspectMenu(event);
      return;
    }
    if (key == LogicalKeyboardKey.contextMenu) {
      if (event is KeyUpEvent && _currentFocusColumn == FocusColumn.channel) {
        _openAspectMenu();
      }
      return;
    }
    if (key == LogicalKeyboardKey.select || key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      if (event is KeyUpEvent) _confirmSelection();
      return;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return;
    if (key == LogicalKeyboardKey.escape || key == LogicalKeyboardKey.browserBack || key == LogicalKeyboardKey.goBack) {
      if (event is KeyDownEvent) Navigator.of(context).pop();
      return;
    }

    switch (_currentFocusColumn) {
      case FocusColumn.group:
        _handleGroupKey(key);
      case FocusColumn.channel:
        _handleChannelKey(key);
      case FocusColumn.epg:
        _handleEpgKey(key);
    }
  }

  void _openAspectMenu() {
    final channel = _highlightedChannel;
    final route = ModalRoute.of(context);
    if (channel == null || route == null || widget.onAspectRatioChanged == null) return;
    final selected = context.read<ThemeProvider>().channelAspectRatio(channel);
    final entry = LocalHistoryEntry(
      impliesAppBarDismissal: false,
      onRemove: () {
        if (mounted && _aspectMenu != null) setState(() => _aspectMenu = null);
      },
    );
    setState(() {
      _aspectOption = selected.index;
      _aspectMenu = entry;
    });
    route.addLocalHistoryEntry(entry);
  }

  void _handleAspectMenu(KeyEvent event) {
    final key = event.logicalKey;
    if (event is KeyUpEvent) {
      if (key == LogicalKeyboardKey.select || key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
        _selectAspectRatio(ChannelAspectRatio.values[_aspectOption]);
      } else if (key == LogicalKeyboardKey.contextMenu) {
        _aspectMenu?.remove();
      }
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return;
    if (key == LogicalKeyboardKey.escape || key == LogicalKeyboardKey.goBack) {
      _aspectMenu?.remove();
    } else if (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.arrowRight) {
      final delta = key == LogicalKeyboardKey.arrowLeft ? -1 : 1;
      setState(() => _aspectOption = (_aspectOption + delta) % ChannelAspectRatio.values.length);
    }
  }

  void _selectAspectRatio(ChannelAspectRatio mode) {
    final channel = _highlightedChannel;
    _aspectMenu?.remove();
    if (channel == null) return;
    context.read<ThemeProvider>().setChannelAspectRatio(channel, mode);
    widget.onAspectRatioChanged?.call(channel, mode);
  }

  Widget _buildAspectOptions(Channel channel) {
    final selected = context.read<ThemeProvider>().channelAspectRatio(channel);
    return Container(
      height: _aspectOptionsHeight,
      margin: const EdgeInsets.symmetric(horizontal: 6),
      padding: const EdgeInsets.all(4),
      color: TvPanelStyle.raised,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final mode in ChannelAspectRatio.values)
            Expanded(
              child: Semantics(
                button: true,
                selected: selected == mode,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _selectAspectRatio(mode),
                  child: Container(
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    color: mode.index == _aspectOption
                        ? _focusFill
                        : selected == mode ? TvPanelStyle.selected : null,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        mode.label,
                        style: TextStyle(
                          fontSize: _badgeSize,
                          color: mode.index == _aspectOption ? _focusText : Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  void _confirmSelection() {
    switch (_currentFocusColumn) {
      case FocusColumn.group:
        if (_channels.isNotEmpty) setState(() => _currentFocusColumn = FocusColumn.channel);
      case FocusColumn.channel:
        final channel = _highlightedChannel;
        if (channel == null) return;
        if (!_isPlayingChannel || widget.catchupProgramme != null) {
          widget.onTapChannel?.call(channel);
        }
        Scaffold.of(context).closeDrawer();
      case FocusColumn.epg:
        if (_epgData.isNotEmpty) _playProgramme(_epgData[_selEPGIndex]);
    }
  }

  void _playProgramme(EpgData programme) {
    final channel = _highlightedChannel;
    if (channel != null && _canReplay(programme, DateTime.now()) && widget.onPlayCatchup?.call(channel, programme) == true) {
      Scaffold.of(context).closeDrawer();
    } else {
      EasyLoading.showToast('该节目暂不可回看');
    }
  }

  void _handleGroupKey(LogicalKeyboardKey key) {
    if (_groups.isEmpty) return;
    if (key == LogicalKeyboardKey.arrowRight) {
      if (_channels.isNotEmpty) setState(() => _currentFocusColumn = FocusColumn.channel);
    } else if (key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.arrowDown) {
      final direction = key == LogicalKeyboardKey.arrowUp ? -1 : 1;
      setState(() {
        if (_channels.isNotEmpty) widget.channelCursors[_groupIndex] = _channelIndex;
        _groupIndex = (_groupIndex + direction) % _groups.length;
        _channelIndex = _restoreChannelCursor();
        _channelRowIndex = _middleChannelRow;
      });
      _scrollToGroup();
      _centerRow(_scrollChannelController, _channelRowIndex, animate: false);
      _loadEPGMsg(debounce: false);
    }
  }

  void _handleChannelKey(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.arrowLeft) {
      setState(() => _currentFocusColumn = FocusColumn.group);
    } else if (key == LogicalKeyboardKey.arrowRight && _epgScrollController.hasClients) {
      setState(() => _currentFocusColumn = FocusColumn.epg);
      return;
    }
    final direction = switch (key) {
      LogicalKeyboardKey.arrowUp || LogicalKeyboardKey.channelDown => -1,
      LogicalKeyboardKey.arrowDown || LogicalKeyboardKey.channelUp => 1,
      _ => 0,
    };
    if (_channels.length < 2 || direction == 0) return;
    _rebaseChannelRows();
    setState(() {
      _channelRowIndex += direction;
      _channelIndex = _channelRowIndex % _channels.length;
      widget.channelCursors[_groupIndex] = _channelIndex;
    });
    _centerRow(_scrollChannelController, _channelRowIndex);
    _loadEPGMsg();
  }

  void _rebaseChannelRows() {
    final cycle = _channelRowIndex ~/ _channels.length;
    if (cycle > _channelCopies ~/ 4 && cycle < _channelCopies * 3 ~/ 4) return;
    // Jump to an identical copy before scrolling so a wrap still moves only one row.
    final middle = _middleChannelRow;
    if (_scrollChannelController.hasClients) {
      final position = _scrollChannelController.position;
      final offset = position.pixels + (middle - _channelRowIndex) * _rowHeight;
      _scrollChannelController.jumpTo(offset.clamp(0.0, position.maxScrollExtent));
    }
    _channelRowIndex = middle;
  }

  void _handleEpgKey(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.arrowLeft) {
      setState(() => _currentFocusColumn = FocusColumn.channel);
    } else if (_epgData.isNotEmpty && (key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.arrowDown)) {
      final direction = key == LogicalKeyboardKey.arrowUp ? -1 : 1;
      final index = (_selEPGIndex + direction).clamp(0, _epgData.length - 1);
      if (index == _selEPGIndex) return;
      setState(() => _selEPGIndex = index);
      _centerRow(_epgScrollController, index);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: _focusNode,
      onKeyEvent: (_, event) {
        if (Platform.isAndroid &&
            (event.logicalKey == LogicalKeyboardKey.goBack || event.logicalKey == LogicalKeyboardKey.browserBack)) {
          // Android sends the same Back press through the platform navigator.
          return KeyEventResult.ignored;
        }
        if (!event.synthesized) widget.onInteraction?.call();
        _handleKeyEvent(event);
        return KeyEventResult.handled;
      },
      child: Listener(
        onPointerDown: (_) => widget.onInteraction?.call(),
        onPointerMove: (_) => widget.onInteraction?.call(),
        onPointerSignal: (_) => widget.onInteraction?.call(),
        child: _buildOpenDrawer(),
      ),
    );
  }

  Widget _buildOpenDrawer() {
    final safeArea = MediaQuery.paddingOf(context);
    final layout = TVChannelDrawerPage.layoutFor(context, hasGroups: _groups.isNotEmpty);
    final channelBrowser = Row(
      children: [
        SizedBox(
          width: 112 * context.read<ThemeProvider>().textScaleFactor,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final inset = max(0.0, (constraints.maxHeight - _groups.length * _groupRowHeight) / 2);
              return ListView.builder(
                cacheExtent: _groupRowHeight,
                padding: EdgeInsets.symmetric(vertical: inset),
                controller: _scrollController,
                itemBuilder: (context, index) => _buildGroupItem(index, _groups[index].group ?? ''),
                itemCount: _groups.length,
              );
            },
          ),
        ),
        VerticalDivider(width: 0.1, color: Colors.white.withValues(alpha: 0.1)),
        if (_channels.isNotEmpty)
          Expanded(
            child: FutureBuilder<Set<String>>(
              future: _bundledLogos(context),
              builder: (context, assets) => FutureBuilder<EpgChannelLogos?>(
                future: EpgUtil.channelLogos,
                builder: (context, guide) => _buildChannelList(
                  logos: guide.data,
                  localLogos: assets.data,
                ),
              ),
            ),
          ),
      ],
    );
    return Container(
      padding: EdgeInsets.only(left: safeArea.left, bottom: safeArea.bottom),
      width: layout.width,
      decoration: const BoxDecoration(gradient: TvPanelStyle.gradient),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: channelBrowser),
          if (layout.showEpg)
            SizedBox(
              width: TVChannelDrawerPage._epgWidth,
              child: Material(
                color: Colors.black.withValues(alpha: 0.1),
                child: _epgData.isEmpty
                    ? Center(child: Text(_isLoadingEPG ? '正在加载节目单' : '暂无节目单', style: _programmeTitleStyle))
                    : _buildCenteredList(
                        controller: _epgScrollController,
                        itemCount: _epgData.length,
                        itemBuilder: (context, index) => _buildEpgItem(_epgData[index], index),
                      ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildChannelList({EpgChannelLogos? logos, Set<String>? localLogos}) {
    final playingRow = _playingChannelRow;
    final channels = _channels;
    final count = channels.length;
    final expandedRow = _aspectMenu == null ? null : _channelRowIndex;
    return _buildCenteredList(
      controller: _scrollChannelController,
      expandedRow: expandedRow,
      itemBuilder: (context, rowIndex) {
        final channel = channels[rowIndex % count];
        final row = _buildChannelItem(rowIndex, channel,
            isSelected: rowIndex == playingRow, logos: logos, localLogos: localLogos);
        if (rowIndex != expandedRow) return row;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(height: _rowHeight, child: row),
            _buildAspectOptions(channel),
          ],
        );
      },
      itemCount: count > 1 ? count * _channelCopies : count,
    );
  }

  Widget _buildCenteredList({required ScrollController controller, required int itemCount,
      required IndexedWidgetBuilder itemBuilder, int? expandedRow}) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final rowHeight = _rowHeight;
        final inset = max(0.0, (constraints.maxHeight - rowHeight) / 2);
        return ListView.builder(
          padding: EdgeInsets.symmetric(vertical: inset),
          cacheExtent: rowHeight,
          itemExtent: expandedRow == null ? rowHeight : null,
          itemExtentBuilder: expandedRow == null ? null : (index, _) =>
              rowHeight + (index == expandedRow ? _aspectOptionsHeight : 0),
          controller: controller,
          physics: const ClampingScrollPhysics(),
          itemCount: itemCount,
          itemBuilder: itemBuilder,
        );
      },
    );
  }

  Widget _buildGroupItem(int index, String title) {
    final bool isSelected = widget.channelListModel?.playGroupIndex == index;
    final bool isFocused = _currentFocusColumn == FocusColumn.group && index == _groupIndex;

    return SizedBox(
      height: _groupRowHeight,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 5, vertical: 4),
        alignment: Alignment.center,
        color: isFocused ? _focusFill : null,
        child: Text(
          title,
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: isFocused ? _focusText : Colors.white,
            fontSize: _channelNameSize,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
          ),
        ),
      ),
    );
  }

  Widget _buildChannelItem(
    int rowIndex,
    Channel channel, {
    required bool isSelected,
    EpgChannelLogos? logos,
    Set<String>? localLogos,
  }) {
    final bool isFocused = _currentFocusColumn != FocusColumn.group && rowIndex == _channelRowIndex;
    final color = isFocused && _currentFocusColumn == FocusColumn.channel ? _focusText : Colors.white;
    final title = channel.title ?? '';
    final qualityMatch = _qualitySuffix.firstMatch(title);
    final quality = qualityMatch?.group(1)?.toUpperCase();
    final strippedTitle = qualityMatch == null ? title : title.substring(0, qualityMatch.start).trimRight();
    // Keep channel names like CCTV-4K intact even though they also describe the format.
    final name = strippedTitle.isEmpty || strippedTitle.endsWith('-') ? title : strippedTitle;

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      color: isFocused ? (_currentFocusColumn == FocusColumn.channel ? _focusFill : TvPanelStyle.selected) : null,
      child: Row(
        children: [
          SizedBox(
            width: 29,
            child: Text(
              '${channel.serialNum ?? ''}',
              maxLines: 1,
              style: TextStyle(color: color.withValues(alpha: 0.75), fontSize: _channelNumberSize, fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
          _buildChannelLogo(channel, localLogos, logos),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: color, fontSize: _channelNameSize, fontWeight: isSelected || isFocused ? FontWeight.bold : FontWeight.w500),
            ),
          ),
          if (isSelected) ...[
            const SizedBox(width: 6),
            Semantics(
              label: widget.isPlaying ? (widget.catchupProgramme == null ? '正在播放' : '正在回看') : '当前频道',
              child: _PlayingIndicator(animated: widget.isPlaying, onLight: color == _focusText),
            ),
          ],
          if (quality != null) ...[
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 56),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.09),
                    border: Border.all(color: color.withValues(alpha: 0.25)),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                    child: Text(quality, maxLines: 1, style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: _badgeSize)),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Uri? _playlistLogo(String? value) {
    final uri = value == null ? null : Uri.tryParse(value.trim());
    return uri != null && (uri.isScheme('https') || uri.isScheme('http')) && uri.host.isNotEmpty ? uri : null;
  }

  Widget _buildChannelLogo(Channel channel, Set<String>? localLogos, EpgChannelLogos? guide) {
    const placeholder = Icon(Icons.tv_rounded, color: Color(0xFF758193), size: 16);
    final cacheWidth = (36 * MediaQuery.devicePixelRatioOf(context)).round();
    final asset = 'assets/channel_logos/${channel.title}.png';
    final Widget logo;
    if (localLogos == null) {
      logo = placeholder;
    } else if (localLogos.contains(asset)) {
      logo = Image.asset(
        asset,
        width: 36,
        height: 22,
        fit: BoxFit.contain,
        cacheWidth: cacheWidth,
        excludeFromSemantics: true,
        errorBuilder: (context, error, stackTrace) => placeholder,
      );
    } else {
      final uri = guide?.forChannel(channel) ?? _playlistLogo(channel.logo);
      logo = uri == null ? placeholder : Image.network(
        uri.toString(),
        width: 36,
        height: 22,
        fit: BoxFit.contain,
        cacheWidth: cacheWidth,
        excludeFromSemantics: true,
        errorBuilder: (context, error, stackTrace) => placeholder,
      );
    }

    return SizedBox(width: 42, height: 28, child: Center(child: logo));
  }

  Widget _buildEpgItem(EpgData data, int index) {
    final now = _clock.value;
    final catchup = _isPlayingChannel ? widget.catchupProgramme : null;
    final isReplay = catchup != null && catchup.startAt == data.startAt;
    final isOnAir = data.isOnAirAt(now);
    final isLivePlayback = _isPlayingChannel && widget.catchupProgramme == null && isOnAir;
    final isPlayingProgramme = widget.isPlaying && (isReplay || isLivePlayback);
    final isFocused = _currentFocusColumn == FocusColumn.epg && index == _selEPGIndex;
    final canReplay = _canReplay(data, now);
    final fill = isFocused ? _focusFill : ((isOnAir || isReplay) ? const Color(0x24FFFFFF) : Colors.transparent);
    final startAt = data.startAt?.toLocal();
    final date = startAt != null && !DateUtils.isSameDay(startAt, now)
        ? '${DateUtil.formatDate(startAt, format: 'MM-dd')} '
        : '';
    final foreground = isFocused ? _focusText : Colors.white;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        canRequestFocus: false,
        onTap: canReplay ? () => _playProgramme(data) : null,
        child: ColoredBox(
          color: fill,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (isReplay || isOnAir)
                RepaintBoundary(
                  child: CustomPaint(
                    painter: _ProgrammeProgressPainter(
                      data: data,
                      clock: _clock,
                      isReplay: isReplay,
                      player: widget.playerController,
                      color: isFocused ? const Color(0x66FFFFFF) : const Color(0x27FFFFFF),
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '$date${data.start}-${data.end}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: _programmeTimeStyle.copyWith(color: foreground.withValues(alpha: 0.8)),
                          ),
                          Text(
                            data.title ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: _programmeTitleStyle.copyWith(color: foreground),
                          ),
                        ],
                      ),
                    ),
                    if (canReplay || isPlayingProgramme) ...[
                      const SizedBox(width: 8),
                      _buildProgrammeIndicator(
                        showReplay: isFocused && canReplay && !isPlayingProgramme,
                        isPlaying: isPlayingProgramme,
                        isFocused: isFocused,
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildProgrammeIndicator({required bool showReplay, required bool isPlaying, required bool isFocused}) {
    return Stack(
      alignment: Alignment.center,
      children: [
        Visibility(
          visible: showReplay,
          maintainState: true,
          maintainAnimation: true,
          maintainSize: true,
          child: DecoratedBox(
            decoration: BoxDecoration(color: Colors.orange, borderRadius: BorderRadius.circular(4)),
            child: const Padding(
              padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Text(
                '可回看',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: _badgeSize,
                  fontWeight: FontWeight.w700,
                  shadows: [Shadow(color: Color(0xC2592800), blurRadius: 2, offset: Offset(0, 0.6))],
                ),
              ),
            ),
          ),
        ),
        if (isPlaying)
          Semantics(
            label: '正在播放',
            child: _PlayingIndicator(animated: true, onLight: isFocused),
          ),
      ],
    );
  }

}

class _ProgrammeProgressPainter extends CustomPainter {
  _ProgrammeProgressPainter({
    required this.data,
    required this.clock,
    required this.isReplay,
    required this.player,
    required this.color,
  }) : super(repaint: isReplay ? player : clock);

  final EpgData data;
  final ValueListenable<DateTime> clock;
  final bool isReplay;
  final ValueListenable<VideoPlayerValue>? player;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final progress = isReplay
        ? data.replayProgressAt(player?.value.position ?? Duration.zero)
        : data.liveProgressAt(clock.value);
    if (progress == null || progress <= 0) return;
    canvas.drawRect(Offset.zero & Size(size.width * progress, size.height), Paint()..color = color);
  }

  @override
  bool shouldRepaint(_ProgrammeProgressPainter oldDelegate) =>
      oldDelegate.data != data || oldDelegate.isReplay != isReplay ||
      oldDelegate.player != player || oldDelegate.color != color;
}

class _PlayingIndicator extends StatefulWidget {
  const _PlayingIndicator({required this.animated, required this.onLight});

  final bool animated;
  final bool onLight;

  @override
  State<_PlayingIndicator> createState() => _PlayingIndicatorState();
}

class _PlayingIndicatorState extends State<_PlayingIndicator> with SingleTickerProviderStateMixin {
  late final _animation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
    // The moving bars indicate active playback even when TV transitions are disabled.
    animationBehavior: AnimationBehavior.preserve,
  );

  @override
  void initState() {
    super.initState();
    _updateAnimation();
  }

  @override
  void didUpdateWidget(covariant _PlayingIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animated != widget.animated) _updateAnimation();
  }

  void _updateAnimation() {
    if (widget.animated) {
      _animation.repeat();
    } else {
      _animation.stop();
      _animation.value = 0.32;
    }
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: CustomPaint(
      size: const Size(17.5, 14),
      painter: _PlayingIndicatorPainter(_animation, onLight: widget.onLight),
    ),
  );
}

class _PlayingIndicatorPainter extends CustomPainter {
  _PlayingIndicatorPainter(this.animation, {required this.onLight}) : super(repaint: animation);

  final Animation<double> animation;
  final bool onLight;

  static const _bars = [
    (base: 3.8, travel: 5.2, phase: 0.00),
    (base: 5.0, travel: 6.8, phase: 0.24),
    (base: 3.4, travel: 5.3, phase: 0.48),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    const barWidth = 2.8;
    const stride = 4.8;
    const cap = Radius.circular(barWidth / 2);
    final fill = Paint()..color = onLight ? const Color(0xFF344054) : Colors.white;

    for (final (index, bar) in _bars.indexed) {
      final wave = (1 - cos((animation.value + bar.phase) * 2 * pi)) / 2;
      final height = bar.base + bar.travel * wave;
      final x = size.width / 2 + (index - 1) * stride - barWidth / 2;
      final shape = RRect.fromRectAndRadius(Rect.fromLTWH(x, (size.height - height) / 2, barWidth, height), cap);
      canvas.drawRRect(shape, fill);
    }
  }

  @override
  bool shouldRepaint(covariant _PlayingIndicatorPainter oldDelegate) =>
      oldDelegate.animation != animation || oldDelegate.onLight != onLight;
}
