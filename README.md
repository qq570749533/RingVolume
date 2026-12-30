# 铃声音量

铃声音量：控制中心音量长按增加铃声滑条、百分比与静音切换（thin arm64e）

## 基本信息

- 包名：`com.fan.ring`
- 当前版本：`1.9`
- 架构：`iphoneos-arm64e`
- 依赖：`mobilesubstrate, firmware (>= 15.0)`
- 构建：GitHub Actions，Intel 免 brew（macos-15-intel）

## 详细说明

在控制中心系统音量模块里追加一条铃声音量滑条 + 铃铛静音切换，注入
`com.apple.springboard`。面向 Dopamine 等 rootless 越狱，arm64e 单切片。

## 行为

- 挂载到 `MRUVolumeViewController` 的音量视图，展开态在媒体卡右侧并排追加铃声卡。
- 铃声音量读写走 `AVSystemController sharedAVSystemController`，类别 `Ringtone`。
- 铃声静音经初始化钩子捕获 `SBRingerControl`（兜底 `SBControlCenterRingerSwitchController` /
  `SBSoundController` / `SBVolumeControl` 一层对象 ivar 解析）；点按铃铛切换静音，
  滑条拖到 0% 联动静音、离开 0% 恢复，铃铛在 `bell.fill` / `bell.slash.fill` 间切换。
- 头部喇叭按非空标签识别真喇叭，挂到外层 overlay 脱离补位动画后钉在媒体卡上方；
  铃铛挂铃声卡上方同行。

## 打包方式

`build.sh` 用 clang 编单切片 **arm64e** dylib（libobjc 原生运行时，不链接
CydiaSubstrate / Logos），再手搓 deb。CI 为 macOS runner，产物 artifact `RingVolume-deb`。

```
RingVolume.m                     挂载、模型层与 hook
RingVolumeRingerSliderView.h/.m  铃铛 + 滑条 + 百分比标签视图
RingVolumePrivate.h              用到的系统私有接口声明
RingVolume.plist                 Filter → Bundles → com.apple.springboard
control                          deb 元数据
build.sh                         clang 编译 + dpkg-deb 打包
.github/workflows/build.yml       CI：macos-latest，ldid + dpkg
```

## 备注

- 最低部署版本 15.0，编译走 16.5 SDK。
- `MRU*` 为 16.5 MediaControls 内部类，按名解析；若设备上类名/层级不同，挂载会静默
  不生效，需结合真机视图树调整查找逻辑。
