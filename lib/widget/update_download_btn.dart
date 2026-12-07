import 'dart:io';

import 'package:easy_tv_live/provider/download_provider.dart';
import 'package:easy_tv_live/tv/tv_panel_style.dart';
import 'package:easy_tv_live/util/env_util.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../generated/l10n.dart';

class UpdateDownloadBtn extends StatefulWidget {
  final String apkUrl;

  const UpdateDownloadBtn({super.key, this.apkUrl = ''});

  @override
  State<UpdateDownloadBtn> createState() => _UpdateDownloadBtnState();
}

class _UpdateDownloadBtnState extends State<UpdateDownloadBtn> {
  bool _isFocusDownload = true;
  double btnWidth = EnvUtil.isTV() ? 400 : 260;

  @override
  Widget build(BuildContext context) {
    final isTV = EnvUtil.isTV();
    return Consumer<DownloadProvider>(
      builder: (BuildContext context, DownloadProvider provider, Widget? child) {
        return provider.isDownloading
            ? ClipRRect(
                borderRadius: isTV ? BorderRadius.zero : BorderRadius.circular(44),
                child: SizedBox(
                  height: 44,
                  width: btnWidth,
                  child: Stack(
                    clipBehavior: Clip.hardEdge,
                    alignment: Alignment.center,
                    children: [
                      Positioned.fill(
                        child: LinearProgressIndicator(
                          value: provider.progress,
                          backgroundColor: isTV ? TvPanelStyle.raised : Colors.redAccent.withValues(alpha: 0.2),
                          color: isTV ? Colors.white30 : Colors.redAccent,
                        ),
                      ),
                      Text('下载中...${(provider.progress * 100).toStringAsFixed(1)}%', style: const TextStyle(color: Colors.white)),
                    ],
                  ),
                ),
              )
            : child!;
      },
      child: ElevatedButton(
        style: ElevatedButton.styleFrom(
          fixedSize: Size(btnWidth, 44),
          shape: isTV ? const RoundedRectangleBorder() : null,
          textStyle: isTV ? TvPanelStyle.settingsAction : null,
          backgroundColor: isTV
              ? (_isFocusDownload ? TvPanelStyle.focusFill : TvPanelStyle.raised)
              : (_isFocusDownload ? Colors.redAccent : Colors.redAccent.withValues(alpha: 0.3)),
          foregroundColor: isTV && _isFocusDownload ? TvPanelStyle.focusText : TvPanelStyle.text,
          elevation: _isFocusDownload && !isTV ? 10 : 0,
          overlayColor: Colors.transparent,
        ),
        autofocus: true,
        onFocusChange: (bool isFocus) {
          setState(() {
            _isFocusDownload = isFocus;
          });
        },
        onPressed: () {
          if (Platform.isAndroid) {
            context.read<DownloadProvider>().downloadApk(widget.apkUrl);
          } else {
            Navigator.of(context).pop(true);
          }
        },
        child: Text(S.current.update),
      ),
    );
  }
}
