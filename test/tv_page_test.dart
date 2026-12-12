import 'package:easy_tv_live/entity/play_channel_list_model.dart';
import 'package:easy_tv_live/provider/download_provider.dart';
import 'package:easy_tv_live/provider/theme_provider.dart';
import 'package:easy_tv_live/setting/setting_beautify_page.dart';
import 'package:easy_tv_live/tv/sony_tv_playback.dart';
import 'package:easy_tv_live/tv/tv_channel_drawer_page.dart';
import 'package:easy_tv_live/tv/tv_page.dart';
import 'package:easy_tv_live/util/check_version_util.dart';
import 'package:easy_tv_live/util/epg_util.dart';
import 'package:easy_tv_live/util/m3u_util.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';
import 'package:xml/xml.dart';

class _ReplayController extends VideoPlayerController {
  _ReplayController()
    : super.networkUrl(Uri.parse('https://example.test/replay.m3u8')) {
    value = const VideoPlayerValue(
      duration: Duration(minutes: 2),
      position: Duration(minutes: 1),
      isInitialized: true,
      isPlaying: true,
      size: Size(1280, 720),
    );
  }

  final seeks = <Duration>[];

  @override
  Future<void> seekTo(Duration position) async {
    seeks.add(position);
    value = value.copyWith(position: position);
  }
}

class _RouteObserver extends NavigatorObserver {
  final routes = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    routes.add(route);
  }
}

void main() {
  test(
    'programme progress handles live time, replay position and midnight',
    () {
      final start = DateTime.utc(2026, 12, 7, 23, 45);
      final end = DateTime.utc(2026, 12, 8, 0, 15);
      final programme = EpgData(startAt: start, endAt: end);
      expect(programme.liveProgressAt(DateTime.utc(2026, 12, 8)), 0.5);
      expect(programme.replayProgressAt(const Duration(minutes: 9)), 0.3);
      expect(programme.replayProgressAt(const Duration(hours: 1)), 1.0);
      final legacy = EpgData(start: '23:45', end: '00:15');
      expect(legacy.liveProgressAt(DateTime(2026, 12, 8)), 0.5);
      expect(legacy.replayProgressAt(const Duration(minutes: 9)), isNull);
    },
  );
  test(
    'XMLTV channel logos prioritize IDs and resolve relative image URLs',
    () {
      final logos = EpgChannelLogos()
        ..readXml(
          XmlDocument.parse('''
        <tv>
          <channel id="cctv-main">
            <display-name>央视综合</display-name>
            <icon src="file:///ignored.png"/>
            <icon src="/icons/cctv.png"/>
          </channel>
          <channel id="without-logo"><display-name>未知频道</display-name></channel>
          <channel id="similar">
            <display-name>CCTV-1HD</display-name>
            <icon src="https://images.example.com/other.png"/>
          </channel>
        </tv>
      '''),
          Uri.parse('https://guide.example.com/feeds/list.xml'),
        );
      final expected = Uri.parse('https://guide.example.com/icons/cctv.png');
      expect(
        logos.forChannel(Channel(id: 'cctv-main', title: 'CCTV-1HD')),
        expected,
      );
      expect(logos.forChannel(Channel(title: '央视综合')), expected);
      expect(logos.forChannel(Channel(id: 'without-logo')), isNull);
    },
  );

  testWidgets('TV channel details split the resolution from the channel name', (
    tester,
  ) async {
    final theme = ThemeProvider();
    final selected = <Channel?>[];
    addTearDown(theme.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ChangeNotifierProvider.value(
          value: theme,
          child: TvPage(
            channelSerialNum: 1,
            isPlaying: true,
            onTapChannel: selected.add,
            channelListModel: PlayChannelListModel(
              playList: [
                PlayModel(
                  group: 'CCTV',
                  channel: [
                    Channel(
                      serialNum: 1,
                      title: 'CCTV-16 4K',
                      logo: 'https://guide.example.com/cctv16.png',
                    ),
                    Channel(serialNum: 2, title: 'CCTV-4K'),
                    Channel(serialNum: 3, title: '东方卫视HD'),
                    for (var i = 4; i < 20; i++)
                      Channel(serialNum: i, title: '示例频道 $i'),
                    Channel(serialNum: 20, title: '分类末台'),
                  ],
                ),
                PlayModel(
                  group: '本地（上海）',
                  channel: [
                    for (var i = 1; i <= 14; i++)
                      Channel(serialNum: 20 + i, title: '上海示例频道 $i'),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    tester.state<ScaffoldState>(find.byType(Scaffold)).openDrawer();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final title = find.text('CCTV-16');
    expect(tester.widget<Text>(title).style?.fontSize, 17);
    final viewportCenter = tester
        .getCenter(find.byType(TVChannelDrawerPage))
        .dy;
    expect(tester.getCenter(title).dy, closeTo(viewportCenter, 0.1));
    expect(
      tester.getCenter(find.text('1')).dx,
      lessThan(tester.getCenter(title).dx),
    );
    expect(find.text('4K'), findsNWidgets(2));
    expect(find.text('CCTV-4K'), findsOneWidget);
    expect(find.text('东方卫视'), findsOneWidget);
    expect(find.text('HD'), findsOneWidget);
    expect(
      find.byWidgetPredicate((widget) {
        if (widget is! Image || widget.image is! ResizeImage) return false;
        final provider = (widget.image as ResizeImage).imageProvider;
        return provider is AssetImage &&
            provider.assetName == 'assets/channel_logos/CCTV-16 4K.png';
      }),
      findsOneWidget,
    );
    expect(
      find.byWidgetPredicate((widget) {
        if (widget is! Image || widget.image is! ResizeImage) return false;
        final provider = (widget.image as ResizeImage).imageProvider;
        return provider is NetworkImage && provider.url.endsWith('/cctv16.png');
      }),
      findsNothing,
    );
    expect(find.textContaining('节目单 ·'), findsNothing);
    final playing = find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.label == '正在播放',
    );
    expect(playing, findsOneWidget);
    expect(find.text('在播'), findsNothing);
    expect(
      tester.getTopLeft(find.text('4K').first).dx -
          tester.getTopRight(playing).dx,
      closeTo(11, 0.1),
    );
    final qualityRight = tester.getTopRight(find.text('4K').first).dx;
    expect(
      tester.getTopRight(find.text('4K').last).dx,
      closeTo(qualityRight, 0.1),
    );
    expect(tester.getTopRight(find.text('HD')).dx, closeTo(qualityRight, 0.1));
    expect(
      tester.getCenter(playing).dy,
      closeTo(tester.getCenter(title).dy, 0.1),
    );
    final lastChannel = find.text('分类末台');
    final rowSpacing =
        tester.getCenter(title).dy - tester.getCenter(lastChannel).dy;
    expect(rowSpacing, closeTo(60, 0.1));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 220));
    expect(tester.getCenter(lastChannel).dy, closeTo(viewportCenter, 0.1));
    expect(
      tester.getCenter(title).dy,
      closeTo(viewportCenter + rowSpacing, 0.1),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 220));
    expect(tester.getCenter(title).dy, closeTo(viewportCenter, 0.1));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 220));
    expect(
      tester.getCenter(find.text('CCTV-4K')).dy,
      closeTo(viewportCenter, 0.1),
    );
    expect(
      tester.getTopRight(find.text('4K').first).dx,
      closeTo(qualityRight, 0.1),
    );
    expect(
      tester.getCenter(playing).dy,
      closeTo(tester.getCenter(title).dy, 0.1),
    );
    Future<void> move(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 220));
    }

    await move(LogicalKeyboardKey.arrowLeft);
    await move(LogicalKeyboardKey.arrowDown);
    expect(
      tester.getCenter(find.text('上海示例频道 1')).dy,
      closeTo(viewportCenter, 0.1),
    );
    await move(LogicalKeyboardKey.arrowRight);
    await move(LogicalKeyboardKey.arrowDown);
    expect(
      tester.getCenter(find.text('上海示例频道 2')).dy,
      closeTo(viewportCenter, 0.1),
    );
    await move(LogicalKeyboardKey.arrowLeft);
    await move(LogicalKeyboardKey.arrowUp);
    expect(
      tester.getCenter(find.text('CCTV-4K')).dy,
      closeTo(viewportCenter, 0.1),
    );
    await move(LogicalKeyboardKey.arrowDown);
    expect(
      tester.getCenter(find.text('上海示例频道 2')).dy,
      closeTo(viewportCenter, 0.1),
    );
    await move(LogicalKeyboardKey.arrowRight);
    await move(LogicalKeyboardKey.channelDown);
    await move(LogicalKeyboardKey.channelDown);
    expect(
      tester.getCenter(find.text('上海示例频道 14')).dy,
      closeTo(viewportCenter, 0.1),
    );
    expect(lastChannel, findsNothing);
    await move(LogicalKeyboardKey.channelUp);
    expect(
      tester.getCenter(find.text('上海示例频道 1')).dy,
      closeTo(viewportCenter, 0.1),
    );
    await move(LogicalKeyboardKey.select);
    expect(selected.single?.title, '上海示例频道 1');
    expect(
      tester.state<ScaffoldState>(find.byType(Scaffold)).isDrawerOpen,
      isFalse,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 150));
  });

  testWidgets(
    'channel keys wrap across groups and respond on press without a channel name banner',
    (tester) async {
      final oldMap = Map.of(M3uUtil.serialNumMap);
      final first = Channel(
        serialNum: 1,
        groupIndex: 0,
        channelIndex: 0,
        title: '第一频道',
      );
      final next = Channel(
        serialNum: 2,
        groupIndex: 1,
        channelIndex: 0,
        title: '第二频道',
      );
      final last = Channel(
        serialNum: 3,
        groupIndex: 1,
        channelIndex: 1,
        title: '第三频道',
      );
      final playlist = PlayChannelListModel(
        playList: [
          PlayModel(group: '第一分类', channel: [first]),
          PlayModel(group: '第二分类', channel: [next, last]),
        ],
      );
      M3uUtil.serialNumMap
        ..clear()
        ..addAll({'1': first, '2': next, '3': last});
      addTearDown(() {
        M3uUtil.serialNumMap
          ..clear()
          ..addAll(oldMap);
      });
      final selected = <Channel?>[];
      var current = first;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) => TvPage(
              channelSerialNum: current.serialNum!,
              channelListModel: playlist,
              onTapChannel: (channel) {
                selected.add(channel);
                setState(() => current = channel!);
              },
            ),
          ),
        ),
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      expect(selected, isEmpty);
      expect(
        tester.state<ScaffoldState>(find.byType(Scaffold)).isDrawerOpen,
        isFalse,
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(selected, [last]);
      expect(find.textContaining('第二频道'), findsNothing);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
      expect(selected, [last]);

      await tester.pump(const Duration(milliseconds: 500));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(selected, [last, first]);

      await tester.pump(const Duration(milliseconds: 500));
      await tester.sendKeyEvent(LogicalKeyboardKey.channelDown);
      await tester.pump();
      expect(selected, [last, first, last]);

      await tester.pump(const Duration(milliseconds: 500));
      await tester.sendKeyEvent(LogicalKeyboardKey.channelUp);
      await tester.pump();
      expect(selected, [last, first, last, first]);

      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.pump();
      expect(find.text('2'), findsOneWidget);
      expect(tester.getTopLeft(find.text('2')).dy, 30);
      await tester.pump(const Duration(seconds: 2));
      expect(selected, [last, first, last, first, next]);
      expect(find.text('2'), findsNothing);
      expect(find.textContaining('第二频道'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('TV starts with a centered icon and has no channel-switch text', (
    tester,
  ) async {
    Widget tv({required bool starting, String message = ''}) => MaterialApp(
      home: TvPage(
        channelSerialNum: 1,
        isStarting: starting,
        toastString: message,
      ),
    );
    await tester.pumpWidget(tv(starting: true));
    final startupIcon = find.descendant(
      of: find.byWidgetPredicate(
        (widget) =>
            widget is Semantics && widget.properties.label == '「电视」正在启动',
      ),
      matching: find.byType(CustomPaint),
    );
    expect(startupIcon, findsOneWidget);
    expect(find.text('正在换台'), findsNothing);
    expect(
      tester.getCenter(startupIcon),
      tester.getCenter(find.byType(Scaffold)),
    );
    expect(tester.getSize(startupIcon), const Size.square(112));
    expect(tester.hasRunningAnimations, isTrue);

    await tester.pumpWidget(tv(starting: false));
    expect(startupIcon, findsNothing);
    expect(tester.hasRunningAnimations, isFalse);
    expect(find.byType(Text), findsNothing);
    expect(find.byType(ImageFiltered), findsNothing);

    await tester.pumpWidget(tv(starting: false, message: '播放失败'));
    expect(find.text('播放失败'), findsOneWidget);

    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: TvPage(channelSerialNum: 1, isStarting: true),
        ),
      ),
    );
    expect(startupIcon, findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('TV playing bars move with system transitions disabled', (
    tester,
  ) async {
    final theme = ThemeProvider();
    addTearDown(theme.dispose);
    final channels = PlayChannelListModel(
      playList: [
        PlayModel(
          group: '测试',
          channel: [Channel(serialNum: 1, title: '测试频道')],
        ),
      ],
    );

    Widget tv({required bool isPlaying}) => MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: ChangeNotifierProvider.value(
          value: theme,
          child: TvPage(
            channelSerialNum: 1,
            channelListModel: channels,
            isPlaying: isPlaying,
          ),
        ),
      ),
    );

    List<double> barHeights(String label) {
      final indicator = find.descendant(
        of: find.byWidgetPredicate(
          (widget) => widget is Semantics && widget.properties.label == label,
        ),
        matching: find.byType(CustomPaint),
      );
      final canvas = TestRecordingCanvas();
      final paint = tester.widget<CustomPaint>(indicator);
      paint.painter!.paint(canvas, tester.getSize(indicator));
      return [
        for (final recorded in canvas.invocations)
          if (recorded.invocation.memberName == #drawRRect)
            (recorded.invocation.positionalArguments.first as RRect).height,
      ];
    }

    await tester.pumpWidget(tv(isPlaying: true));
    tester.state<ScaffoldState>(find.byType(Scaffold)).openDrawer();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    final playing = barHeights('正在播放');
    expect(playing, hasLength(3));
    await tester.pump(const Duration(milliseconds: 250));
    expect(barHeights('正在播放'), isNot(playing));

    await tester.pumpWidget(tv(isPlaying: false));
    final paused = barHeights('当前频道');
    expect(paused, hasLength(3));
    await tester.pump(const Duration(milliseconds: 250));
    expect(barHeights('当前频道'), paused);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Sony video Surface starts without a Flutter startup mark', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      _,
    ) async {
      return null;
    });
    final playback = SonyTvPlayback(onFirstFrame: (_) {});
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: TvPage(
            channelSerialNum: 1,
            isStarting: true,
            sonyPlayback: playback,
          ),
        ),
      );
      expect(find.byType(SonyTvSurface), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Semantics && widget.properties.label == '「电视」正在启动',
        ),
        findsNothing,
      );
      expect(tester.hasRunningAnimations, isFalse);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      playback.dispose();
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    }
  });

  testWidgets('playback status fades out and returns in the channel drawer', (
    tester,
  ) async {
    var returnedToLive = false;
    final playlist = PlayChannelListModel(
      playList: [
        'CCTV',
        '本地（上海）',
        '卫视',
        '扩展频道',
      ].map((name) => PlayModel(group: name)).toList(),
    );

    Widget tv({EpgData? catchup}) {
      return MaterialApp(
        home: ChangeNotifierProvider(
          create: (_) => ThemeProvider(),
          child: TvPage(
            channelSerialNum: 1,
            channelListModel: playlist,
            catchupProgramme: catchup,
            onReturnToLive: () => returnedToLive = true,
          ),
        ),
      );
    }

    await tester.pumpWidget(tv());
    expect(find.text('直播'), findsOneWidget);
    final badge = find.byKey(const ValueKey('tv-playback-status'));
    final liveBadge = tester.getRect(badge);
    final screen = tester.getRect(find.byType(Scaffold));
    expect(liveBadge.right, screen.right - 24);
    expect(liveBadge.top, screen.top + 20);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('直播'), findsNothing);

    final scaffold = tester.state<ScaffoldState>(find.byType(Scaffold));
    scaffold.openDrawer();
    await tester.pumpAndSettle();
    expect(find.text('直播'), findsOneWidget);
    expect(tester.getRect(badge), liveBadge);
    final drawerBounds = tester.getRect(find.byType(TVChannelDrawerPage));
    expect(
      tester.getRect(find.byType(ListView)).bottom,
      closeTo(drawerBounds.bottom, 0.1),
    );
    expect(
      tester.getTopLeft(find.text('直播')).dx,
      greaterThan(drawerBounds.right),
    );
    expect(
      tester.getCenter(find.text('暂无节目单')).dy,
      closeTo(tester.getCenter(find.byType(TVChannelDrawerPage)).dy, 0.1),
    );
    final firstGroup = tester.getCenter(find.text('CCTV')).dy;
    final lastGroup = tester.getCenter(find.text('扩展频道')).dy;
    expect(
      (firstGroup + lastGroup) / 2,
      closeTo(tester.getCenter(find.byType(ListView)).dy, 1),
    );

    scaffold.closeDrawer();
    await tester.pumpAndSettle();
    expect(find.text('直播'), findsNothing);

    await tester.pumpWidget(tv(catchup: EpgData(title: '示例节目')));
    expect(find.text('回看'), findsOneWidget);
    final replayBadge = tester.getRect(badge);
    expect(replayBadge.topRight, liveBadge.topRight);
    expect(replayBadge.height, liveBadge.height);
    expect(replayBadge.size, liveBadge.size);
    expect(find.text('示例节目'), findsNothing);
    expect(find.textContaining('返回键'), findsNothing);
    expect(find.text('返回直播'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    expect(returnedToLive, isFalse);
    await tester.binding.handlePopRoute();
    expect(returnedToLive, isTrue);
    returnedToLive = false;
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('回看'), findsNothing);
    scaffold.openDrawer();
    await tester.pumpAndSettle();
    expect(find.text('回看'), findsOneWidget);
    expect(find.text('返回直播'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(returnedToLive, isFalse);
    expect(scaffold.isDrawerOpen, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('menu opens settings and live arrows leave the route alone', (
    tester,
  ) async {
    final observer = _RouteObserver();
    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: [observer],
        home: const TvPage(channelSerialNum: 1),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    expect(observer.routes, hasLength(1));
    await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
    expect(observer.routes, hasLength(2));
    expect(observer.routes.last, isA<PageRouteBuilder<bool>>());
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'channel drawer menu sets the focused channel aspect without tuning',
    (tester) async {
      final theme = ThemeProvider();
      addTearDown(theme.dispose);
      final scaffold = GlobalKey<ScaffoldState>();
      final channel = Channel(serialNum: 50, title: '青海卫视HD');
      final selections = <(Channel, ChannelAspectRatio)>[];
      var tuned = false;
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: theme,
          child: MaterialApp(
            home: Scaffold(
              key: scaffold,
              drawer: TVChannelDrawerPage(
                channelCursors: {},
                channelListModel: PlayChannelListModel(
                  playList: [
                    PlayModel(group: '卫视', channel: [channel]),
                  ],
                ),
                onAspectRatioChanged: (channel, mode) =>
                    selections.add((channel, mode)),
                onTapChannel: (_) => tuned = true,
              ),
            ),
          ),
        ),
      );
      scaffold.currentState!.openDrawer();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pump();
      expect(find.text('强制 16:9'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('原生')).dy,
        greaterThan(tester.getBottomLeft(find.text('青海卫视')).dy),
      );
      expect(
        tester.getCenter(find.text('原生')).dy,
        closeTo(tester.getCenter(find.text('强制 4:3')).dy, 0.1),
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('强制 16:9'), findsNothing);
      expect(scaffold.currentState!.isDrawerOpen, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(selections, [(channel, ChannelAspectRatio.standard)]);
      expect(tuned, isFalse);
      expect(scaffold.currentState!.isDrawerOpen, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('TV settings update the channel drawer timeout', (tester) async {
    final isTV = CheckVersionUtil.isTV;
    CheckVersionUtil.isTV = true;
    addTearDown(() => CheckVersionUtil.isTV = isTV);
    final theme = ThemeProvider();
    addTearDown(theme.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: theme),
          ChangeNotifierProvider(create: (_) => DownloadProvider()),
        ],
        child: const MaterialApp(home: SettingBeautifyPage()),
      ),
    );
    final title = find.text('频道列表自动收起');
    final tile = find.ancestor(of: title, matching: find.byType(ListTile));
    final dropdown = find.descendant(
      of: tile,
      matching: find.byType(DropdownButton<int>),
    );
    await tester.ensureVisible(title);
    expect(tester.widget<DropdownButton<int>>(dropdown).value, 30);
    await tester.tap(dropdown);
    await tester.pumpAndSettle();
    await tester.tap(find.text('120 秒').last);
    await tester.pumpAndSettle();
    expect(theme.channelDrawerIdleSeconds, 120);
    expect(tester.widget<DropdownButton<int>>(dropdown).value, 120);
  });

  testWidgets(
    'replay arrows preview single taps, double taps, repeated taps and holds',
    (tester) async {
      final controller = _ReplayController();
      addTearDown(controller.dispose);
      final playlist = PlayChannelListModel(playList: [PlayModel(group: '测试')]);
      final programme = EpgData(title: '回看节目');
      Widget tv(int request) => MaterialApp(
        home: TvPage(
          channelSerialNum: 1,
          channelListModel: playlist,
          catchupProgramme: programme,
          playbackRequest: request,
          controller: controller,
        ),
      );
      await tester.pumpWidget(tv(1));
      final title = find.text('回看节目');
      final progressBar = find.byType(LinearProgressIndicator);
      expect(
        tester.getRect(title).bottom,
        lessThan(tester.getRect(progressBar).top),
      );
      expect(
        tester.widget<LinearProgressIndicator>(progressBar).color,
        Colors.white,
      );
      final screen = tester.getRect(find.byType(Scaffold));
      expect(tester.getRect(find.text('02:00')).bottom, screen.bottom - 12);
      final badge = find.byKey(const ValueKey('tv-playback-status'));
      expect(find.descendant(of: badge, matching: title), findsNothing);
      const right = LogicalKeyboardKey.arrowRight;
      const left = LogicalKeyboardKey.arrowLeft;
      const settle = Duration(milliseconds: 280);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNothing);

      await tester.sendKeyEvent(right);
      await tester.pump();
      expect(find.text('01:05'), findsOneWidget);
      expect(controller.seeks, isEmpty);
      await tester.pump(settle);
      expect(controller.seeks.single.inSeconds, 65);

      await tester.sendKeyEvent(left);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.sendKeyEvent(left);
      await tester.pump(settle);
      expect(controller.seeks.last.inSeconds, 35);

      for (var index = 0; index < 3; index++) {
        await tester.sendKeyEvent(right);
        await tester.pump(const Duration(milliseconds: 80));
      }
      expect(controller.seeks, hasLength(2));
      expect(find.text('00:50'), findsOneWidget);
      await tester.pump(settle);
      expect(controller.seeks.last.inSeconds, 50);

      await tester.sendKeyDownEvent(right);
      await tester.pump(const Duration(milliseconds: 590));
      expect(find.text('01:10'), findsOneWidget);
      expect(controller.seeks, hasLength(3));
      await tester.sendKeyUpEvent(right);
      await tester.pump();
      expect(controller.seeks.last.inSeconds, 70);

      controller.value = controller.value.copyWith(
        position: const Duration(seconds: 2),
      );
      await tester.sendKeyEvent(left);
      await tester.pump(settle);
      expect(controller.seeks.last, Duration.zero);
      await tester.sendKeyEvent(right);
      await tester.pumpWidget(tv(2));
      await tester.pump(settle);
      expect(controller.seeks, hasLength(5));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('unseekable M3U replay keeps the TV controls and programme time', (tester) async {
    const channel = MethodChannel('easyiptv/sony-tv-player');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (_) async => null);
    final playback = SonyTvPlayback(onFirstFrame: (_) {});
    addTearDown(playback.dispose);
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    });

    const duration = Duration(minutes: 30);
    const interval = Duration(milliseconds: 280);
    final starts = <Duration>[];
    var request = 0;
    Future<void> start(Duration offset) => playback.tune(
      ++request,
      Uri.parse('http://gateway/catchup?testOffset=${offset.inSeconds}'),
      catchup: true,
      catchupOffset: offset,
      catchupDuration: duration,
      loadCatchupSegment: (position) {
        starts.add(position);
        return start(position);
      },
    );
    Future<void> receivePosition(int milliseconds, {bool seekable = false, int durationMs = 0}) =>
        messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(MethodCall('state', {
            'request': request,
            'initialized': true,
            'playing': true,
            'positionMs': milliseconds,
            'durationMs': durationMs,
            'seekable': seekable,
            'width': 1920,
            'height': 1080,
          })),
          (_) {},
        );
    await start(Duration.zero);
    await receivePosition(60000);
    await tester.pumpWidget(MaterialApp(
      home: TvPage(
        channelSerialNum: 6,
        channelListModel: PlayChannelListModel(playList: [PlayModel(group: '测试')]),
        catchupProgramme: EpgData(title: 'CCTV-6 回看节目'),
        sonyPlayback: playback,
      ),
    ));
    expect(find.text('CCTV-6 回看节目'), findsOneWidget);
    expect(find.text('01:00'), findsOneWidget);
    expect(find.text('30:00'), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).color, Colors.white);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(interval);
    expect(starts, [const Duration(seconds: 65)]);
    await receivePosition(2000);
    await tester.pump();
    expect(find.text('01:07'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump(interval);
    expect(starts.last, const Duration(seconds: 37));
    expect(starts, hasLength(2));
    expect(calls.where((call) => call.method == 'seekTo'), isEmpty);

    await receivePosition(2000, seekable: true, durationMs: 120000);
    await playback.seekTo(const Duration(seconds: 47));
    expect(calls.last.method, 'seekTo');
    expect(calls.last.arguments, {'request': request, 'positionMs': 10000});
    await playback.seekTo(const Duration(seconds: 20));
    expect(starts.last, const Duration(seconds: 20));
    await playback.tune(++request, Uri.parse('http://gateway/live'), catchup: false);
    expect(playback.isSeekable, isFalse);
    expect(playback.value.duration, Duration.zero);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'channel drawer closes after idle timeout and gives focus back to playback',
    (tester) async {
      final channel = Channel(
        serialNum: 1,
        groupIndex: 0,
        channelIndex: 0,
        title: '当前频道',
      );
      final playlist = PlayChannelListModel(
        playGroupIndex: 0,
        playChannelIndex: 0,
        playList: [
          PlayModel(group: '测试', channel: [channel]),
        ],
      );
      final programme = EpgData(title: '回看节目');
      var returned = false;
      Channel? selected;
      Widget tv({int? timeout}) => MaterialApp(
        home: ChangeNotifierProvider(
          create: (_) => ThemeProvider(),
          child: TvPage(
            channelSerialNum: 1,
            channelListModel: playlist,
            catchupProgramme: programme,
            onTapChannel: (channel) => selected = channel,
            onReturnToLive: () => returned = true,
            channelDrawerIdleSeconds:
                timeout ?? ThemeProvider.defaultChannelDrawerIdleSeconds,
          ),
        ),
      );
      await tester.pumpWidget(tv());
      final scaffold = tester.state<ScaffoldState>(find.byType(Scaffold));
      scaffold.openDrawer();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 25));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(seconds: 29));
      expect(scaffold.isDrawerOpen, isTrue);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(scaffold.isDrawerOpen, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(scaffold.isDrawerOpen, isTrue);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(scaffold.isDrawerOpen, isFalse);
      expect(returned, isFalse);

      await tester.pumpWidget(tv(timeout: 10));
      scaffold.openDrawer();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 9));
      expect(scaffold.isDrawerOpen, isTrue);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(scaffold.isDrawerOpen, isFalse);
      scaffold.openDrawer();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(selected, same(channel));
      expect(scaffold.isDrawerOpen, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
