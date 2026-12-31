# Third-party notices / 公开源码借鉴清单

MochiPlay 的网盘解析与 spider 宿主契约对照过以下公开仓库。
借鉴方式为**协议/行为对齐后自行实现**（键名、文件名、目录约定、
字段名、探活协议等互操作接口事实），未整段复制上游代码。
上游均为 GPL-3.0；若未来直接移植其代码，组合作品须按 GPL-3.0
分发并保留版权与许可声明。

| 来源仓库/文件 | 借鉴内容 | MochiPlay 对应文件 | 方式 |
|---|---|---|---|
| yagami-hue/MisaTV `lib/services/jar_spider/spider_env.dart` | Wex 键表、裸 Cookie 文件通道、Pizazz/fty/嗷呜通道、种子键 | `lib/services/pan_config_sync.dart`、`SpiderNativeFix.syncPanFiles` | 协议对齐 |
| yagami-hue/MisaTV `lib/services/jar_spider/jar_spider_android.dart` | auth 后刷新会话+重同步+重试一次、播放超时 | `lib/services/spider_jar.dart`、`lib/app_state.dart` refreshPanSession | 行为对齐 |
| yagami-hue/MisaTV `SpiderHostPlugin.kt` | NewWexFnw_preferences 直写、多根目录文件通道、Init.init(Application)、do=ck 回 ok | `SpiderNativeFix.java`、`SpiderJarEngine.kt` | 协议对齐 |
| yagami-hue/MisaTV `DriveLoginGuard.kt` | Cloud_* 登录闸门开关与线路字段 | `SpiderNativeFix.skipDriveLoginGuard` | 行为对齐 |
| yagami-hue/MisaTV `lib/services/drive/drive_ext.dart` | ext 当前凭据覆盖语义 | `PanConfigSync.mergeExt` | 行为对齐 |
| FongMi/TV `JarLoader/SpiderLoader/BaseLoader`、`catvod Proxy/Prefers/Spider`、`server/Server` | 宿主契约：Init.init(Context)、Prefers 默认文件、9978 本地代理与 Proxy.set(port) | `SpiderJarEngine.kt`、catvod 桩类 | 接口对齐 |
| MisaTV 跨源聚合搜索 / FongMi 站点选择行为 | 并发+流式+取消的聚合搜索形态；配置中心等非内容站不作默认浏览站 | `lib/pages/search_page.dart`、`lib/services/site_health.dart` isNonContentSite | 行为对齐 |
| FongMi/CatVodSpider | 仅确认 catvod-api.jar 来源；该仓无许可证文件，未借用代码 | — | 未借用 |

许可证处理：MisaTV 与 FongMi/TV 为 GPL-3.0，MochiPlay 本体为
MIT。本清单记录的借鉴限于互操作接口事实与行为结论，代码为
自行实现；DriveLoginGuard 等与上游高度相似的逻辑已按行为
重新表述并在此注明出处。
| FongMi/TV Vod.action/Result.web、changeable/quickSearch 三态、parses type2/3/4 新语义、顶层 proxy/rules/doh/headers 外链 | action 配置中心链路、站点切换语义、解析接口判定、配置外链拉取合并 | `lib/pages/vod_tab.dart`、`lib/models.dart`、`lib/parsers/json_catalog_parser.dart` | 接口/行为对齐（v0.28.13） |
| MisaTV 本地中继 Range 夹取、Guard 资源直读/壳家族识别、凭据六通道全写+回读校验 | /proxy 分发与 Range 首段夹取、ClassLoader zip 资源直读、pan 通道引擎 | `SpiderJarEngine.kt`、`lib/services/pan_config_sync.dart` | 行为对齐（v0.28.13） |
| Stremio/Animeko/Kazumi 设计（GPL/AGPL） | 仅研究结论参考，未借用代码 | research/aggregators-landscape.md | 未借用 |
| OpenListTeam/OpenList `drivers/123/util.go`（AGPL-3.0） | 123 接口事实：yun/login 域名、signPath 签名 query（CRC32+字母表映射 CST 时间）、platform/app-version 头、/b/api/user/info 验证、邮箱/手机号两种 sign_in 字段 | `lib/services/cloud_drives.dart` Pan123Driver / pan123SignedUri | 接口对齐、自行实现（v0.28.28） |
| OpenListTeam/OpenList `drivers/guangyapan/driver.go`、`util.go`（AGPL-3.0） | 光鸭接口事实：captcha/init→verification→verification/verify→signin 两步短信字段、X-Device-* 头与 X-Device-Sign `wdi10.<device_id>`、+86 空格手机号格式、api Did/Dt 头 | `lib/services/cloud_sms.dart` GuangyaSmsLogin、`lib/services/cloud_drives.dart` GuangyaDriver | 接口对齐、自行实现（v0.28.28） |
| OpenListTeam/OpenList `drivers/189pc`（AGPL-3.0） | 仅对照确认天翼 SessionKey 概念；listFiles 的 SessionKey 头 + 文件页 Referer 为网页端接口事实 | `lib/services/cloud_drives.dart` TianyiDriver | 接口对齐（v0.28.28） |
| OpenListTeam/OpenList `drivers/139/util.go`、`types.go`、`driver.go`（AGPL-3.0，main 分支 2026-12-29 核对） | 移动139 接口事实：calSign 签名形态、mcloud 渠道头常量（7.14.0/1000101/10701 等）、qryRoutePolicy 路由、authTokenRefresh XML 刷新（clienttype 656、15 天阈值）、分享三接口（getOutLinkInfoV6/getContentInfoFromOutLink/dlFromOutLinkV3）字段与 AES-CBC 信封（键排序 JSON、IV 前置 base64、分享密钥常量） | `lib/services/pan139_self.dart` | 接口对齐、自行实现（v0.28.30） |
| OpenListTeam/OpenList `drivers/123`、`drivers/123_share`（AGPL-3.0） | 123 条目字段（Etag/S3KeyFlag 回传）、data.Next 分页、share/get parentFileId 参数与 share/download/info 字段 | `lib/services/pan123_self.dart`、Pan123Driver | 接口对齐、自行实现（v0.28.30） |
| OpenListTeam/OpenList `drivers/thunder`（AGPL-3.0）；CYQawa/YunX（AGPL-3.0） | 迅雷安卓/网页双通道 client 参数与 algorithms 盐、captcha_sign/init 字段、错误码分流（9 刷 captcha、4122 等刷 access）、分享 share/detail/restore 三接口与转存清理形态 | `lib/services/xunlei_self.dart`、XunleiDriver | 接口对齐、自行实现（v0.28.30） |

OpenList 为 AGPL-3.0；上表借鉴同样限于互操作接口事实（域名、路径、
字段名、请求头、签名算法参数），代码为自行实现，未复制上游代码。

## 离线语音识别（v0.28.53）

- sherpa-onnx（k2-fsa/sherpa-onnx，Apache-2.0）：Flutter 包
  `sherpa_onnx` 2.0.4 及其 Android arm64 原生库，随包分发。
- 中文流式模型 `sherpa-onnx-streaming-zipformer-zh-14M-2023-02-23`
  int8 版（encoder/decoder/joiner/tokens，约 25 MB，Apache-2.0），
  构建时下载至 Android assets/asr/，首次使用复制到应用 filesDir 后离线运行。
