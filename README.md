# RingVolume（铃声音量）

在控制中心系统音量模块里追加一条铃声音量滑条 + 铃铛静音切换，注入
`com.apple.springboard`。面向 Dopamine 等 rootless 越狱，arm64e 单切片。

> 首版为系统模块嫁接（graft）实现，滑条位置/外观需在真机上按反馈迭代。

## 行为

- 挂载到 `MRUVolumeViewController` 的现有音量视图下方，追加铃声滑条。
- 铃声音量读写走 `AVSystemController sharedAVSystemController`，类别 `RingerVolume`。
- 铃声静音走 `SBVolumeControl sharedInstance → ringerControl`（`SBRingerControl`），
  点按铃铛切换静音并刷新图标。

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
