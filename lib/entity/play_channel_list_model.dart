enum PlayListType { m3u, txt }

class PlayChannelListModel {
  PlayChannelListModel({this.epgUrl, this.type, this.playList, this.playGroupIndex = 0, this.playChannelIndex = 0, this.uaHint});

  PlayChannelListModel.fromJson(dynamic json) {
    playGroupIndex = 0;
    playChannelIndex = 0;
    uaHint = json['uaHint'];
    epgUrl = json['epgUrl'];
    type = PlayListType.values[json['type']];
    if (json['playList'] != null) {
      playList = [];
      json['playList'].forEach((v) {
        playList?.add(PlayModel.fromJson(v));
      });
    }
  }

  String? epgUrl;
  List<PlayModel>? playList;
  PlayListType? type;
  int? playGroupIndex;
  int? playChannelIndex;
  // 自定义UA
  String? uaHint;
}

class PlayModel {
  PlayModel({this.group, this.channel});

  PlayModel.fromJson(dynamic json) {
    group = json['group'];
    if (json['channel'] != null) {
      channel = [];
      json['channel'].forEach((v) {
        channel?.add(Channel.fromJson(v));
      });
    }
  }

  String? group;
  List<Channel>? channel;

  PlayModel copyWith({String? group, List<Channel>? channel}) => PlayModel(group: group ?? this.group, channel: channel ?? this.channel);

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{};
    map['group'] = group;
    if (channel != null) {
      map['channel'] = channel?.map((v) => v.toJson()).toList();
    }
    return map;
  }
}

class M3uCatchupSource {
  const M3uCatchupSource(this.template, {this.playlistUrl, this.days, this.append = false});

  M3uCatchupSource.fromJson(Map<String, dynamic> json)
      : template = json['template'] as String,
        playlistUrl = json['playlistUrl'] as String?,
        days = json['days'] as int?,
        append = json['append'] == true;

  final String template;
  final String? playlistUrl;
  final int? days;
  final bool append;

  Map<String, dynamic> toJson() => {
    'template': template,
    if (playlistUrl != null) 'playlistUrl': playlistUrl,
    if (days != null) 'days': days,
    if (append) 'append': true,
  };
}

class Channel {
  Channel({
    this.id,
    this.tvgName,
    this.logo,
    this.title,
    this.urls,
    this.serialNum,
    this.groupIndex,
    this.channelIndex,
    this.catchupSources,
  });

  Channel.fromJson(dynamic json) {
    id = json['id'];
    tvgName = json['tvgName'];
    logo = json['logo'];
    title = json['title'];
    urls = json['urls'] != null ? json['urls'].cast<String>() : [];
    catchupSources = (json['catchupSources'] as Map<String, dynamic>?)?.map(
      (url, source) => MapEntry(url, M3uCatchupSource.fromJson(source as Map<String, dynamic>)),
    );
    serialNum = json['serialNum'];
    groupIndex = json['groupIndex'];
    channelIndex = json['channelIndex'];
  }
  int? serialNum;
  String? id;
  String? tvgName;
  String? logo;
  String? title;
  List<String>? urls;
  Map<String, M3uCatchupSource>? catchupSources;
  int? groupIndex;
  int? channelIndex;

  Channel copyWith({
    String? id,
    String? tvgName,
    String? logo,
    String? title,
    List<String>? urls,
    int? serialNum,
    int? groupIndex,
    int? channelIndex,
  }) => Channel(
    id: id ?? this.id,
    tvgName: tvgName ?? this.tvgName,
    logo: logo ?? this.logo,
    title: title ?? this.title,
    urls: urls ?? this.urls,
    serialNum: serialNum ?? this.serialNum,
    groupIndex: groupIndex ?? this.groupIndex,
    channelIndex: channelIndex ?? this.channelIndex,
    catchupSources: catchupSources,
  );

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{};
    map['id'] = id;
    if (tvgName != null) map['tvgName'] = tvgName;
    map['logo'] = logo;
    map['title'] = title;
    map['urls'] = urls;
    if (catchupSources != null) {
      map['catchupSources'] = catchupSources!.map((url, source) => MapEntry(url, source.toJson()));
    }
    map['serialNum'] = serialNum;
    map['groupIndex'] = groupIndex;
    map['channelIndex'] = channelIndex;
    return map;
  }
}
