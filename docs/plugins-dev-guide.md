# 开发扩展

Phase 1 扩展是运行在 `linux-arm64` 客机内的 HTTP/1.1 服务。应用通过 Mac 的回环地址转发请求，扩展在客机内监听系统为当前实例分配的 Unix socket。

## 清单与制品

制品为 `.tar.gz`，使用 ustar 或 pax 格式。顶层放 UTF-8 `plugin.json`（`0644`，最多 16 KiB），`entry` 指向可执行的 Linux ARM64 ELF（`0755`）。归档使用相对路径，只包含普通文件和目录。使用 `0755` 的目录与 `0644` 的普通资源文件，避免链接、安装脚本及扩展属性。完整的路径和归档限制见[扩展契约 §4.4](contracts/plugin.md#44-下载与安全解包)。

| 字段 | 要求 |
| --- | --- |
| `schema` | 整数 `0`。 |
| `id` | 匹配 `^[a-z0-9][a-z0-9-]{0,31}$` 的扩展 ID。客机用户名使用 `cchp-` 前缀，合起来不得超过 32 字节。 |
| `name` | 1–64 个 Unicode 标量，不能含控制字符或双向格式字符。 |
| `version` | `MAJOR.MINOR.PATCH`，各段为无前导零的十进制整数，总长最多 32 字节。 |
| `description` | 可选，最多 200 个 Unicode 标量，字符限制同 `name`。 |
| `arch` | `linux-arm64`。 |
| `entry` | ELF 在归档中的相对路径，与文件条目逐字节一致。 |
| `args` | 可选的字符串数组，最多 32 项，每项最多 256 字节且不得含 NUL。参数原样传入。 |
| `health.path` | 客机内部的探测路径，最多 128 字节，不含查询串。 |
| `health.interval_ms` | 可选整数，`1000`–`60000`，默认 `5000`。 |
| `http.methods` | 从 `GET`、`HEAD`、`POST`、`PUT`、`PATCH`、`DELETE` 中选至少一种，不重复。 |
| `http.path_prefixes` | 1–16 个允许转发的路径前缀，以 `/` 结尾，每项最多 128 字节。 |
| `http.extra_request_headers` | 可选，最多 16 个非保留的小写 HTTP 头名。 |
| `http.response_types` | 从 `application/json`、`application/x-ndjson`、`text/event-stream`、`text/plain` 中选至少一种。 |
| `capabilities` | 从 `http`、`sse` 中选至少一种。响应类型包含 `text/event-stream` 时必须声明 `sse`。 |
| `resources` | 可选对象。`memory_max_mib` 为 `32`–`1024`，默认 `256`。`cpu_max_pct` 为 `10`–`200`，默认 `100`。`pids_max` 为 `16`–`512`，默认 `128`。三项均为可选整数。 |

清单各层只接受已定义字段。重复键、`null`、未知字段和类型不匹配都会被拒绝。路径语法、保留请求头和响应限制见[扩展契约 §5.5](contracts/plugin.md#55-宿主-http11-代理规则)。

## 监听与隔离

- 读取启动器提供的 `CCH_PLUGIN_SOCKET`，在 `/run/cch-plugins/<instance_id>/http.sock` 绑定 `AF_UNIX` 流 socket 并提供 HTTP/1.1。实例重启时路径会变化。扩展不得监听 TCP 端口。
- Magpie 的可选网页端点单独使用同目录的 `web.sock`。它不复用模型口或只读管理通道，也不接受任意扩展注册网站。详见[控制台协议](contracts/plugin.md#58-magpie-控制台)。
- 客机直接通过该 socket 向 `health.path` 发送 `GET`，收到 HTTP/1.1 `2xx` 才认定就绪，单次超时 2 秒。健康检查无需令牌，也无需把探测路径加入对外转发的前缀。
- Mac 侧代理只监听 `127.0.0.1`，逐请求检查 Bearer 令牌与清单中的方法和路径。`Authorization`、`Cookie`、`x-api-key` 会在转发前移除。对外响应使用清单声明的类型，避免重定向与 Cookie。
- 扩展以专属的非 `sudo` 用户运行，受 cgroup 限额约束，可在 `CCH_PLUGIN_DATA` 保存自己的数据。Claude 登录数据、共享项目及备份暂存目录对扩展遮蔽。客机内的 `claude` 用户拥有 `sudo`，因而可以访问扩展数据。扩展出网经该环境的独立网络，网络撤流会切断已有的转发。清单不接受环境变量声明、宿主路径、挂载配置或代理地址。

## 最小示例 `hello-http`

在空目录中保存以下 `plugin.json`：

```json
{
  "schema": 0,
  "id": "hello-http",
  "name": "hello-http",
  "version": "0.1.0",
  "arch": "linux-arm64",
  "entry": "bin/hello-http",
  "health": { "path": "/healthz" },
  "http": {
    "methods": ["GET"],
    "path_prefixes": ["/v1/"],
    "response_types": ["text/plain"]
  },
  "capabilities": ["http"]
}
```

把服务保存为 `hello-http.go`。只用 Go 标准库，业务请求返回一行文本：

```go
package main

import (
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"time"
)

func main() {
	socket := os.Getenv("CCH_PLUGIN_SOCKET")
	if socket == "" {
		log.Fatal("CCH_PLUGIN_SOCKET is required")
	}
	listener, err := net.Listen("unix", socket)
	if err != nil {
		log.Fatal(err)
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	})
	mux.HandleFunc("/v1/hello", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		fmt.Fprintln(w, "hello-http")
	})
	server := &http.Server{Handler: mux, ReadHeaderTimeout: 2 * time.Second}
	log.Fatal(server.Serve(listener))
}
```

在装有 Go 的 Mac 上构建并打包：

```sh
mkdir -p package/bin
cp plugin.json package/plugin.json
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -o package/bin/hello-http hello-http.go
chmod 0644 package/plugin.json
chmod 0755 package/bin/hello-http
COPYFILE_DISABLE=1 tar --format ustar -C package -czf hello-http.tar.gz plugin.json bin/hello-http
```

打开 cchouse，安装 CLI，并启动一个已绑定独立网络、支持扩展的独立网络环境。在 Mac 终端安装本地包，把命令里的 `<环境 ID>` 换成实际环境 ID：

```sh
cch plugin add "$PWD/hello-http.tar.gz"
cch plugin ls
cch plugin on hello-http -a '<环境 ID>'
```

`cch plugin add` 会检查归档格式并安全解包。`cch plugin ls` 中的「本地」只表示从文件导入，不能据此判断谁制作了这个包。扩展管理列表不显示安装途径。

等概览页出现连接信息后，用 `curl` 验证。按提示粘贴地址和令牌，令牌输入时隐藏并通过标准输入发送：

```sh
printf '地址（127.0.0.1:<端口>）：'
IFS= read -r address
printf '令牌：'
IFS= read -rs plugin_token
printf '\n'
printf 'Authorization: Bearer %s\n' "$plugin_token" |
  curl -q --noproxy '*' --http1.1 --fail --silent --show-error \
    --header @- "http://$address/v1/hello"
unset plugin_token
```

看到 `hello-http` 即表示请求经过宿主代理到达了客机服务。验证结束后可用 `cch plugin off hello-http -a '<环境 ID>'` 停用，或用 `cch plugin rm hello-http` 全局移除。

官方目录提供同一扩展的兼容新版时，从文件导入的包也可在扩展管理中点「更新…」。「安装到」只显示一个环境。在确认框点「更新」后，已安装此服务的环境都会使用新版。运行中的服务会重启，进行中的请求可能中断。扩展包内如有自定义改动，更新后将不再生效。详见[更新服务扩展](plugins-user-guide.md#更新服务扩展)。
