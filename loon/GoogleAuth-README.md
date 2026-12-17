# Google 账号认证 / 风控 / 后台流量固定出口（Loon 远程规则）

## 订阅地址

```text
https://raw.githubusercontent.com/taiyuan0324/zy/main/loon/GoogleAuth.list
```

镜像（raw 访问不畅时用；jsDelivr 对 `@main` 有缓存，更新可能滞后数小时）：

```text
https://cdn.jsdelivr.net/gh/taiyuan0324/zy@main/loon/GoogleAuth.list
```

## 解决什么问题

Google 账号登录、2FA / 通行密钥（Passkey）、iOS Account Manager、位置与遥测上报、Play 服务后台、FCM 推送都会在后台或登录流程中向 Google 上报出口 IP。只要其中任意一条走国内网络，Google 就会把国内 IP 绑定到账号会话，与前台代理 IP 不一致，轻则触发重新验证，重则风控停用 2FA/Passkey 或账号区域被判定到国内（送中）。

本规则把这些域名统一锁定到同一个固定干净节点，其余大流量 Google 流量（YouTube 视频流、图片、APK 下载等）不纳入，不影响分流。

## 规则结构（`GoogleAuth.list`，共 35 条生效规则）

| 小节 | 内容 | 匹配 |
| --- | --- | --- |
| 1 | 账号登录、会话续期、2FA / Passkey、One Tap、BotGuard / reCAPTCHA、地区判定与同意 Cookie、付款与家庭组 | 17 条 `DOMAIN` |
| 2 | 全量 Google APIs 兜底（iOS Account Manager、OAuth2、`*-pa` 账号/通知/定位、Firebase、FCM/GCM、Play 后台等） | `DOMAIN-SUFFIX,googleapis.com` |
| 3 | iOS / Chrome / Android 客户端同步与后台日志（`play.google.com`、`clients1`-`clients5`、`clients6` 后缀、`android.clients.google.com`） | 8 条 |
| 4 | GCM / FCM mtalk 推送长连接（会话与 IP 强绑定） | 9 条 `DOMAIN` |
| 5 | 可选严格扩展：`www.google.com` / `ssl.gstatic.com` / `www.gstatic.com` 与 IP 段兜底 | 默认注释 |

## 接入

### 方式 A：`[Remote Rule]`（推荐）

```ini
[Remote Rule]
https://raw.githubusercontent.com/taiyuan0324/zy/main/loon/GoogleAuth.list, policy=节点名, tag=GoogleAuth, enabled=true
```

- `policy=` **必须绑定固定的单个干净节点**（或只含该节点的 `select` 组），禁止绑定 `url-test` 自动测速或负载均衡组：节点切换会换出口 IP，等于换个方式复现风控。
- `policy=` 必须与 `[Proxy]` 节点名或 `[Proxy Group]` 组名完全一致，否则整条规则不生效。
- 该节点应与浏览器/客户端登录 Google 账号时使用的出口同地区、尽量同 IP。

### 方式 B：Loon 界面添加订阅规则

配置 → 规则 → 订阅规则 → 添加：URL 填订阅地址，策略选固定的那个节点/组。等价于方式 A。

### 方式 C：Loon 3.0.3 以下或直接写进 `[Rule]`

每行末尾补 `,节点名` 后粘贴到 `[Rule]` 顶部，例如：

```ini
DOMAIN,accounts.google.com,节点名
```

## 优先级（关键）

Loon 3.0.3+ 的匹配与来源顺序：

1. 域名规则先于 IP 规则；同类型规则按配置顺序，先命中先生效。
2. 规则来源优先级：**本地规则 > 插件规则 > 订阅规则**。
3. 域名规则未命中才解析 DNS 再匹配 IP / GEOIP，最后 `FINAL`。

必须检查三处，否则规则会被旁路：

- `[Remote Rule]` 内：排在通用 Google / Proxy / 国内直连订阅**上方**（如 `DOMAIN-SUFFIX,google.com,PROXY` 之类的通用规则必须在本规则之后）。
- `[Rule]` 本地规则：删除任何把 `google.com` / `googleapis.com` / `gstatic.com` / `clients*.google.com` 指向 `DIRECT` 或其他节点的规则；本地规则优先级高于订阅。
- `[General]`：`skip-proxy` 及直连白名单不含上述域名；已装插件（如广告拦截、诊断类插件）未 REJECT 或改写这些域名（插件规则 > 订阅规则）。`general-clean.conf` 的 `skip-proxy` 只有内网段与 `e.crashlytics.com`，不冲突。

## 验证

1. Loon 请求记录确认 `accounts.google.com`、`android.clients.google.com`、`mtalk.google.com`、`play.google.com`、任意 `*.googleapis.com` 命中 `GoogleAuth` 且走的是指定固定节点。
2. 目标 IP 不落在 `203.208.32.0/19`、`203.208.48.0/20`（Google 中国段，出现即说明走了国内直连）。
3. 保持代理一段时间后，在 Google 账号「安全性 → 最近的安全事件 / 设备活动」确认不再新增国内 IP；必要时退出并重新登录账号让旧会话失效。

## 影响范围

- 第 2 节 `DOMAIN-SUFFIX,googleapis.com` 为全量兜底，比精确列举覆盖面更广：`youtubei.googleapis.com`（YouTube App API）、`maps.googleapis.com`、`storage.googleapis.com`、`play.googleapis.com/download/...`（Play 下载鉴权/重定向，大文件本体仍走 `gvt1.com`）等都会走固定节点。API 类流量通常很小，但若节点流量吃紧或 `storage.googleapis.com` 有大文件下载，可改回只列举所需子域。
- 第 3 节 `play.google.com` 包含 Play 商店前台与 Clearcut 遥测（`play.google.com/log`）；`clients1`-`clients5.google.com` 含 Chrome 更新/策略/连通性检查（如 `clients3.google.com/generate_204`），纳入后这些请求同走固定节点，不再参与国内直连。
- 未纳入：`googlevideo.com`、`googleusercontent.com`、`ytimg.com`、`gvt1.com`、`dl.google.com`、`google-analytics.com`、`googletagmanager.com`、`connectivitycheck.gstatic.com`、`www.google.com`、`ssl.gstatic.com`、`www.gstatic.com`（后三者可开第 5 节）。
- 规则无 `DOMAIN-KEYWORD`；`DOMAIN-SUFFIX` 仅用于 `googleapis.com` 与 `clients6.google.com`，两者均为 Google 自有的封闭后缀，不存在误伤第三方。
- 域名规则先行判定，本地 DNS 污染或国内解析结果无法绕过；UDP（mtalk 5228、QUIC 443）走同一域名规则，代理不支持 UDP 时由 Loon 处理回落。

### 关于 reCAPTCHA / BotGuard

`recaptcha.google.com` 与 `accounts.gstatic.com` 已纳入，但登录页与第三方站点实际加载的 reCAPTCHA / BotGuard 脚本还有相当部分来自 `www.gstatic.com`、`ssl.gstatic.com` 与 `www.google.com/recaptcha/`。若验证记录里发现这些请求仍走直连且希望与登录完全同出口，启用第 5 节三条；代价是 `www.google.com` 会带上搜索等全部 Google 网页流量。

## 维护

- 新增域名追加到所属小节末尾，优先用 `DOMAIN`，不要新增 `DOMAIN-KEYWORD`。
- 第 5 节默认关闭；IP 兜底会把 YouTube 等全部 Google 流量拉进代理，仅在抓包确认存在硬编码 IP 直连时启用。
- 节点更换或切地区后，确认 `policy=` 仍指向目标节点，并用第 3 步复检账号安全事件。
