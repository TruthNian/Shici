# 拾词 Shici

拾词是面向 Windows 与 Android 的离线英语词汇学习应用。使用词库查词，按义项安排新学与复习，并通过答题记录了解掌握情况。学习数据保存在设备的 SQLite 数据库。跨设备同步可自行部署。

[下载 1.0.72](https://github.com/TruthNian/Shici/releases/tag/v1.0.72)

Windows 请将 ZIP 完整解压，并在文件夹内运行 `shici.exe`。Android 安装 arm64 APK。本开源版使用独立的安装标识和本地数据目录。

内置样例有 6 个词、36 道原创练习和美式合成语音，可离线试用。需要更多内容时可在设置中导入有权使用的拾词内容包。

生活英语入门词库覆盖 72 个常用词和 86 个义项，配有中文用法、搭配、例句和听辨练习。下载 ZIP 后，在拾词的「设置 → 内容与数据」中直接导入。[下载入门词库](https://github.com/TruthNian/Shici/releases/download/v1.0.72/shici-open-starter-v1.zip) · [制作说明](demo/STARTER.md)

## 从源码构建

使用与 [pubspec.yaml](app/pubspec.yaml) 一致的 Flutter/Dart 工具链。Windows 还需要 Visual Studio 的 C++ 桌面开发组件。Android 需要 SDK 和 JDK。源码内含构建所需的示例包。

```text
cd app
flutter pub get
flutter analyze
flutter test --dart-define=SHICI_SYNC_ENDPOINT=https://sync.example.test
flutter build windows --release
flutter build apk --debug
```

给 Android 发布构建签名时，在本机创建 `app/android/key.properties`，配置自己的 `storeFile`、`storePassword`、`keyAlias` 和 `keyPassword`，再运行 `flutter build apk --release --target-platform android-arm64`。

## 同步与开发

应用默认离线。部署 [自托管 Worker](backend) 后，从已安装的拾词进入「设置 → 设备同步」填写自己的 HTTPS 地址。首台设备需填写管理员创建的设备令牌，随后可用配对码、二维码或配对链接添加其他设备。[连接步骤](backend/self-host-connect.md)

可用 Node.js 22.13 或更新版本运行 `node --test backend/verification/*.test.mjs`。词库示例在 [demo](demo)，脚本 `demo/build_demo.py` 可使用本地 Piper 模型重新生成演示包。

公开仓库是归档发布存档，支持浏览和克隆。原创源码和示例采用 [MIT](LICENSE)，第三方声明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
