import 'dart:math';

import 'package:easy_tv_live/entity/sub_scribe_model.dart';
import 'package:easy_tv_live/setting/setting_beautify_page.dart';
import 'package:easy_tv_live/setting/setting_font_page.dart';
import 'package:easy_tv_live/setting/setting_remote.dart';
import 'package:easy_tv_live/setting/subscribe_page.dart';
import 'package:easy_tv_live/util/check_version_util.dart';
import 'package:easy_tv_live/util/env_util.dart';
import 'package:flutter/material.dart';

import 'tv_panel_style.dart';

class TvSettingPage extends StatefulWidget {
  const TvSettingPage({super.key, this.onRefreshSubscription});

  final Future<SubscriptionRefreshResult> Function()? onRefreshSubscription;

  @override
  State<TvSettingPage> createState() => _TvSettingPageState();
}

class _TvSettingPageState extends State<TvSettingPage> {
  int _selectedIndex = 0;
  int? _focusedIndex;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isTV = EnvUtil.isTV();
    final screenWidth = MediaQuery.sizeOf(context).width;
    final panelWidth = isTV
        ? min(screenWidth, max(620.0, screenWidth * 0.78))
        : screenWidth;
    final pages = [
      (
        '订阅资源',
        SubScribePage(isTV: true, onRefreshSubscription: widget.onRefreshSubscription),
      ),
      ('字体设置', const SettingFontPage(isTV: true)),
      (
        CheckVersionUtil.latestVersionEntity == null ? '实验设置' : '实验设置 · 有更新',
        const SettingBeautifyPage(),
      ),
      ('远程配置', const SettingRemote()),
    ];
    final buttonStyle = ButtonStyle(
      shape: const WidgetStatePropertyAll(RoundedRectangleBorder()),
      textStyle: const WidgetStatePropertyAll(TvPanelStyle.settingsAction),
      backgroundColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.focused)
            ? TvPanelStyle.focusFill
            : Colors.transparent,
      ),
      foregroundColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) {
          return TvPanelStyle.mutedText;
        }
        return states.contains(WidgetState.focused)
            ? TvPanelStyle.focusText
            : TvPanelStyle.text;
      }),
      overlayColor: const WidgetStatePropertyAll(Colors.white12),
    );
    final neutralScheme = ColorScheme.fromSeed(
      seedColor: TvPanelStyle.text,
      brightness: Brightness.dark,
      dynamicSchemeVariant: DynamicSchemeVariant.monochrome,
    );
    final settingsTheme = theme.copyWith(
      scaffoldBackgroundColor: Colors.transparent,
      colorScheme: neutralScheme.copyWith(
        primary: TvPanelStyle.text,
        onPrimary: TvPanelStyle.focusText,
        onSurface: TvPanelStyle.text,
        onSurfaceVariant: TvPanelStyle.secondaryText,
        surfaceTint: Colors.transparent,
      ),
      textTheme: theme.textTheme
          .apply(bodyColor: TvPanelStyle.text, displayColor: TvPanelStyle.text)
          .copyWith(
            bodyLarge: theme.textTheme.bodyLarge?.merge(
              TvPanelStyle.settingsItem,
            ),
            bodyMedium: theme.textTheme.bodyMedium?.merge(
              TvPanelStyle.settingsBody,
            ),
            bodySmall: theme.textTheme.bodySmall?.merge(
              TvPanelStyle.settingsNote,
            ),
          ),
      listTileTheme: const ListTileThemeData(
        shape: RoundedRectangleBorder(),
        titleTextStyle: TvPanelStyle.settingsItem,
        subtitleTextStyle: TvPanelStyle.settingsNote,
        leadingAndTrailingTextStyle: TvPanelStyle.settingsBody,
      ),
      textSelectionTheme: const TextSelectionThemeData(
        cursorColor: TvPanelStyle.text,
        selectionColor: Colors.white30,
        selectionHandleColor: TvPanelStyle.text,
      ),
      focusColor: Colors.white24,
      dividerColor: Colors.white12,
      appBarTheme: theme.appBarTheme.copyWith(
        backgroundColor: Colors.transparent,
        foregroundColor: TvPanelStyle.text,
        titleTextStyle: theme.textTheme.titleLarge?.merge(
          TvPanelStyle.settingsTitle,
        ),
        centerTitle: false,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        elevation: 0,
      ),
      textButtonTheme: TextButtonThemeData(style: buttonStyle),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: buttonStyle.copyWith(
          elevation: const WidgetStatePropertyAll(0),
          backgroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.focused)
                ? TvPanelStyle.focusFill
                : TvPanelStyle.raised,
          ),
        ),
      ),
    );
    final page = Theme(
      data: settingsTheme,
      child: Material(
        type: MaterialType.transparency,
        child: SafeArea(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: min(panelWidth * 0.26, 192.0),
                child: Column(
                  children: [
                    const Padding(
                      padding: EdgeInsets.fromLTRB(14, 17, 14, 8),
                      child: Text('设置', style: TvPanelStyle.settingsTitle),
                    ),
                    Expanded(
                      child: Center(
                        child: ListView.builder(
                          shrinkWrap: true,
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          itemCount: pages.length,
                          itemBuilder: (context, index) {
                            final focused = _focusedIndex == index;
                            final selected = _selectedIndex == index;
                            final foreground = focused
                                ? TvPanelStyle.focusText
                                : TvPanelStyle.text;
                            return Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: ListTile(
                                autofocus: index == 0,
                                selected: selected,
                                dense: true,
                                minTileHeight: 44,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                ),
                                title: Text(
                                  pages[index].$1,
                                  textAlign: TextAlign.center,
                                  style: TvPanelStyle.settingsItem.copyWith(
                                    color: foreground,
                                  ),
                                ),
                                tileColor: focused
                                    ? TvPanelStyle.focusFill
                                    : Colors.transparent,
                                selectedTileColor: focused
                                    ? TvPanelStyle.focusFill
                                    : TvPanelStyle.selected,
                                textColor: foreground,
                                selectedColor: foreground,
                                focusColor: Colors.transparent,
                                onFocusChange: (hasFocus) {
                                  setState(() {
                                    if (hasFocus) {
                                      _focusedIndex = index;
                                    } else if (_focusedIndex == index) {
                                      _focusedIndex = null;
                                    }
                                  });
                                },
                                onTap: () =>
                                    setState(() => _selectedIndex = index),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.all(14),
                      child: Text(
                        '版本 ${CheckVersionUtil.version}',
                        style: TvPanelStyle.settingsNote,
                      ),
                    ),
                  ],
                ),
              ),
              const VerticalDivider(width: 1, thickness: 1),
              Expanded(child: pages[_selectedIndex].$2),
            ],
          ),
        ),
      ),
    );
    return Align(
      alignment: Alignment.centerLeft,
      child: SizedBox(
        width: panelWidth,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: TvPanelStyle.gradient,
            color: isTV ? null : TvPanelStyle.surface,
          ),
          child: isTV
              ? Localizations.override(
                  context: context,
                  locale: const Locale('zh', 'CN'),
                  child: page,
                )
              : page,
        ),
      ),
    );
  }
}
