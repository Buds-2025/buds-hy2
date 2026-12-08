# buds-hy2

在Linux VPS上安装和管理Hysteria 2代理节点，支持按域名通过WARP分流。

## 安装

以root身份在Bash中执行：

```bash
(
  set -e
  work=$(mktemp -d)
  trap 'rm -rf -- "$work"' EXIT
  curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 5 --max-time 60 \
    https://raw.githubusercontent.com/Buds-2025/buds-hy2/main/install.sh -o "$work/install.sh"
  bash -n "$work/install.sh"
  bash "$work/install.sh"
)
```

## 使用

```bash
buds hy2             # 打开管理面板
buds hy2 link        # 查看节点导入链接
```

面板中选A管理节点，选B管理WARP分流，选C管理端口与防火墙。

## 维护

| 命令 | 用途 |
| --- | --- |
| `buds hy2 status` | 查看服务状态 |
| `buds hy2 log` | 查看实时日志 |
| `buds hy2 verify` | 验证节点连接 |
| `buds hy2 warp check` | 检测WARP出口和Gemini地区 |
| `buds hy2 update` | 更新管理脚本 |
| `buds hy2 rollback` | 回退管理脚本并暂停自动更新 |

## 卸载

```bash
buds hy2 uninstall
```
