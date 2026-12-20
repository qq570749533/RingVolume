# RingVolume（铃声音量）

在控制中心系统音量模块里复用系统第二条滑条（secondary）作为铃声槽，注入
`com.apple.springboard`。面向 Dopamine 等 rootless 越狱，arm64e 单切片。

> 复用方案：不新建卡片、不重排媒体卡，媒体滑条保持系统原生布局；仅把第二条滑条
> 释放为铃声槽，避开与系统布局拉扯。

## 行为

- 挂载到 `MRUVolumeViewController` 的音量视图；展开态保持 `showSecondarySlider`
  门控打开，把系统第二条滑条作为铃声槽，媒体滑条不做任何 frame/约束改写。
- 铃声音量读写走 `AVSystemController sharedAVSystemController`，类别 `Ringtone`；
  第二条滑条拖动回调 `secondarySliderValueDidChange:` 重定向写入铃声类别。
- 铃声静音经初始化钩子捕获 `SBRingerControl`（兜底 `SBControlCenterRingerSwitchController` /
  `SBSoundController` / `SBVolumeControl` 一层对象 ivar 解析）；短按滑条切换静音，
  滑条拖到 0% 联动静音、离开 0% 恢复，铃铛在 `bell.fill` / `bell.slash.fill` 间切换。

## 打包方式

`build.sh` 用 clang 编单切片 **arm64e** dylib（libobjc 原生运行时，不链接
CydiaSubstrate / Logos），再手搓 deb。CI 为 macOS runner，产物 artifact `RingVolume-deb`。

```
RingVolume.m                     挂载、模型层与 hook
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
