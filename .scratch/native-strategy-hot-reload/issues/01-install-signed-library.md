# 01 Web 独立安装签名策略库

Type: task
Status: resolved
Assignee:
Blocked by:
Parent: [模块地图](../map.md) · [父规格](01-native-strategy-hot-reload.md)

## Question

如何只构建和安装策略包，并让操作员选择确切版本？

## What to build

用项目锁定的 Zig 工具链独立构建 native_book_pair 的 Linux .so，确定首版 C ABI、目标和包清单。操作员通过现有 Web 安装不可变 ReleaseArtifact，节点版本继续运行。

## 完成条件

- [x] Web 可分别安装并选取内容不同的 A、B 两包。签名覆盖实际库摘要、定义身份、配置和状态合同、工具链、目标及 ABI 版本。
- [x] 重复安装相同内容可复用；同一身份绑定不同内容或签名校验失败时，该内容无法成为可选包。
- [x] 安装前后 Engine 映像、进程身份与 generation 一致。仅安装包不会创建交易授权。

## 实现与验收

`cb75f855` 交付 [Linux x86-64 策略包格式和 C ABI 1](../../../docs/native-strategy-contract.md#独立发布-linux-动态策略包)。
`tools/build-native-strategy-package.py` 用锁定的 Zig 只编译共享库。现有 Web 经内容摘要确认审批，
校验并安装 `strategy_bundle_v3`，以 ReleaseArtifact、定义身份和包摘要列出可选版本。

在 WSL Linux 上运行正式 Engine、Market Feed 和模拟 Execution Gateway。Venue 恢复完成后，
对同一 Engine 通过正常 Web 启动器和鉴权 HTTP 操作。操作台的 DOM 适配器以实际目录回执逐个选择 A、B。

| 制品 | 定义身份 | 包 SHA-256 | 库 SHA-256 |
| --- | --- | --- | --- |
| A | `a21994db11534bf5b193c5aa89000101` | `342da46bcc3d7c08398767b15a17d05daeda4db10a23361b2a7701a14f1d3bc1` | `b417872a71c0d49046955e9ef7cba64f2ae1823e4e33df3476fafe3c97a92f28` |
| B | `a21994db11534bf5b193c5aa89000102` | `642eeecfed537ef0ea449601e480f516973ea6b0013b2e9db6c07ee851f0a136` | `a9baef83615ec06a68b3fdfa553f75b416029a5612d4bcecb5baddb6bffa8e86` |

重装 A 保留目录 inode。B 使用新制品 ID 重签后返回原 B 的制品 ID，磁盘未创建重复目录。
定义身份冲突、错误签名、载荷或库摘要不符及 ABI 不兼容均拒绝。篡改审批摘要的请求返回 403。
安装前后 Engine PID 为 181，进程启动 tick 为 47377，generation 为 1，映像 SHA-256 为
`b37e7c784d995dcc7e60fe6e2680d4652a99b1e8c24bfe8096175a8f27a63726`。Writer 屏障保持 68，
Web 接口显示两个包均无交易授权，安装期间未调用 systemd。
[Linux 验收输出](../../build/native-strategy-01/acceptance.log)
