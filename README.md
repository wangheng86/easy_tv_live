# EasyIPTV · 电视

面向 Android TV 遥控器操作的 IPTV 播放器，安装后显示为「电视」。本分支基于 [aiyakuaile/easy_tv_live（极简 TV）](https://github.com/aiyakuaile/easy_tv_live) 二次开发，重点适配索尼 BRAVIA X9500G 和小米 MiTV-MFTR0。

[原项目说明](https://github.com/aiyakuaile/easy_tv_live/blob/main/README.md) · [原项目贡献者](https://github.com/aiyakuaile/easy_tv_live/graphs/contributors) · [English](README-en.md)

## 遥控器交互预览

### 浏览其他频道，当前节目继续播放

![正在播放 86 台第一剧场，焦点移到 87 台风云音乐，右侧同步显示风云音乐的节目单](docs/screenshots/channel-guide.png)

图中 **86 台「第一剧场」仍在播放**，台名旁的声波图标标出播放位置。按下方向键后，白色焦点移到 **87 台「风云音乐」**，右侧随即显示它的节目单。按确认键才会换台，浏览时可以继续看原来的节目。

频道与节目行等高，焦点保持在屏幕中线。上下键在当前分类内循环，切回分类时会回到上次停留的频道。收起列表后，上下键就能跨分类换台。

### 在节目单中直接选择回看

![第 23 集正在直播，焦点停在带有橙色可回看标签的第 22 集](docs/screenshots/catchup.png)

按右键进入节目单，再按上键选中上一集。图中第 22 集右侧出现橙色 **可回看** 标签，第 23 集仍有在播图标，行内浅色填充显示直播进度。标签和图标共用右侧位置，移动焦点时行高保持不变。

### 全屏回看，一键返回直播

![第 22 集全屏回看，右上角为橙色回看状态，底部显示已播放 36 秒及总时长](docs/screenshots/seek.png)

确认回看后，频道列表和节目单同时收起。右上角的状态点从直播的绿色变为回看的橙色。按左右键时，底部显示节目名、进度和总时长。单击移动 5 秒，双击跳转 30 秒，长按连续移动。按 **返回键** 即可回到同频道直播。

### 在频道行内调整画幅

![第一剧场下方展开原生、强制 16:9 和强制 4:3 三个选项，焦点停在强制 16:9](docs/screenshots/aspect-ratio.png)

在频道列按 **菜单键**，画幅选项直接在当前行下方展开。用左右键选择原生、强制 16:9 或强制 4:3，确认后按频道保存。遇到画面被拉伸的频道时，可以单独修正，其他频道保持原样。

以上截图来自 Android TV API 34 ARM64 模拟器，分辨率为 1920 × 1080。节目画面和台标仅用于展示播放器交互，相关权利归原权利人所有。

## 开始观看

1. 按菜单键打开「设置」，进入「IPTV订阅」，添加电视可以访问的 M3U 或 TXT 地址。TV 版预设的是开发环境的局域网地址，在其他网络中请换成自己的订阅。
2. 按确认键打开频道列表。移动焦点即可浏览右侧节目单，按确认键才会换台。
3. 想回看时，向右进入节目单，选择带「可回看」标签的节目并确认。全屏回看时按返回键即可回到同频道直播。

节目单和回看分别依赖 XMLTV 数据和服务商的回看能力。只有节目单时可以浏览节目，但无法据此生成历史视频。

### M3U 示例

将示例地址换成有权使用的服务地址。用 `x-tvg-url` 指定节目单，让频道的 `tvg-id` 与 XMLTV 的频道 ID 对应。刷新 M3U 订阅时会同步更新节目单。

```m3u
#EXTM3U x-tvg-url="https://example.com/guide.xml.gz"
#EXTINF:-1 tvg-id="demo.hd" tvg-name="示例频道" group-title="本地",示例频道 HD
https://example.com/live/demo/index.m3u8
```

订阅地址可通过 `ua` 指定 User-Agent，通过 `tl` 设置显示名称。含账号或临时令牌的播放列表请保存在本地。

## 遥控器

| 场景 | 按键 | 操作 |
| --- | --- | --- |
| 全屏直播 | 上下键、频道加减键 | 跨分类循环换台 |
| 全屏直播 | 数字键 | 输入频道号换台 |
| 全屏直播 | 左右键 | 不切换播放源 |
| 全屏播放 | 确认键 / 菜单键 | 打开频道列表 / 打开设置 |
| 频道列表 | 左右键 | 在分类、频道和节目单之间移动 |
| 频道列表 | 上下键 | 在当前分类内循环，切回分类时恢复上次焦点 |
| 频道列 | 菜单键 | 展开该频道的画幅选项，可选原生、16:9 或 4:3 |
| 全屏回看 | 左右键 | 单击移动 5 秒，双击移动 30 秒，长按连续移动 |
| 全屏回看 | 返回键 | 返回同频道直播 |

确认换台或开始回看后，列表自动收起。默认闲置 30 秒也会收起，可在「设置 → 实验设置」调整。

## 播放与缓存

- **启动与换台**　优先读取已缓存的频道列表。索尼 MT5893 播放路径并行请求 HLS 数据和准备硬件解码器，换台时用黑屏遮住旧画面，等待新频道首帧。详见[索尼换台策略、清单缓存和部署记录](docs/sony-hls-bplus.md)。
- **节目单**　将 XMLTV 数据建立为按频道读取的二进制索引，减少打开列表时的解析和内存开销。实现见 [EPG 索引](lib/util/epg_index.dart) 和 [缓存管理](lib/util/epg_util.dart)。
- **桌面预览**　直播首帧后在本机保存最近频道、播放地址和 User-Agent，再异步补充节目单。回看不会覆盖直播记录。[只读接口](android/app/src/main/kotlin/com/aiyakuaile/tvlive/LastLiveProvider.kt) 仅允许同签名的 `com.aiyakuaile.easyhome` 读取。独立使用播放器无需安装轻桌面。

## 构建 Android TV 版

准备 Flutter、JDK 17 和 Android SDK 36。TV 界面由编译参数 `isTV=true` 启用。

```sh
flutter pub get
flutter test
flutter build apk --debug --dart-define=isTV=true
```

调试包位于 `build/app/outputs/flutter-apk/app-debug.apk`。连接模拟器或电视后，可用 `flutter run --dart-define=isTV=true` 调试。X9500G 的 32 位精简 Profile 包可用 [专用脚本](tool/build_x9500g_lite.sh) 构建。

## 来源与许可

感谢 [aiyakuaile](https://github.com/aiyakuaile) 和极简 TV 的所有贡献者。本分支修改了电视界面、遥控器交互、播放链路、节目单缓存、回看和桌面预览。其他平台的说明和发布包请参阅[原项目](https://github.com/aiyakuaile/easy_tv_live)。原项目还提供[远程配置工具](https://aiyakuaile.github.io/tv-setting)和[字体项目](https://github.com/aiyakuaile/easy_tv_font)，其公共频道列表来自 [IPTV-org](https://github.com/iptv-org/iptv)。

本分支沿用原项目的 [CC BY-NC-SA 4.0](https://creativecommons.org/licenses/by-nc-sa/4.0/) 许可，要求署名、非商业使用并以相同方式共享。详见 [LICENSE](LICENSE)。
