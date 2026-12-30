# Repository Guidelines

## 项目概览

XMPlus 是面向 Android 与 Windows 的 Flutter 喜马拉雅第三方客户端，提供发现与搜索、多账号、播放、下载、后台任务及备份恢复。修改时优先复用现有服务与原生集成，不另建平行实现。

## 架构与数据流

- **启动与依赖注入**：`lib/main.dart` 初始化日志、错误上报和桌面窗口；`StartupPage` 打开资料目录、创建并加载 `AppRuntime`，再进入 `MyApp`。`lib/services/app_runtime.dart` 是手工依赖注入与生命周期中心，统一编排账号、缓存、播放、下载、媒体处理和备份的加载、恢复与关闭。新增服务在此接线，不在页面另造实例。
- **界面与状态**：`lib/app.dart` 负责全局主题、窗口、托盘及播放器布局；`lib/pages/shell_page.dart` 提供“发现／听过／下载／设置”导航。页面通过构造参数接收运行时，使用 `ChangeNotifier`、`ValueNotifier`、广播 `Stream` 和局部 `StatefulWidget`，不另引状态框架或全局依赖容器。
- **网络与模型**：页面调用 `runtime.client` 和 `lib/api/xmly_*.dart` 领域适配器；`XmlyClient` 统一处理 Dio、端点白名单、鉴权、签名、取消和重试；响应经 `fromApi`／`fromJson` 转为 `lib/models/xmly_models.dart` 中的模型。不要在页面绕过客户端拼接请求。
- **播放与下载**：`player_service.dart`、`download_service.dart` 和 `media_pipeline.dart` 承担业务流程；界面订阅服务变化。Android 后台任务及 Android／Windows 系统媒体控制由对应平台服务接入。
- **持久化边界**：`lib/storage/app_storage.dart` 管理资料目录、`state.lock`、`state.json` 和状态日志；状态写入走串行 `transaction`。Cookie、token 等秘密经 `CredentialStore`／`FlutterCredentialStore` 保存，不能混入普通状态。

## 关键目录

| 路径 | 修改落点 |
| --- | --- |
| `lib/api/`、`lib/models/` | 喜马拉雅领域接口、请求边界和数据转换 |
| `lib/services/` | 账号、播放、下载、媒体处理、日志、备份及平台能力 |
| `lib/storage/` | 资料状态、事务和安全凭据存储 |
| `lib/pages/`、`lib/common/` | 页面、播放器界面及共享 UI／工具；全局组合见 `lib/app.dart` |
| `packages/xmplus_android_background/` | 本地 Android 后台下载 Flutter 插件 |
| `android/`、`windows/` | 平台入口、权限、原生桥接与构建／安装器配置 |
| `tool/` | 原生媒体供给、打包、方法追踪和发行辅助脚本 |
| `assets/`、`licenses/` | 图标、字体及随包许可证／原生来源材料 |

## 开发命令

以下命令从仓库根目录执行；构建前先满足“运行时与工具偏好”中的工具链与原生供给要求。

```sh
flutter pub get --enforce-lockfile
flutter analyze
dart --disable-dart-dev --packages=.dart_tool/package_config.json tool/check_method_trace.dart
```

格式化只针对改动文件：`dart format <文件>`。方法追踪检查可追加 Dart 文件或目录以缩小范围；不传参数时扫描 `lib/`。准备目标平台原生库后，用 `flutter run -d <设备ID>` 调试。

**Android**：在 Linux x86_64 构建原生媒体，或恢复 CI 的对应 ABI 产物，再在 Android 开发环境编译 APK：

```sh
bash tool/build_android_media.sh
flutter build apk --debug --target-platform android-arm64 --no-pub
flutter build apk --release --split-per-abi --no-pub
```

原生脚本默认构建三个 ABI，可追加 `arm64-v8a`、`armeabi-v7a` 或 `x86_64` 单独构建；写入 `android/app/src/main/jniLibs/`。Release 必须配置正式签名及 CI 使用的编译期参数，不能用 debug 签名代替。

**Windows**：先在 Linux x86_64 构建原生供给，再将供给放到 Windows 开发机的对应目录并打包：

```sh
bash tool/windows-native-build.sh build/windows-native
```

```powershell
powershell -File tool/build_windows.ps1 -NativeSupply build/windows-native
```

原生构建目标目录必须不存在；已有供给可用 `python tool/windows_native_build.py build/windows-native --verify-supply` 校验。CI 的 runtime-only 供给须给打包脚本追加 `-RuntimeOnly`。直接运行 Flutter Windows 命令前，需将 `XMPLUS_NATIVE_SUPPLY` 环境变量设为供给目录的绝对路径。打包默认输出到 `dist/`；运行中的项目客户端会阻止打包。

## 代码约定与常用模式

- 沿用 Dart 格式：文件名 `snake_case.dart`，类型 `PascalCase`，成员 `camelCase`，私有成员加 `_`；现有代码使用单引号与相对导入。依赖通过构造参数传递，优先复用现有模式。
- 可执行方法按 `tool/check_method_trace.dart` 的规则以 `AppLog.instance.trace(...)` 开头；不要随意扩大豁免。日志和错误上报复用 `AppLog.runWithErrorScope`、错误去重及脱敏，避免多层重复记录。
- 业务错误沿用 `XmlyException`、`AccountException`、`StorageException` 等带稳定 `code`／`message` 的异常；界面显示简短中文提示，不吞掉异常或用假成功兜底。
- 异步操作明确 `await`；有意不等待时沿用 `unawaited`，遵守 `unawaited_futures`／`discarded_futures`。页面读取沿用取消 `Future`、`Completer` 和 generation 防旧响应覆盖；下载暂停／取消复用 `DownloadControl.checkpoint`／`stopped`。
- 网络读取复用客户端的 read policy、取消与退避；写请求失败可能是“结果未知”，不能无条件重放。状态修改走存储事务，不另写旁路文件，不私加影响兼容性的校验字段。
- UI 优先参考 PiliPlus。写界面前先考虑易用性、常识、美观及行业惯例；能不加文案就不加，能短就短，不向用户暴露技术细节。

## 重要文件

- `pubspec.yaml`／`pubspec.lock`：版本、SDK、依赖、素材及 Sentry 上传策略；`analysis_options.yaml`：现有分析规则。
- `lib/main.dart`、`lib/pages/startup_page.dart`、`lib/services/app_runtime.dart`：启动与生命周期入口；`lib/api/xmly_client.dart`、`lib/storage/app_storage.dart`：网络和持久化边界。
- `android/settings.gradle.kts`、`android/app/build.gradle.kts`：插件版本、受控依赖补丁、签名与原生库校验；`windows/CMakeLists.txt`、`windows/setup.iss`：Windows 原生供给和安装器。
- `tool/media_sources.json`、`tool/windows_native_sources.json`、`tool/native_sources.json`：当前原生来源锁与构建策略；不要把旧 `tool/ffmpeg_sources.json` 的历史绝对路径当构建输入。
- `.github/workflows/android.yml`、`.github/workflows/native-media.yml`：验证、原生供给、签名与发行的权威流程。`tool/release_version.py` 依赖 `GITHUB_REF`／`GITHUB_OUTPUT`，不是独立的本地版本修改器。

## 运行时与工具偏好

- 使用 Flutter／Dart 与 pub，不使用 Node／Bun 管理应用依赖。根包要求 Dart `>=3.14.0 <4.0.0`、Flutter `>=3.50.4`；CI 固定 Flutter `3.50.4` stable，Windows 打包进一步要求 Dart `3.14.4`。恢复依赖使用 `--enforce-lockfile`；有意升级依赖时同步更新锁文件。
- Android 使用仓库 Gradle wrapper：Gradle `9.9.0`、AGP `9.5.1`、Kotlin `2.4.21`；CI 的 Gradle 运行时是 Temurin Java `25`，应用编译目标是 Java `17`。SDK／target 为 `36`、minSdk 为 `26`、NDK 为 `28.2.13676358`。原生媒体按 API 24 编译不代表 APK 支持 API 24。
- Android 原生构建要求 Linux x86_64、指定 NDK、`jq`／`make`／`tar`／`sha256sum`，x86_64 ABI 还需 `nasm`。Windows 原生供给同样在 Linux 构建，使用 Python `3.11+` 及 native workflow 中的工具链。需要 Linux 时沿用本机 SSH nas／doctor 工作流，不依赖本机虚拟化。
- Windows 应用构建需要 Visual Studio C++／Windows SDK、CMake `3.18+` 与 C++17；供给目录必须包含 `runtime/libmpv-2.dll`。打包另需 Inno Setup 6 和 `XIN_CLIENT_SECRET`；Microsoft Visual C++ v14 x64 Redistributable 不随包附带。
- SDK 绝对路径、`android/local.properties`、Flutter ephemeral、`build/`、`dist/`、生成的 JNI 库及凭据均为本地状态，不提交。依赖补丁带完整性校验，不能靠直接改 pub cache 或绕过检查解决版本漂移；遵守 `.gitattributes` 的 LF／原始字节要求。
- 开源依赖优先使用可用的中国镜像；网络握手失败或连接重置可重试，但不得借此改变锁定版本或来源。新安装工具配置到系统 `PATH`，避免重复下载；CI 显式固定的来源以 workflow 为准。

## 测试与 QA

- 当前没有已跟踪的项目单元／集成测试，也未声明 `flutter_test`、`test`、`integration_test` 或覆盖率阈值；`test/`、`coverage/` 被忽略。不要把 `flutter test` 描述成现成的验证入口。
- 小 Bug 修复不做回归测试；新功能或重构才做定向回归，临时测试用完删除。禁止提交测试代码，发现误入 Git 的测试代码应移除。
- 使用上述静态分析与方法追踪命令。CI validate 实际运行锁定依赖、方法追踪及 Android arm64 debug 编译，没有运行 `flutter analyze` 或测试套件；CI 通过不等同于完整功能验收。
- 人工验收按改动覆盖真实路径：启动／资料目录恢复、发现搜索、账号、播放队列／文稿、下载暂停／恢复、备份导入／导出；平台改动再检查 Android 后台／通知或 Windows 窗口／小窗／托盘／退出。验收仅针对所改功能，不能把历史检查数当作当前套件。

## 协作与交付规则

- 任务前汇报完整计划；过程中增改删、依赖变更、附带修复、妥协方案及网络／系统问题先汇报，必要时询问用户（超时视为同意）。主动提出有价值的改进建议，但不默认扩大范围；简单任务不创建子智能体，结束时给出下一步推荐操作。
- 常见功能设计先参考 GitHub 大项目；需要阅读其源码时 clone 到本地。已有实现不是否定用户方案的理由，优先沿用并发展其思路。
- 未经明确授权，不新增、修改、删除或重命名 README 或文档；发行时可补充简短 `CHANGELOG.md`。**根 `README.md` 即使获得授权也不修改**，仅提供用户可手动添加的片段。`.planning/` 工作流文件不属于项目文档。
- 临时文件放 `Temp/`，使用后清理并及时处理旧备份；不擅自改变编译产物名称／位置，不将源码打进运行时产物。
- 提交前确认 Git／GitHub 身份为 `teikengstudio`。在 `dev` 开发，完成任务后提交并推送，包含用户在本任务中的改动；`main` 只能通过 PR 合并，禁止直接推送。处理 PR 时先将目标分支改为 `dev` 再合并。
- 修复 issue 的 commit 标题包含 `#编号`；处理结束后无论是否修复成功，都如实说明结果与验证状态并关闭对应 issue。
- 发行先通过 PR 将 `dev` 合入 `main`，同步版本与简短更新日志；tag 对齐 `pubspec.yaml` 的 `X.Y.Z+N` 基线，预发布使用 `vX.Y.Z-...`。沿用 workflow 的签名、校验和与符号上传流程，不上传源码／source map。
- Windows 原生清单当前标记 `distributionReady=false`；公开二进制发行前必须安排对应源材料和许可证要求。对应源材料与 runtime 包分开，runtime-only 供给收据不能代替完整对应源。
