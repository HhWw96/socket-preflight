# SocketPreflight v0.4.1 三分钟复验

**切换完成后没有冲突，为什么上线仍会中断？** Cockpit 正监听 9090。SSH 的最终配置也要用 9090。只看最后一刻会漏掉共存阶段。

准备 Node.js 24。在 [GitHub Release](https://github.com/HhWw96/socket-preflight/releases/tag/v0.4.1) 下载 ZIP 和 SHA256SUMS，核对 ZIP 摘要，解压后在目录内逐条运行。下面的退出 1、2、3 都是刻意保留的拒绝结果。每次复验使用新目录。全程可断网，无需 Python、管理员权限或本机 systemd。

## 第一分钟　找到两行生效配置

~~~text
node socket-preflight-v0.4.1.cjs gate --bundle samples/debian-bad.zip --report bad.json
node socket-preflight-v0.4.1.cjs summary bad.json
~~~

第一条退出 **1**。第二条显示 transition 阶段 TCP 9090 的新冲突，定位到 `cockpit.socket:7` 与 SSH 覆盖文件 `20-move-port.conf:3`。候选阶段的 SSH 单独运行时没有竞争者。

## 第二分钟　保留共存，验证是否需要重建

~~~text
node socket-preflight-v0.4.1.cjs repair-gate --original samples/debian-bad.zip --proposed samples/debian-pending.zip --unit ssh.socket --out pending
node socket-preflight-v0.4.1.cjs repair-gate --original samples/debian-bad.zip --proposed samples/debian-rebuilt.zip --unit ssh.socket --out strict
~~~

第一条退出 **2**，SSH 已在共存期暂用 19091，切回 9090 时却缺少重建声明。查看 `pending/comparison.json` 的 `analysis.timeline`，最早缺口在 candidate。第二条退出 **0**，相同候选字节自动复检。查看 `strict/comparison.json` 的 `analysis.stages[0].resolved`，以及 `strict/receipt.json` 和 `strict/would-deploy.json`。三处候选 ZIP 摘要应相同。

## 第三分钟　更换策略需要选择，换包需要重审

~~~text
node socket-preflight-v0.4.1.cjs repair-gate --original samples/debian-bad.zip --proposed samples/debian-pause.zip --unit ssh.socket --out different
node socket-preflight-v0.4.1.cjs repair-gate --original samples/debian-bad.zip --proposed samples/debian-pause.zip --unit ssh.socket --strategy --allow-interruption cockpit.socket,ssh.socket --out review
~~~

两条都退出 **2**。前者拒绝删去共存阶段，后者给出待确认方案。阅读 `review/comparison.json` 的 `analysis.affected`、`original` 和 `proposed`。仅当接受这次模拟中断时，将下面两条命令的 REVIEW_ID 替换为顶层 `review_id`，保留其余参数。

~~~text
node socket-preflight-v0.4.1.cjs repair-gate --original samples/debian-bad.zip --proposed samples/debian-pause.zip --unit ssh.socket --strategy --allow-interruption cockpit.socket,ssh.socket --accept REVIEW_ID --out accepted
node socket-preflight-v0.4.1.cjs repair-gate --original samples/debian-bad.zip --proposed samples/debian-alternate.zip --unit ssh.socket --strategy --allow-interruption cockpit.socket,ssh.socket --accept REVIEW_ID --out swapped
~~~

第一条退出 **0**，记录选择并重新验包。第二条退出 **3**。另一份包也能独立通过静态检查，但之前选择的摘要失效，`swapped` 下没有交付标记。单独使用 `release` 时也会重新计算门禁结论并比对完整回执。

## 下游直接读取同一对 ZIP

另备 moonc 1.0.0-rc3 或更新的 MoonBit 工具链及联网的首次安装环境。在发行包根目录运行以下命令。示例从 Mooncakes 安装精确版本，读取部署 ZIP 字节，在当前进程完成两种对比。

~~~text
cd examples/moonbit_consumer
moon update
moon run --target js . -- ../../samples
~~~

输出包含 `TCP 9090 cockpit.socket:7 + 20-move-port.conf:3`、`candidate recreation required -> verified` 和 `pause still requires review`。不传目录也可以运行独立的内存示例。

## 样本与边界

`debian-bad.zip` 和 `debian-fixed.zip` 原样取自仓库 verification/debian。实验用 SSH 端口覆盖文件与 Debian 原始单元分开保存。构建时只替换 fixed 的 plan.json，生成 pending、rebuilt、pause 和 alternate，保留上游声明、来源和许可全文。旧版 fixed 使用第一版计划格式，单独门禁不会检查逐单元重建声明。新演示用第二版计划明确表达此要求。

`would-deploy.json` 表示模拟交付。重建声明仍需由部署系统执行，选择摘要不验证审批人的身份。工具不会启动服务、改变防火墙或接管端口。真实监听另见[v0.4.0 隔离实验](https://github.com/HhWw96/socket-preflight/releases/download/v0.4.0/systemd-matrix.json)。
