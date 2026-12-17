# Google 认证 / 后台流量固定出口（Loon 订阅规则）

## 订阅地址

```text
https://raw.githubusercontent.com/taiyuan0324/zy/main/loon/GoogleAuth.list
```

镜像（raw 访问不畅时用）：

```text
https://cdn.jsdelivr.net/gh/taiyuan0324/zy@main/loon/GoogleAuth.list
```

## 解决什么问题

Google Play 服务、账号认证、FCM 推送会在后台周期性访问认证服务器（Checkin、token 续期、mtalk 长连接等）。这些请求若经国内网络直连，Google 会把国内出口 IP 绑定到当前账号会话，与浏览器/前台流量的代理 IP 不一致，触发"异常活动 / 会话 IP 变化 / 需要重新验证"。本规则把认证与后台相关域名强制收敛到同一代理策略组，其余 Google 流量不动。

## 接入

### 方式 A：`[Remote Rule]`（推荐，随配置更新自动重载）

在 Loon 配置 `[Remote Rule]` 段加入一行，`policy` 改成你实际使用的策略组名：

```ini
[Remote Rule]
https://raw.githubusercontent.com/taiyuan0324/zy/main/loon/GoogleAuth.list, policy=PROXY, tag=GoogleAuth, enabled=true
```

`policy=` 必须与 `[Proxy Group]` 中已有的组名或节点名完全一致，否则该条规则不生效。`tag` 可自定义。

### 方式 B：Loon 界面添加订阅规则

配置 → 规则 → 订阅规则 → 添加：URL 填上面的订阅地址，策略选你现有的代理组。等价于方式 A。

### 方式 C：Loon 3.0.3 以下或直接写进 `[Rule]`

把 `GoogleAuth.list` 中每行末尾补 `,策略组名` 后粘贴到 `[Rule]` 顶部，例如：

```ini
DOMAIN,accounts.google.com,PROXY
```

### 策略组选择

- 必须指向**出口 IP 固定的策略组**：手动 `select` 组或单个节点，不要指向 `url-test` 自动组（节点切换会造成 IP 抖动，等于换个方式复现原问题）。
- 与浏览器访问 Google 账号时使用的出口尽量保持同一地区/同一节点。

## 优先级（关键）

Loon 3.0.3+ 的匹配与来源顺序：

1. 域名规则先于 IP 规则；同类型规则按配置顺序，先命中先生效。
2. 规则来源优先级：**本地规则 > 插件规则 > 订阅规则**。
3. 域名规则未命中才解析 DNS 再匹配 IP / GEOIP，最后 `FINAL`。

据此需要检查三处：

- `[Remote Rule]` 内：本条目放在其它可能命中 Google 的订阅（国内直连、宽泛 proxy 规则集）**之前**，否则会被别人先命中。
- `[Rule]` 本地规则：删除或修正任何把 `google.com` / `googleapis.com` / `gstatic.com` 指向 `DIRECT` 的规则；本地规则优先级高于订阅，留着会让本规则失效。
- `[General]`：检查 `skip-proxy` 及直连白名单是否包含上述域名；另检查已装插件是否命中这些域名（插件规则 > 订阅规则）。

## 验证

1. 打开 Loon 请求记录，分别确认 `accounts.google.com`、`android.clients.google.com`、`mtalk.google.com`、`play.googleapis.com` 命中 `GoogleAuth` 且策略为你指定的组。
2. 确认这些请求的目标 IP 不在 `203.208.32.0/19`、`203.208.48.0/20`（Google 中国段，出现即说明走了国内直连）。
3. 保持代理一段时间后，在 Google 账号「安全性 → 最近的安全事件 / 设备活动」确认不再新增国内 IP 记录；必要时在 Play 服务中退出并重新登录账号，让旧会话失效。

## 影响范围

- 生效：认证、令牌、设备注册、Play 服务后台 API、FCM 推送、iOS Account Manager、Google Prompt/通知、账号切换栏、位置上报与 Firebase 遥测共 32 个域名（见 `GoogleAuth.list` 第 1、2 节）。其中 `www.googleapis.com` 覆盖 OAuth2 token 端点与 Android Anti-Abuse 设备认证，是流量最大的单条；不匹配的域名不受影响。
- 位置类 3 个域名（`locationhistory-pa` / `semanticlocation-pa` / `userlocation`）与 `firebaselogging-pa` 属于后台 IP 上报，直接关系到账号区域判定（送中）；`apis.google.com` 覆盖第三方站点的 Google 登录组件，命中后这些站点的 Google 登录按钮也走代理。
- 未纳入（保持原策略）：`www.google.com`、`youtube.com`、`play.google.com`、`dl.google.com`、`gvt1.com`、`googleusercontent.com`、`google-analytics.com`、`googletagmanager.com`、`connectivitycheck.gstatic.com` 等。
- 规则全部为 `DOMAIN` 精确匹配，无 `DOMAIN-KEYWORD`，不存在误伤同后缀第三方域名的可能。
- 命中 `PROXY` 的域名由域名规则先行判定，本地 DNS 污染或国内解析结果无法绕过该规则；UDP（mtalk 5228、QUIC 443）走同一域名规则，代理不支持 UDP 时由 Loon 处理回落。

## 维护

- 新增域名按所属分组追加到对应小节末尾，不要加宽泛后缀；`DOMAIN-SUFFIX,googleapis.com` 兜底保持注释，仅在确认遗漏新子域时临时启用。
- 第 3、4 节为可选扩展（Play Integrity、RCS、Play 商店、gstatic、IP 兜底），默认关闭以控制影响面；IP 兜底会把全部 Google 流量（含 YouTube CDN）拉进代理，非抓到硬编码 IP 直连不要启用。
