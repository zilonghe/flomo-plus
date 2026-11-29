# Weiji（微记）项目工程与 UI 规范入口

## 1. 仓库与环境基线
- **Web**：源码 `public/` + `src/`，构建 `npm run build`（输出 `dist/`）。
- **iOS**：通过 `ios/project.yml`（XcodeGen）管理工程。**严禁在仓内遗留 `ios/Weiji.xcodeproj`**；所有测试、Simulator 验证和真机构建均拷贝 `ios/` 到 `/tmp` 隔离目录执行，用完清理。
- **核心验证命令**：
  - Web & Chromium：`npm run build && node --experimental-sqlite --test test/s3-backup-obsidian.test.mjs test/ai-ux-perf.test.mjs test/joplin-import.test.mjs test/writing-style.test.mjs`（要求 `skipped 0`；`test/ai-ux-perf.test.mjs` 直读 `dist/`，改源码后必须先 `npm run build`）。
  - iOS 单测：在 `/tmp` 副本执行 `xcodegen generate && xcodebuild -project Weiji.xcodeproj -scheme Weiji -destination 'platform=iOS Simulator,name=iPhone 17' GENERATE_INFOPLIST_FILE=YES CODE_SIGNING_ALLOWED=NO test -only-testing:WeijiTests`，并用 `xcrun xcresulttool get test-results tests` 结构化核对执行结果。
  - Android 单测（触碰 `android/` 时必跑）：执行 Gradle 离线单测（`:app:testDebugUnitTest`，配合 `-Drobolectric.offline=true -Drobolectric.dependency.dir=...`）及 `aapt2 dump badging/xmltree` 校验 `MainActivity` Manifest。
- **上线部署**：东京 VM `ubuntu@35.213.39.188:/opt/weiji`（`git pull --ff-only origin main && npm run build && sudo systemctl restart weiji.service`）；真机安装至 `00008150-001869E81483401C`（`-configuration Release -allowProvisioningUpdates build` 后 `xcrun devicectl device install app`）。

## 2. UI / UX 修改强制 SOP（触碰任何界面必守）
凡修改 `ios/Weiji/Views/**`、`public/index.html`、`public/styles.css`，或新增/调整页面、弹窗、跳转路径与配色字号，**必须按以下顺序执行**：

1. **先读设计规范**：阅读根目录 [`DESIGN.md`](./DESIGN.md)，确认 HIG / M3 规范与 7 条 UI 硬红线。
2. **先对齐 Ryugi 画板**：
   - 画板路径：`.ryugi/artifacts/artboard/weiji-minimal/`（历史 4-Tab 参考存档于 `weiji-ui-flows/`；模块词表 `.ryugi/modules.json`）。
   - 若用户已在画板留评，先读取未处理评论与选区；若涉及结构、跳转、状态或 Token 变更，先更新对应 `pages/**/*.html`、`pages/tokens.css` 或 `canvas.json`。
   - 改动画板后必须跑通 `ryugi check`（0 跨板连线、0 裁剪、0 未知图标）并经浏览器加载清理 pending。
3. **再同步改代码**：
   - 保持 `pages/tokens.css` 与 `ios/Weiji/Views/Theme.swift`、`public/styles.css` 语义和色值一致；严禁只改代码不更新画板，或只改画板漏改代码。
4. **验证收口**：
   - Web 改动必过 Chromium 双主题对比度与 375px 48×48px 热区测试；
   - iOS 改动必过 `TagAndCitationTests`（含高对比度 52 对 ≥7:1）及 Simulator 浅色/深色/`accessibility-extra-large` 超大字号实测。

## 3. 后端、状态契约与 iOS 交互防坑（2026-11-29）

- **状态码与权限边界**：Web（`public/app.js`）与 iOS（`WeijiAPIClient.swift`）遇任意 `403` 均会触发 `resetAccount()` / 清缓存登出；业务态账号/权限不匹配严禁返回 `403`，普通非管理员页面不得盲发 `/api/admin/*`。
- **移动端会话类型约束**：`drizzle/0003_public_auth.sql` 对 `auth_sessions.kind` 有强约束 `CHECK (kind IN ('web','ios'))`；Android 原生登录复写 `kind = 'ios'`，通过 `label = "Android (<Model>)"` 区分设备。
- **删除墓碑与写前读回**：笔记删除保留不可复活墓碑，撤销（Undo）必须使用新 UUID 重建；写作风格等可覆盖配置页在首次 `GET` 成功（含显式 `null`）前，UI 按钮与 Store 层须双重阻断编辑与「提炼/生成」，避免冷启动失败后写入覆盖既有手写规则。
- **iOS 真实交互/热区陷阱（静态检查抓不到）**：
  - 外层 `.minTapHeight()` 不会扩大 UIKit `UIDatePicker` 内核命中区（实测仅 34.33pt）；日期筛选必须使用独立 ≥44pt 按钮弹出 `.datePickerStyle(.graphical)` Sheet。
  - 多空间根视图切换禁止仅靠透明度叠在 `ZStack`（不可见层仍拦截点击与 VoiceOver）；非激活空间须移出视口并禁用 hit-testing 与 accessibility。
  - 报告/流式任务取消严禁绑定 `onDisappear`（Push 引文笔记会误停生成），仅绑定显式退出或停止按钮语义。
