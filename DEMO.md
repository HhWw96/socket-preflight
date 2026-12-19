# SocketPreflight v0.3.0 三分钟演示

准备 Node.js 24 和 Python 3.10+。从 [GitHub v0.3.0](https://github.com/HhWw96/socket-preflight/releases/tag/v0.3.0) 下载 ZIP 和 `SHA256SUMS`，核对 SHA-256 后解压，在解压目录逐条运行。每轮用新目录。所有交付标记仅供演练。

## 0:00–1:00 · 同一目标，先找冲突再验证修复

~~~text
python package_deployment.py --plan examples/rollout/bad.json --output original.zip
python package_deployment.py --plan examples/rollout/repair.json --output repaired.zip
python repair_gate.py --original original.zip --proposed repaired.zip --unit next.socket --cli socket-preflight-v0.3.0.cjs --out strict-run
~~~

在 `strict-run/comparison.json` 查看 `analysis.stages[0].resolved`。原计划在 TCP 45391 冲突。修复方案在共存期暂用 45392，最终重建并恢复 45391。严格对比通过后自动复检。`receipt.json` 和 `would-deploy.json` 的 `bundle_sha256` 应与对比报告的 `proposed_sha256` 相同。

## 1:00–2:15 · 选择是否接受先停后启

~~~text
python package_deployment.py --plan examples/rollout/pause.json --output pause.zip
python repair_gate.py --original original.zip --proposed pause.zip --unit next.socket --strategy --allow-interruption legacy.socket,next.socket --cli socket-preflight-v0.3.0.cjs --out review
~~~

第二条预期退出 2，只有 `review/comparison.json`。比较 `analysis.original` 与 `analysis.proposed`，核对 `analysis.affected` 中两个服务的中断风险。仅在同意该方案时，把下方 REVIEW_ID 替换为报告顶层 `review_id` 的完整值并运行。应退出 0，生成选择记录、复检回执和演练标记。

~~~text
python repair_gate.py --original original.zip --proposed pause.zip --unit next.socket --strategy --allow-interruption legacy.socket,next.socket --cli socket-preflight-v0.3.0.cjs --out approved --accept REVIEW_ID
~~~

## 2:15–3:00 · 换成另一份已通过的包

~~~text
python deployment_pipeline.py release --bundle repaired.zip --cli socket-preflight-v0.3.0.cjs --receipt approved/receipt.json --marker substituted.json
~~~

两份部署包分别通过门禁，但批准的是 `pause.zip`。更换输入后预期退出 3，没有 `substituted.json`。[五项修复演练的托管记录](https://github.com/HhWw96/socket-preflight/releases/download/v0.3.0/repair-handoffs.json) 另测用对比报告冒充回执。

## 延伸实验 · Debian 的 Cockpit 和 SSH

实际测试使用相同的 SSH 测试单元连续完成共存、Cockpit 退出、仅重载和显式重建。可以对比 [实测记录](https://github.com/HhWw96/socket-preflight/releases/download/v0.3.0/systemd-matrix.json) 的 `continuous_cutovers`，逐步核对 `configured`、`listening` 和 `bind`。声明描述计划，真正切换仍需部署方执行并检查运行状态。下面的旧版单包样本用于复现共存冲突，未验证重建动作。

两份样本使用 Debian 13 发行包里的原始 `cockpit.socket` 和 `ssh.socket`。实验通过单独的 drop-in 把 SSH 迁到 Cockpit 正在使用的管理端口。样本各自含有原始版权声明以及 LGPL 2.1 与 CC0 1.0 完整许可文本（`notices/`）；`provenance.json` 记录各自来源和校验值。[Debian Cockpit](https://packages.debian.org/trixie/amd64/cockpit-ws/download) · [Debian OpenSSH](https://packages.debian.org/trixie/amd64/openssh-server/download)

### 说明切换窗口

将 `socket-preflight-v0.3.0.zip` 和 `SHA256SUMS` 下载到一个空目录。Windows 用 `Get-FileHash socket-preflight-v0.3.0.zip -Algorithm SHA256` 核对 ZIP，Linux 用 `sha256sum socket-preflight-v0.3.0.zip`。确认 SHA-256 与清单中同名条目一致后解压。[GitHub v0.3.0 发行页](https://github.com/HhWw96/socket-preflight/releases/tag/v0.3.0)

打开发行包中 `samples/debian-bad.zip` 内的 `plan.json`。部署前只启用 Cockpit，切换时两者共存，部署后只启用 SSH。目标允许双栈监听，Cockpit 的 `9090` 覆盖了 SSH 想使用的 `127.0.0.1:9090`。

### 提前定位冲突

安装 Python 3.10+ 和 Node.js 24 后，解压 SocketPreflight 发行包并在解压目录运行以下命令。

```text
python deployment_pipeline.py run --bundle samples/debian-bad.zip --cli socket-preflight-v0.3.0.cjs --out demo-bad
```

预期退出 `1`。在 `demo-bad/receipt.json` 查看 `rollout.transition.new_conflicts`，它指出原版 `cockpit.socket:7` 和实验 `20-move-port.conf:3`。Debian 13 / systemd 257 上，坏例两种顺序共 6 次均确认 `EADDRINUSE`。四个快照的 `systemd-analyze verify` 均通过。

可运行 `python -X utf8 summarize_receipt.py demo-bad/receipt.json` 查看 GitHub Actions 上同样的门禁摘要。

如需复查冲突的文件与行号，先解包部署输入，再从当前目录导出 SARIF。第二条命令预期退出 `1`。

```text
python -m zipfile -e samples/debian-bad.zip bad-plan
node socket-preflight-v0.3.0.cjs rollout --plan bad-plan/plan.json --sarif > bad.sarif
```

### 同一输入修正后放行

```text
python deployment_pipeline.py run --bundle samples/debian-fixed.zip --cli socket-preflight-v0.3.0.cjs --out demo-fixed
```

修正版在共存阶段让 SSH 临时改用 `19091`。Cockpit 退场后，SSH 再用 `9090`。命令预期退出 `0` 并写出 `demo-fixed/would-deploy.json`，其中的部署包 SHA-256 与门禁回执一致。隔离实测的 6 次共存全部成功。

如需演示从现有工作目录打包，可先用 `python -m zipfile -e samples/debian-fixed.zip prepared` 导出阶段目录，再运行 `python package_deployment.py --plan prepared/plan.json --output prepared/deployment.zip`。把这个 ZIP 交给同一条放行命令，换一个新的输出目录核对回执。

## 保存复验结果

回到与发行包同版本的源码目录，按 README 的“一条命令复验已下载的发行包”操作。检查 acceptance.json 中的 gate_exit_codes，坏例为 1，修正版为 0，更换 ZIP 为 3。另存原 ZIP、可信摘要和同次生成的各项 JSON 与 observations 目录 便于第三方复核。程序只生成演练标记，不部署服务。
