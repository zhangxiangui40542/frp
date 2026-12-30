# 第 12 章 配置系统

> **学习目标**：理解 `pkg/config` 如何把 TOML/YAML/JSON（及旧版 INI）统一解析成强类型的 `v1` 结构体，掌握多态解码、`Complete()` 默认值填充、校验、Go 模板、多配置源聚合和 `strict_config` 的实现机制
> **预计用时**：1 小时
> **前置**：[第 10 章 启动流程](10-startup-flow.md)

## 1. 为什么需要它

frp 支持 8 种代理类型（`tcp`、`udp`、`http`、`https`、`tcpmux`、`stcp`、`xtcp`、`sudp`）、3 种 visitor 类型、10 种客户端插件、4 种配置文件格式（TOML、YAML、JSON 及弃用中的 INI），还支持环境变量模板、多文件 `includes`、动态 `store` 存储源、严格未知字段检查。

如果每种组合都硬编码解析分支，代码很快会失控。第 12 章带你看看 `pkg/config` 是怎样用**一套"先归一化为 JSON，再按 `type` 多态解码"的管线**优雅解决这些问题的。

## 2. 概念讲解

### 2.1 客户端配置加载全流水线

```mermaid
flowchart LR
  File["配置文件<br/>(.toml/.yaml/.json)"] --> Tmpl["RenderWithTemplate<br/>({{ .Envs.X }} / parseNumberRange)"]
  Tmpl --> Norm{"格式归一化"}
  Norm -->|TOML| Toml2J["go-toml/v2 Unmarshal<br/>→ jsonx.Marshal"]
  Norm -->|YAML| Yaml2J["k8s yaml.Unmarshal<br/>(剥离 . 前缀键) → jsonx.Marshal"]
  Norm -->|JSON| RawJ["直接进入 JSON 解码"]
  Toml2J --> Dec["DecodeClientConfigJSON<br/>(按 type 多态实例化 struct)"]
  Yaml2J --> Dec
  RawJ --> Dec
  Dec --> Inc["includes 合并<br/>(LoadAdditionalClientConfigs)"]
  Inc --> Agg["source.Aggregator<br/>(ConfigSource + StoreSource)"]
  Agg --> FC["FilterClientConfigurers<br/>(start / enabled)"]
  FC --> Comp["Complete()<br/>(填充默认值)"]
  Comp --> Val["validation.ValidateAllClientConfig"]
```

类比成**流水线质检**：不管原料是 TOML、YAML 还是 JSON，先经模板替换（填入环境变量），再统一压成标准 JSON 坯料；然后根据每张卡片上的 `type` 标签分发给对应模具（`TCPProxyConfig`、`HTTPProxyConfig`……）；最后统一补全缺省字段并走质检门（`validation`）。

## 3. 源码走读

### 3.1 `pkg/config/v1` 的核心类型体系

客户端与服务端配置结构定义在：

- [`ServerConfig`](../../pkg/config/v1/server.go#L24-L100)：包含 `Auth`、`BindAddr`/`BindPort`、`VhostHTTPPort`/`VhostHTTPSPort`、`TCPMuxHTTPConnectPort`、`WebServer`、`MetricsServer`、`Log`、`Transport`、`AllowPorts`、`HTTPPlugins` 等字段。
- [`ClientConfig`](../../pkg/config/v1/client.go#L25-L30)：嵌入 [`ClientCommonConfig`](../../pkg/config/v1/client.go#L32-L84)，外加 `Proxies []TypedProxyConfig` 和 `Visitors []TypedVisitorConfig`。
- [`ProxyBaseConfig`](../../pkg/config/v1/proxy.go#L119-L132)：所有代理类型共享的公共字段（`Name`、`Type`、`Enabled`、`Annotations`、`Transport`、`Metadatas`、`LoadBalancer`、`HealthCheck`、`ProxyBackend`）。
- [`ProxyConfigurer`](../../pkg/config/v1/proxy.go#L216-L226) 接口：统一抽象 8 种代理配置：

```go
type ProxyConfigurer interface {
	Complete()
	GetBaseConfig() *ProxyBaseConfig
	Clone() ProxyConfigurer
	// MarshalToMsg marshals this config into a msg.NewProxy message. This
	// function will be called on the frpc side.
	MarshalToMsg(*msg.NewProxy)
	// UnmarshalFromMsg unmarshal a msg.NewProxy message into this config.
	// This function will be called on the frps side.
	UnmarshalFromMsg(*msg.NewProxy)
}
```

### 3.2 多态解码：`TypedProxyConfig` 与 `decode.go`

Go 的 `encoding/json` 无法直接把 JSON 反序列化进接口字段（如 `ProxyConfigurer`）。frp 用了一个包装结构体 [`TypedProxyConfig`](../../pkg/config/v1/proxy.go#L196-L214)：

```go
type TypedProxyConfig struct {
	Type string `json:"type"`
	ProxyConfigurer
}

func (c *TypedProxyConfig) UnmarshalJSON(b []byte) error {
	configurer, err := DecodeProxyConfigurerJSON(b, DecodeOptions{})
	if err != nil {
		return err
	}

	c.Type = configurer.GetBaseConfig().Type
	c.ProxyConfigurer = configurer
	return nil
}
```

真正的分派发生在 [`pkg/config/v1/decode.go`](../../pkg/config/v1/decode.go#L44-L88) 的泛型函数 `decodeConfigurerJSON`：

1. 先把原始 JSON 解进轻量的 `typedEnvelope{Type, Plugin}`，拿到 `type` 字段（L67-L70）。
2. 调用 [`NewProxyConfigurerByType(v1.ProxyType(env.Type))`](../../pkg/config/v1/proxy.go#L252-L260)，去 `proxyConfigTypeMap`（L241-L250）里查出具体 `reflect.Type` 并 `reflect.New` 出空结构体。
3. 用 `decodeJSONWithOptions(b, configurer, options)` 按 `DisallowUnknownFields` 严格反序列化具体结构体（L76-L78）。
4. 若存在 `plugin` 字段，再单独走 `DecodeClientPluginOptionsJSON`（去 `clientPluginOptionsTypeMap` 查表，见 [proxy_plugin.go](../../pkg/config/v1/proxy_plugin.go#L37-L48)），同样支持多态和未知字段检查（L80-L86）。

Visitor 配置完全镜像这套设计：`VisitorConfigurer`、`visitorConfigTypeMap`、`NewVisitorConfigurerByType`、`TypedVisitorConfig` 都在 [pkg/config/v1/visitor.go](../../pkg/config/v1/visitor.go#L67-L115)。

### 3.3 别混淆两个"类型映射"：`proxyConfigTypeMap` vs `RegisterProxyFactory`

阅读源码时容易把"配置层映射"和"运行时代理工厂映射"搞混：

| 层次 | 位置 | 机制 | 用途 |
|---|---|---|---|
| **配置层** | [pkg/config/v1/proxy.go](../../pkg/config/v1/proxy.go#L241-L260) | 静态 `proxyConfigTypeMap` + `NewProxyConfigurerByType` | 把字符串 `"tcp"` 等映射到 `*v1.TCPProxyConfig` 配置结构体 |
| **客户端运行时** | [client/proxy/proxy.go](../../client/proxy/proxy.go#L44-L48) | `RegisterProxyFactory(reflect.Type, factory)` | 在各代理文件 `init()` 里把 `*v1.TCPProxyConfig` 等映射到实现类构造函数（例如 [client/proxy/general_tcp.go](../../client/proxy/general_tcp.go#L23-L34) 把 tcp/http/https/stcp/tcpmux 都注册成 `NewGeneralTCPProxy`） |
| **服务端运行时** | [server/proxy/proxy.go](../../server/proxy/proxy.go#L46-L50) | `RegisterProxyFactory(reflect.Type, factory)` | 在各代理文件 `init()` 里把配置指针类型映射到服务端代理（例如 [server/proxy/tcp.go](../../server/proxy/tcp.go#L26-L28) 注册 `NewTCPProxy`） |

这样分层的好处是：新增一个代理类型时，配置层（`pkg/config/v1`）只依赖 `msg` 和 `util`，完全不耦合网络实现；服务端和客户端则各自用 `init()` 注册自己的运行时实现。

### 3.4 默认值填充：`Complete()`

每种配置结构体都在 `Complete()` 里用 `util.EmptyOr` 填充零值默认项：

- [`ServerConfig.Complete()`](../../pkg/config/v1/server.go#L102-L131)：默认 `BindAddr = "0.0.0.0"`、`BindPort = 7000`、`ProxyBindAddr = BindAddr`、`VhostHTTPTimeout = 60`、`DetailedErrorsToClient = true`、`UserConnTimeout = 10`、`UDPPacketSize = 1500`、`NatHoleAnalysisDataReserveHours = 7*24`；其子结构 [`ServerTransportConfig.Complete()`](../../pkg/config/v1/server.go#L187-L202) 默认 `TCPMux = true`、`MaxPoolCount = 5`，并且当 `TLS.TrustedCaFile != ""` 时自动把 `TLS.Force` 设为 `true`。
- [`ClientCommonConfig.Complete()`](../../pkg/config/v1/client.go#L86-L102)：默认 `ServerAddr = "0.0.0.0"`、`ServerPort = 7000`、`LoginFailExit = true`、`NatHoleSTUNServer = "stun.easyvoip.com:3478"`、`UDPPacketSize = 1500`；[`ClientTransportConfig.Complete()`](../../pkg/config/v1/client.go#L149-L168) 默认 `Protocol = "tcp"`、`WireProtocol = "v1"`、`PoolCount = 1`、`TCPMux = true`；[`TLSClientConfig.Complete()`](../../pkg/config/v1/client.go#L184-L187) 默认 `Enable = true`、`DisableCustomTLSFirstByte = true`。
- [`ProxyBaseConfig.Complete()`](../../pkg/config/v1/proxy.go#L154-L161)：默认 `LocalIP = "127.0.0.1"`、`Transport.BandwidthLimitMode = "client"`，并递归调用插件的 `Complete()`。

### 3.5 `validation` 包

配置校验集中在 `pkg/config/v1/validation/`：

- [`ConfigValidator`](../../pkg/config/v1/validation/validator.go#L10-L28)：持有 `*security.UnsafeFeatures`，用于检查 `exec` 类 `tokenSource` 等危险特性是否被 `--allow-unsafe` 显式放行。
- [`ValidateServerConfig`](../../pkg/config/v1/validation/server.go#L26-L73)：检查鉴权方式与 scopes、log/webServer/metricsServer（端口合法性、TLS 证书成对出现、端口不与 `webServer` 完全相同）、所有监听端口范围（`0..65535`）、`maxPoolCount >= 0`、`httpPlugins` 的 `ops` 和 `timeoutSeconds`。
- [`ValidateAllClientConfig`](../../pkg/config/v1/validation/client.go#L197-L225)：先调 `ValidateClientCommonConfig`（feature gates、auth/OIDC、log、web/metrics、transport、includes 目录是否存在），再逐个调 [`ValidateProxyConfigurerForClient`](../../pkg/config/v1/validation/proxy.go#L96-L114) 和 `ValidateVisitorConfigurer`。
- 服务端收到 `msg.NewProxy` 后还会再调 [`NewProxyConfigurerFromMsg`](../../pkg/config/load.go#L276-L291) → `UnmarshalFromMsg` → `Complete()` → [`ValidateProxyConfigurerForServer`](../../pkg/config/v1/validation/proxy.go#L127-L145)（例如校验 `http` 代理是否开启了 `vhostHTTPPort`、自定义域名是否与 `subDomainHost` 冲突）。

### 3.6 Go Template（`{{ .Envs.X }}`）与 `includes`

1. **环境变量模板**：[pkg/config/load.go](../../pkg/config/load.go#L41-L63) 在包 `init()` 时把 `os.Environ()` 收集进 `glbEnvs`。读取任何配置文件前，[`LoadFileContentWithTemplate`](../../pkg/config/load.go#L100-L106) 都会先调用 [`RenderWithTemplate`](../../pkg/config/load.go#L84-L98)，用 Go `text/template` 渲染文件，并注册了两个自定义模板函数（实现在 [pkg/config/template.go](../../pkg/config/template.go#L28-L52)）：
   - `parseNumberRange`：把 `"6000-6003,6010"` 展开为 `[]int64`
   - `parseNumberRangePair`：把两个等长范围字符串配对成 `[]NumberPair`（常用于批量生成 `localPort`/`remotePort` 一一对应的 `[[proxies]]`）
2. **多文件 `includes`**：在 [`LoadClientConfigResult`](../../pkg/config/load.go#L379-L386) 中，若 `IncludeConfigFiles` 非空且不是 legacy INI，会调用 [`LoadAdditionalClientConfigs`](../../pkg/config/load.go#L493-L530)。它支持文件名通配符（`filepath.Match`），每个匹配文件同样会经过模板渲染与 `strict` 解码，但只提取其中的 `Proxies` 和 `Visitors` 追加到主配置中，最后统一做重名检查 [`validateNoDuplicateNames`](../../pkg/config/load.go#L425-L430)。

### 3.7 多配置源 `pkg/config/source`

`frpc` 在 v0.73.0 中不直接把 slice 塞进 `client.Service`，而是通过 `pkg/config/source`：

- [`Source`](../../pkg/config/source/source.go#L25-L37) 接口只有一个方法：`Load() (proxies []v1.ProxyConfigurer, visitors []v1.VisitorConfigurer, err error)`。
- [`ConfigSource`](../../pkg/config/source/config_source.go#L21-L55)：内存配置源，承载从配置文件（及 `includes`）加载的内容，支持原子 `ReplaceAll`。
- [`StoreSource`](../../pkg/config/source/store.go#L36-L120)：持久化 JSON 文件配置源（配置 `store.path` 后启用），供 API 动态增删代理/visitor。
- [`Aggregator`](../../pkg/config/source/aggregator.go#L28-L109)：按顺序加载 `configSource` 和可选的 `storeSource`，按名称写入同一个 map（所以 **`storeSource` 的同名条目会覆盖 `configSource`**），最后按名称排序输出。

### 3.8 `strict_config` 与旧版 INI 迁移

- **`strict_config`**：`frps` 和 `frpc` 根命令的 `--strict_config` flag 默认都是 `true`（[cmd/frps/root.go](../../cmd/frps/root.go#L46)、[cmd/frpc/sub/root.go](../../cmd/frpc/sub/root.go#L53)）。在 [`decodeJSONContent`](../../pkg/config/load.go#L155-L170) 中，它控制着 `DisallowUnknownFields` / `RejectUnknownMembers`，把拼写错的字段名（比如把 `remotePort` 写成 `remoteport`）直接挡在启动前。
  - **一个源码细节**：YAML 分支在 `strict == true` 时走 [`parseYAMLWithDotFieldsHandling`](../../pkg/config/load.go#L132-L153)，会先剥离顶层以 `.` 开头的键（方便写 YAML anchor/merge 复用模板），再转 JSON 做严格校验。
  - **另一个细节**：[`LoadClientConfigResult`](../../pkg/config/load.go#L365) 传给 `LoadConfigureFromFile` 的是 `allCfg`，因此会进入 `v1.DecodeClientConfigJSON` 并把 `strict` 传递给每个 proxy/visitor/plugin；但如果你直接调用 `json.Unmarshal` 到 `TypedProxyConfig`，`TypedProxyConfig.UnmarshalJSON` 里传的是空的 `DecodeOptions{}`（[proxy.go](../../pkg/config/v1/proxy.go#L202)），不会拒绝未知字段。
- **旧版 INI 兼容与迁移**：[`DetectLegacyINIFormat`](../../pkg/config/load.go#L65-L74) 只要用 `go-ini` 解析出 `[common]` section 就判定为旧版 INI。随后交由 `pkg/config/legacy`（如 [`ParseClientConfig`](../../pkg/config/legacy/parse.go#L24-L64)）解析，再通过 [`Convert_ClientCommonConf_To_v1`](../../pkg/config/legacy/conversion.go#L24-L80)、`Convert_ProxyConf_To_v1` 等转换函数翻译成 v1 结构体，同时在命令行打印弃用警告。官方已在 `conf/` 提供 TOML 完整样例（`conf/frps_full_example.toml`、`conf/frpc_full_example.toml`），旧样例保留在 `conf/legacy/`。

## 4. 深入一步：新增配置字段或新插件要改哪些地方？

如果你想给客户端插件体系新增一个插件 `foo`（阶段四 [Lab10](../labs/lab10-client-plugin/) 会实战），在配置系统里只需要改三处：

1. 在 `pkg/config/v1/proxy_plugin.go` 添加常量 `PluginFoo`、结构体 `FooPluginOptions`（实现 `Complete()` 和 `Clone()`），并登记到 `clientPluginOptionsTypeMap`。
2. 在 `pkg/config/v1/validation/plugin.go` 补 `ValidateClientPluginOptions` 的 `case *v1.FooPluginOptions` 校验分支。
3. 在 `pkg/plugin/client/` 实现 `Plugin` 接口并注册工厂。

`DecodeClientPluginOptionsJSON` 和 `strict_config` 会自动通过 `clientPluginOptionsTypeMap` 生效，不用改 `load.go` 或 `decode.go`！

## 5. 常见坑 & 排错

- **环境变量模板没生效**：检查是否写成了 `${FOO}` 而不是 Go 模板语法 `{{ .Envs.FOO }}`。注意 `glbEnvs` 在进程启动的 `init()` 时快照一次，运行期间通过 `os.Setenv` 新增的变量不会进入 `GetValues()`。
- **TOML 报语法错误但找不到行号**：`LoadConfigure` 只在扩展名 hint 为 `"toml"` 时走 `formatTOMLError` 返回精确 `line/column`（[pkg/config/load.go](../../pkg/config/load.go#L194-L197)）；如果配置文件没用 `.toml` 后缀，出错信息会回退到 YAML 解析路径而变得晦涩。
- **同一份配置里写了两个同名 `[[proxies]]`**：哪怕它们分散在主文件和 `includes` 文件里，`validateNoDuplicateNames`（[load.go](../../pkg/config/load.go#L425-L430)）也会直接报错拒绝启动；但 `storeSource` 中的同名代理会按优先级覆盖 `configSource`（不会报重名）。
- **把 `strict_config` 关掉后拼错字段**：不会报错，而是静默使用零值或默认值，排查非常困难。除非确认需要向后兼容，否则保持默认 `true`。

## 6. 自测题

1. 为什么 `frp` 读取 TOML 文件时还要先 `jsonx.Marshal` 转成 JSON 再解码，而不是直接用 `go-toml/v2` 反序列化到 `v1.ClientConfig`？
   <details><summary>答案</summary>因为 <code>v1.ClientConfig</code> 包含接口字段（<code>ProxyConfigurer</code>、<code>VisitorConfigurer</code>、<code>ClientPluginOptions</code>），且结构体标签统一使用 <code>json:"..."</code>。先统一转成 JSON 后，TOML、YAML、JSON 三种格式就能复用同一套 <code>DecodeClientConfigJSON</code> 多态解码和 <code>strict_config</code> 未知字段校验。</details>

2. `pkg/config/v1/proxy.go` 的 `proxyConfigTypeMap` 和 `server/proxy/proxy.go` 的 `RegisterProxyFactory` 有什么区别？
   <details><summary>答案</summary>前者把配置里的字符串类型（如 <code>"tcp"</code>）映射到配置结构体类型（如 <code>TCPProxyConfig</code>），负责反序列化；后者把配置结构体指针类型（<code>reflect.TypeFor[*v1.TCPProxyConfig]()</code>）映射到运行时代理构造函数（如 <code>NewTCPProxy</code>），负责真正启动监听和转发。</details>

3. 如果你在主配置 `frpc.toml` 里定义了代理 `web`，同时 `store.path` 指向的 JSON 文件里也有一个名为 `web` 的代理，最终哪个会生效？
   <details><summary>答案</summary><code>storeSource</code> 的会生效。在 [pkg/config/source/aggregator.go](../../pkg/config/source/aggregator.go#L59-L95) 中，<code>getSourcesLocked</code> 先放 <code>configSource</code> 再放 <code>storeSource</code>，后加载的同名条目会覆盖先加载的。</details>

4. `frps` 是如何判断一份配置文件是不是旧版 INI 格式的？
   <details><summary>答案</summary>通过 [DetectLegacyINIFormat](../../pkg/config/load.go#L65-L74)：尝试用 <code>gopkg.in/ini.v1</code> 解析文件内容，若解析成功且包含 <code>[common]</code> section，就判定为旧版 INI。</details>

---

**下一章**：[第 13 章 测试体系](13-testing.md)
