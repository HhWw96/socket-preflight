# SocketPreflight v0.4.1

SocketPreflight 在部署前检查拟同时启动的 systemd `.socket` 单元。它从配置快照选出生效的主文件和 drop-in，计算 TCP 监听地址，报告同一单元内或不同单元间争抢端口的两条配置及其生效行号。

**如果最终配置相同，为什么一种切换会失败？** SSH 与 Cockpit 在共存阶段争用 9090。让 SSH 暂用 19091，再显式重建切回 9090，可以保留共存要求。另一个选择是先停后启，这会改变可用性条件，必须单独确认。

[三分钟演示](DEMO.md) · [v0.4.1 发行与安装复验](https://github.com/HhWw96/socket-preflight/releases/download/v0.4.1/release-checks.json) · [双平台 CI](https://github.com/HhWw96/socket-preflight/actions/workflows/source-validation.yml) · [v0.4.0 真实监听与切换记录](https://github.com/HhWw96/socket-preflight/releases/download/v0.4.0/verification.md)

## 从源码快速复现

安装 [MoonBit](https://www.moonbitlang.com/download/)（moonc 1.0.0-rc3 或更新版本）与 Node.js 24。在仓库根目录运行以下命令。无需安装 Python、下载发行包或启动 systemd。

~~~text
moon run --target js --frozen cmd/verify -- consumer
~~~

命令会在临时目录编译一个使用本地库的独立示例。输出应包含 `TCP 9090 cockpit.socket:7 + 20-move-port.conf:3` 和 `candidate recreation required -> verified`。它还会检查先停后启方案仍需确认，结果不符时退出非零。完整测试见[从源码构建与验证](#从源码构建与验证)。

## 在发行包里重现一次上线冲突

下载并核对[发行 ZIP](https://github.com/HhWw96/socket-preflight/releases/download/v0.4.1/socket-preflight-v0.4.1.zip)，解压后在空白工作目录逐条执行。只需 Node.js 24。

~~~text
node socket-preflight-v0.4.1.cjs gate --bundle samples/debian-bad.zip --report conflict.json
node socket-preflight-v0.4.1.cjs summary conflict.json
node socket-preflight-v0.4.1.cjs repair-gate --original samples/debian-bad.zip --proposed samples/debian-rebuilt.zip --unit ssh.socket --out repaired
~~~

第一条预期退出 1。摘要定位到 Cockpit 第 7 行和 SSH 覆盖文件第 3 行。第三条通过后，`repaired` 内有对比、独立回执和模拟交付标记。将候选换成 `debian-pending.zip`，换用新输出目录，则因缺少重建声明退出 2。先停后启、明确确认与换包拦截见[三分钟演示](DEMO.md)。

在解压目录进入 `examples/moonbit_consumer`，运行 `moon update` 和 `moon run --target js . -- ../../samples`，可以让下游 MoonBit 应用直接读同一批 ZIP。源码仓库运行 `moon run --target js --frozen cmd/verify -- source` 可重建样本并复验。两条路径都不依赖 Python。

## 从 v0.3.0 升级

新版 CLI 由 MoonBit 编译，用户安装 Node.js 24 即可完成打包、预检、确认与交付演练。旧流水线可固定使用 v0.3.0。升级时把下列脚本替换成 `node socket-preflight-v0.4.1.cjs` 和对应的子命令，去掉 `--cli`，重新运行门禁。旧工具的回执和确认不能授权新版交付。

| 原脚本 | 新子命令 |
| --- | --- |
| package_deployment.py | package |
| gate_bundle.py | gate |
| summarize_receipt.py | summary |
| repair_gate.py | repair-gate |
| deployment_pipeline.py | run 或 release |

## 对比两份计划

在解压后的工具目录中运行以下命令。示例用 `legacy.socket` 和 `next.socket` 演示切换，端口为 45391 和 45392。Debian 真实配置样本和隔离实验另见 [DEMO.md](DEMO.md)。

~~~text
node socket-preflight-v0.4.1.cjs repair --original examples/rollout/bad.json --proposed examples/rollout/repair.json --unit next.socket --json
~~~

| 方式 | 保持的条件 | 下一步 |
| --- | --- | --- |
| 严格对比 `compare_repairs` | 服务、环境、阶段顺序、门禁策略和最终监听均须保留。仅允许指定单元临时换端口。 | `verified` 退出 0。用 `repair-gate` 自动复检同一候选部署包。 |
| 策略对比 `compare_strategy` | 允许调整顺序与共存窗口，保留起点、终点、服务集合和门禁策略。 | 指定允许中断的单元后，`review_required` 仍退出 2。人工确认具体方案后才能复检。 |

严格报告逐阶段列出已解决、残留、新增和无法确认的冲突。策略报告列出前后顺序和潜在中断范围，无法预测中断秒数。两者都可用 `trace_rebinds` 查看最早缺失重建声明的阶段。退出 1 表示发现阻断冲突，2 表示证据不足、目标不符或待确认，3 表示输入无效。`repair` 只做静态分析，部署复检另有回执。

## 严格修复后自动复检

每次演练请使用新的输出目录。

~~~text
node socket-preflight-v0.4.1.cjs package --plan examples/rollout/bad.json --output original.zip
node socket-preflight-v0.4.1.cjs package --plan examples/rollout/repair.json --output repaired.zip
node socket-preflight-v0.4.1.cjs repair-gate --original original.zip --proposed repaired.zip --unit next.socket --out strict-run
~~~

先查看 strict-run/comparison.json。对比成立后工具会自动写入独立的 receipt.json。只有复检通过并且输入内容仍然相符，才生成 would-deploy.json。该标记只用于演练。单独调用 repair 命令只分析快照。

## 确认替代方案后复检指定部署包

- repair-gate 支持 --strategy 和 --allow-interruption。首次比较会写入策略差异和确认摘要。核对服务与中断条件后，在新的输出目录用 --accept 加上该摘要复检。变更候选包、工具或确认内容都会使旧确认失效。

~~~text
node socket-preflight-v0.4.1.cjs package --plan examples/rollout/pause.json --output pause.zip
node socket-preflight-v0.4.1.cjs repair-gate --original original.zip --proposed pause.zip --unit next.socket --strategy --allow-interruption legacy.socket,next.socket --out review
~~~

检查 review/comparison.json 的 analysis 字段中的 original、proposed、affected 与 permitted。只有状态为 review_required 且能接受这些服务的中断时，才手动重复上述第二条命令，将输出目录改成 approved，追加 --accept 和报告中的完整 review_id。工具重算两份计划，对比确认摘要，复检候选包。摘要用于绑定本次选择。人员身份和审批权限由调用方控制，不能把自动回填摘要当作人工复核。

GitHub Actions 中的 Verify five repair handoffs 工作流只使用发行包内的测试样例，模拟选择并保存五条演练结果。它不处理生产部署申请。

## 观察 SSH 切换前后的实际监听

- 新增同一测试单元从 SSH 19091 到 9090 的连续实验。先核对发布工具对 Debian 样本的静态判定，再记录仅重载与显式重建后的 systemd 属性、内核监听标识和端口占用。
- 在两套可丢弃的隔离 Linux 环境分别运行 scripts/verify_systemd_runtime.py，每套另做三次连续切换。实验使用带随机前缀的单元与独立网络命名空间。

## 部署方案对比与复验

- 将两种方案对比与五种交付演练纳入公开包验收，交叉核对工具、发行包和回执。新增三分钟示例与独立双计划耗时测量。
- 策略对比复用各阶段的监听分析。默认策略只将选定单元的新增阻断冲突计入修复目标，防止误用其他服务的失败。补测保留冲突、重复监听和覆盖不足。

## 发布与安装

当前版本提供 GitHub CLI 发行包和 Mooncakes 模块。两者都可按版本获取。较早的二进制包可从发行历史下载。[GitHub v0.4.1](https://github.com/HhWw96/socket-preflight/releases/tag/v0.4.1) · [Mooncakes](https://mooncakes.io/docs/HhWw96/socket-preflight@0.4.1/)

项目原创实现采用 MIT 许可证。Debian 示例中原始单元仍按上游许可分发；两份示例 ZIP 各自随附原版权声明和 LGPL 2.1、CC0 1.0 完整文本，发行 ZIP 根目录也包含两份全文。[MIT 许可证](LICENSE) · [第三方声明](THIRD_PARTY.md) · [LGPL 2.1 全文](LICENSE-LGPL-2.1) · [CC0 1.0 全文](LICENSE-CC0-1.0)

在 MoonBit 项目中安装当前版本。

```text
moon add HhWw96/socket-preflight@0.4.1
```

## 在 MoonBit 中预览需要重建的监听

对相邻两阶段的 StageInput 调用 preview_rebinds，能得到保留单元的绑定变化、环境变化和两侧配置行。新增与移除的单元不在列表中。重排监听或移动注释不会产生变更，重复次数和 IPv6 模式变化则会。输入不完整时返回 Err。这个接口忽略已填写的重建声明，便于复核计划。部署前仍需核对实际重建操作，并用 analyze_staged_rollout_with_rebinds 检查完整阶段链。

[可运行的下游项目](examples/moonbit_consumer/main.mbt) 演示 legacy.socket 从双栈收窄到 IPv6-only。先预览，再分别验证缺少重建确认和显式确认的结果。进入 examples/moonbit_consumer，运行以下命令。

```text
moon update
moon run --target js --deny-warn .
```

## 运行

从导出目录发现 `.socket` 文件时，运行 `node socket-preflight-v0.4.1.cjs inventory --root examples/conflict --json`。清单列出候选名称、每个片段的路径和类型，以及该路径是否参与扫描。它只读取目录和文件类型，单元是否会启动仍由部署计划决定。退出码 `2` 表示某些目录或条目无法读取，已发现的候选仍保留。

解压发行包，在解压目录用 Node.js 24 运行。示例中的 `public.socket` 监听 `[::]:45391`，并允许 IPv4 共用 IPv6 监听。`admin.socket` 的配置覆盖另外加入了 `127.0.0.1:45391`。

```text
node socket-preflight-v0.4.1.cjs scan --root examples/conflict --ipv6 enabled admin.socket public.socket
```

程序退出 `1`，指出 `etc/systemd/system/admin.socket.d/20-site.conf:2` 和 `usr/lib/systemd/system/public.socket:5`。同名但低优先级的 `20-site.conf` 不参与判定。下面的对照样本用 `90-reset.conf` 清除 admin 之前的两个监听地址，再加一个新端口。退出 `0`，输出重置发生的位置。

```text
node socket-preflight-v0.4.1.cjs scan --root examples/fixed --ipv6 enabled admin.socket public.socket
```

加 `--json` 可接入流水线。JSON 包含 `schema_version: 1`、选中的文件、被覆盖的文件、被清除的原始监听、可比较端点、冲突及未覆盖条件。每个冲突给出两侧规范化地址和从 1 开始的行号。跨物理行的配置另带结束行号。

| 退出码 | 状态 | 含义 |
| --- | --- | --- |
| `0` | `clear` | 在声明的输入和本版覆盖范围内未发现监听冲突。 |
| `1` | `conflict` | 有确定的地址覆盖冲突。若另有未覆盖的配置，也保留在报告里。 |
| `2` | `inconclusive` | 覆盖不足，或目标环境的关键条件未知。 |
| `3` | `input_error` | 参数、快照文件、配置结构或输入容量有错误。若有其他单元的冲突，仍保留已计算的结果。 |

## 部署前比较

`compare` 以同一组单元及目标内核设置比较部署前后的两个快照。下例模拟把修正后的快照换成有冲突的候选，退出 `1`。互换两个路径，已消除的冲突仍显示来源，命令退出 `0`。

```text
node socket-preflight-v0.4.1.cjs compare --baseline examples/fixed --candidate examples/conflict --ipv6 enabled --json admin.socket public.socket
```

结果包含 `new_conflicts`、`existing_conflicts`、`resolved_conflicts` 和两份扫描报告。按单元和规范化的绑定地址逐对匹配，保留配对次数。移动配置行或改变等价地址写法不会产生新的发现。同一地址重复监听从两条增至三条时，冲突从一对增至三对，新增两对会阻止放行。配对按加载顺序匹配，行号用于定位，不推断哪一行由谁新增。如果某个配对的另一侧没有足够证据，差异留在 `uncertain_new` 或 `uncertain_resolved`。详情截断也会使比较不完整。

对比命令中，`0` 表示比较完整且没有新增冲突，`1` 表示存在已确认的新增冲突，`2` 表示没有已确认的新增冲突且比较不完整，`3` 表示输入有误。部署流水线可按退出码分别处理回归、覆盖缺口和输入故障。

主机网络设置也可单独比较。对 `compare` 传入 `--candidate-ipv6` 或 `--candidate-bindv6only` 即可覆盖候选环境，基线继续使用原来的环境选项。即使两份配置相同，也能检查将 `net.ipv6.bindv6only` 从 `1` 改为 `0` 是否引入双栈重叠。目标值未知且会影响判定时，结果仍为未确定。MoonBit 提供显式的 `compare_target_reports` 接口，常规 `compare_reports` 继续要求两侧使用同环境。

代码审查可对 `scan` 或 `compare` 使用 `--sarif` 输出 SARIF 2.1.0。例如从工作区根目录执行 `node socket-preflight-v0.4.1.cjs compare --baseline examples/fixed --candidate examples/conflict --ipv6 enabled --sarif admin.socket public.socket > preflight.sarif`。结果保留两处来源和各自的行号。比较输出包含新增冲突、待确认变化和覆盖问题。路径对应当前工作区，退出码沿用原命令。

## 部署切换阶段

`rollout` 接受一份 UTF-8 JSON 计划，把候选和可选的共存阶段分别与部署前比较。旧单元和新单元分别能够监听，但在切换窗口同时启用会抢同一端口。两条命令分别退出 `1` 和 `0`。

```text
node socket-preflight-v0.4.1.cjs rollout --plan examples/rollout/bad.json
node socket-preflight-v0.4.1.cjs rollout --plan examples/rollout/fixed.json --json
```

使用 `rollout --plan <plan.json> --sarif` 可导出阶段名称、端口及冲突双方来源。采用 `require-clear` 时，阶段内已有的冲突也会标为错误。若监听是否重建仍待确认，报告列出受影响的阶段。与 `--json` 一样，SARIF 保留门禁退出码。

计划采用 `schema_version: 1`，含 `environment`（`ipv6` 和 `bindv6only`）、`baseline`、`candidate` 及可选 `transition`。每个阶段填写 `root` 和 `units`。相对目录以计划文件所在目录为准，所有阶段的路径组件须与实际目录项完全同名，空阶段也要核对路径。`units` 列表显式声明会同时监听的 0–64 个单元，空列表表示该阶段没有监听单元。声明存在却缺少配置会返回输入错误。

报告的 `transition` 和 `candidate` 分别包含一份相对于基线的比较报告。任一阶段确认新增即退出 `1`，覆盖不足时退出 `2`，输入错误优先退出 `3`。退出 `0` 表示所有已声明阶段覆盖完整且没有新增。

多批次切换可用 `schema_version: 2`。以有序的 `checkpoints` 数组替代 `transition`，每个阶段包含唯一的 `name`、`root` 和 `units`。最多支持八个检查点，所有阶段合计最多 4 Mi 字符的生效配置。结果顺序与计划一致，各检查点分别和同一基线比较。JSON 中基线记录放在 `candidate.baseline`，检查点下的比较结果省略重复的基线。发行包内的 `examples/rollout/checkpoints.json` 展示前一检查点正常、后一检查点冲突且最终候选正常的情况。MoonBit 调用方可用 `analyze_checkpoint_rollout` 比较静态快照。

Schema 2 可设置 `"policy": "require-clear"`。任一检查点或最终候选出现已确认的冲突时，整体状态为 `conflict`，退出 `1`。这个策略也阻拦从基线沿用的冲突，允许已在各阶段解决的基线冲突。默认策略 `new-conflicts` 只阻拦已确认的新增冲突。部署 ZIP 中的策略随计划一同进入产物校验。MoonBit 可调用 `analyze_strict_checkpoint_rollout`。

Schema 2 的基线、每个检查点和候选可单独设置 `environment`，填写 `ipv6` 与 `bindv6only`。省略时使用计划顶层默认值。相邻阶段保留同名单元时，门禁检查环境和生效绑定是否一致。端口、规范化地址或 IPv6 模式变化后，已打开的监听需要确认重建。重新排序与注释改动允许沿用原监听。只有该阶段所有监听确实重建时，才设置 `rebind_all: true`。待确认状态会随单元延续到后续阶段，直到该单元移除或明确重建。报告在 `issues` 中列出受影响的阶段和单元，只为其余阶段输出比较结果。

如果部署过程只重启某些套接字，可在检查点或候选中声明 `"rebind_units": ["ssh.socket"]`。每个名称必须是该阶段列出的单元，且只能出现一次。同一阶段使用一项重建声明。只执行 `daemon-reload` 时，受影响的监听仍需确认。MoonBit 调用者可通过 `analyze_staged_rollout_with_rebinds` 按检查点名称或 `candidate` 传入单元列表。

任何阶段待确认时，整个计划的 `complete` 为 `false`。门禁优先报告输入错误（退出 `3`），随后报告策略拦截的已确认冲突（退出 `1`），仅有待确认项时退出 `2`。MoonBit 调用方可用 `analyze_staged_rollout`。

## Debian 发行包样本

`python scripts/build_debian_example.py --out verification/debian` 从锁定的 Debian 13 软件包抽取原始 `cockpit.socket` 和 `ssh.socket`，保留原始版权声明，嵌入来自锁定 Debian base-files 软件包的完整许可文本及校验值。它生成两个可独立分发的部署配置 ZIP。坏例让 SSH 在共存阶段抢占 Cockpit 的 `9090`，修正版在该阶段让 SSH 临时使用 `19091`。两例的部署后阶段相同。解压样本后可以把 `plan.json` 直接交给 `rollout --plan`。

## 部署 ZIP 门禁

其他 GitHub 仓库可在上传部署产物后调用可复用门禁。将下面片段放入调用方的 `jobs`，其中 `build` 用 `actions/upload-artifact` 上传产物 `deployment-input`，产物根目录包含 `deployment.zip`。从发行页的 `SHA256SUMS` 获取发行 ZIP 的摘要，保存到调用方仓库变量 `SOCKET_PREFLIGHT_RELEASE_SHA256`。

```yaml
  preflight:
    needs: build
    uses: HhWw96/socket-preflight/.github/workflows/preflight.yml@v0.4.1
    with:
      deployment_artifact: deployment-input
      release_tag: v0.4.1
      release_sha256: ${{ vars.SOCKET_PREFLIGHT_RELEASE_SHA256 }}
      receipt_artifact: socketpreflight-receipt
```

门禁结果会显示在 GitHub Actions 摘要。打开 `socketpreflight-receipt` 产物可下载 `summary.md` 和完整的 `receipt.json`。发布作业依赖 `preflight`。取回回执后，用同一发行版的 `release` 核对实际交付 ZIP 和 CLI 的哈希，再继续部署。

现有工作目录可按计划打包。各阶段的 `root` 相对计划文件所在目录，ZIP 收录这些目录及其内容，并把计划文件原样存为 `plan.json`。存在的根级 notices/ 目录与 provenance.json 文件也一并保留。输出可以放在计划旁边，需在所选阶段和通知目录之外。

```text
node socket-preflight-v0.4.1.cjs package --plan workspace/rollout.json --output workspace/deployment.zip
```

需要收录整个预备目录（含其他非阶段文件），或有阶段使用 `root: "."` 时，用 `node socket-preflight-v0.4.1.cjs package --input prepared --output deployment.zip`。两种方式都保留空阶段目录，校验包内根路径，拒绝链接、大小写或类型冲突、超限内容和已有输出，并返回 ZIP 的 SHA-256。相同输入会生成字节一致的 ZIP。在内存中逐项验证 ZIP 路径、文件类型与内容，按原始大小写选择配置。

将现有格式的 `plan.json` 放在部署 ZIP 根目录，阶段的 `root` 指向包内目录。在解压后的 SocketPreflight 发行包目录运行以下命令。需要 Node.js 24。

```text
node socket-preflight-v0.4.1.cjs gate --bundle deployment.zip --report receipt.json
```

门禁在独立临时目录解包，用 MoonBit CLI 检查计划。回执记录实际读取的 ZIP 和 CLI 的 SHA-256、退出码及完整的 `rollout` JSON。退出 `0` 表示回执已写入且可放行，`1` 表示新增冲突，`2` 表示覆盖不足，`3` 表示输入、执行或回执写入失败。ZIP 上限为 32 MiB，最多 4096 条目，展开上限 64 MiB。目录、文件和阶段路径使用可携带的 ASCII 文件名。

发行包中的 `samples` 已包含两份锁定的 Debian 示例。解压后可执行本地流水线演练，每个 `--out` 使用新目录。

```text
node socket-preflight-v0.4.1.cjs run --bundle samples/debian-bad.zip --out run-bad
node socket-preflight-v0.4.1.cjs run --bundle samples/debian-fixed.zip --out run-fixed
```

坏例退出 `1` 并保留回执。修正版再次核对部署 ZIP 和工具 SHA-256 后生成 `would-deploy.json`。该记录代表演练放行。仓库源码中的 GitHub Actions 工作流以指定的发布标签和发行包 SHA-256 为输入，分别可运行 `bad` 和 `fixed`。门禁步骤失败时下游作业跳过，门禁回执仍可下载。

## 快照与判定范围

源码中的 `scripts/verify_systemd_runtime.py` 可在一次性 Debian 13 或 Ubuntu 24.04 环境对照指定发行包。用 root、`CI=true`、systemd PID 1、Node.js 24 和 `--disposable-vm --release-zip <发行ZIP> --sha256 <发行ZIP摘要> --report <新JSONL>` 运行。每个环境记录 10 个场景和 54 次启动，逐例保存生效监听、静态检查、配置来源与实际结果。额外用 `BindIPv6Only` 覆盖文件验证只重载和重建后的实际绑定。日常离线门禁可在没有 systemd 的环境执行。

`examples/rollout` 包含依据公开故障重建的部署前、共存、部署后和修正快照。用下面两条命令单独检查共存窗口，预期先退出 `1`，再退出 `0`。 [systemd #14044](https://github.com/systemd/systemd/issues/14044)

```text
node socket-preflight-v0.4.1.cjs scan --root examples/rollout/overlap --ipv6 enabled legacy.socket next.socket
node socket-preflight-v0.4.1.cjs scan --root examples/rollout/fixed --ipv6 enabled legacy.socket next.socket
```

`--root` 应指向静态导出目录。将文件放在 `etc/systemd/system`、`run/systemd/system`、`usr/local/lib/systemd/system` 或 `usr/lib/systemd/system`，相对根目录保留这个结构。命令行列出的 1–64 个单元构成**一组会同时监听且位于同一网络命名空间的 system 单元**。只指定一个单元时，检查其生效监听之间的冲突，例如未清除原监听就追加覆盖相同地址的 drop-in。部署方负责选定单元并确认快照完整。请勿将活动主机根目录当作完整的离线快照。

- 主文件按 `/etc`、`/run`、`/usr/local/lib`、`/usr/lib` 的顺序择一。drop-in 在每条路径内先查完整单元名，再由长到短查带连字符的前缀，最后查所有路径下的类型级 `socket.d`。同名取第一个，不同文件名按字节顺序跨目录应用。支持常规 ASCII 单元名和 drop-in 名、UTF-8、CRLF、注释和续行。`ListenStream` 的重复非空赋值累加。已知类型的空 `Listen*=` 会清除共享列表，包括其他类型的旧监听。
- 仅比较普通 TCP 的 `ListenStream`。支持字面 IPv4、无地址域的 IPv6，以及 `1–65535` 的十进制裸端口。IPv6 通配为双栈时也覆盖 IPv4。可双栈绑定的 IPv4 映射单播地址会占用对应的 IPv4 地址，例如 `[::ffff:7f00:1]:45391` 与 `127.0.0.1:45391`。JSON 保留原配置，并以 `mapped_ipv4` 标出映射。
- `--ipv6` 表示目标环境的 IPv6 能力。未知时裸端口无法确定使用哪个地址族，显式 IPv6 也会提示未覆盖。裸端口在目标不支持 IPv6 时回退到 IPv4 通配。若生效的 `BindIPv6Only` 为默认，IPv6 通配只有提供目标 `--bindv6only 0` 或 `1` 后才知道是否覆盖 IPv4。参数缺省都视为 `unknown`，程序不会拿运行机器的 IPv6 状态代替目标机器。
- IPv6-only 配置里的 IPv4 映射地址会提示不能绑定。映射的 IPv4 通配、IPv6 地址域、生效的其他监听类型、模板与别名、符号链接、设备绑定、`ReusePort`、自定义网络命名空间和非默认协议等超出本版。发现生成器输出等超出范围的路径会标记相应单元未覆盖。未导出的文件、启动依赖、集合外进程占用、服务自身的额外监听和网络地址是否存在需要另行验证。

单文件上限 256 KiB，每个 drop-in 目录最多 128 个候选文件，选中文本总量上限 4 Mi 字符，可比较的监听条目上限 512。JSON 始终给出发现的冲突总数，详情最多保留 256 对。

扫描按端口索引具体地址、IPv4 与 IPv6 通配地址和双栈覆盖数。达到 256 对详情上限后仍精确统计配对总数。回执摘要按阶段列出活动配对、已知新增与不确定配对，并提示基线截断。scripts/benchmark.py 比较六组端到端工作负载，含 512 条同端口双栈通配监听，逐次核对除版本外的完整 JSON。

快照根路径及内部的主文件、搜索目录和 drop-in 路径都按实际目录项的字面大小写逐级匹配，与运行系统的文件名大小写行为无关。请提供实际长文件名路径，门禁自行创建的临时目录使用其实际位置。目录探测在每个快照内缓存，单个目录最多检查 4096 个条目；打开生效文件前重新核对实际名称及类型。`compare` 对两份快照各自建立缓存。请在导出结束后运行，整个检查期间保持目录内容稳定。

行为参考 [systemd.unit（v257）](https://www.freedesktop.org/software/systemd/man/257/systemd.unit.html)、[systemd.socket（v257）](https://www.freedesktop.org/software/systemd/man/257/systemd.socket.html) 和 [systemd.syntax（v257）](https://www.freedesktop.org/software/systemd/man/257/systemd.syntax.html)。实际需求实例见 [systemd #14044](https://github.com/systemd/systemd/issues/14044)。

## 复验监听重置

同一端口上，旧配置使用通配地址，另一个单元监听回环地址。部署时在 drop-in 中用空的 `ListenStream=` 或 `ListenDatagram=` 清空共享监听列表，再写入 `127.0.0.2`，两者应该可以共存。反过来改成通配监听就会冲突。`scan --json` 的 `resets[].cleared` 保留被清除的配置行，`active_listen` 给出生效行。

在专用、可丢弃的 Debian 13 或 Ubuntu 24.04 VM 中运行下列命令。脚本校验指定包的 SHA-256，在私有网络命名空间内对照 manager 的生效监听和实际启动结果。四组重置场景各交换启动顺序并重复三轮。文件名场景由另一条独立命令复验。

```text
sudo env CI=true python3 scripts/verify_systemd_runtime.py --disposable-vm --release-zip <发行ZIP> --sha256 <发行ZIP摘要> --report <新JSONL>
```

## 一条命令复验已下载的发行包

在与发行版同名的可信 Git 标签源码目录中，准备 Node.js 24。从发行页下载 ZIP，并从可信渠道核对 SHA256SUMS 中该 ZIP 的 64 位摘要。把下方占位符替换为实际值，指定一个尚不存在的报告目录。复验工具从对应标签编译，需要 MoonBit 和 Node.js 24。发行包里的部署命令只需 Node.js。

```text
moon run --target js --frozen cmd/verify -- accept socket-preflight-v0.4.1.zip TRUSTED_SHA256 replay-results
```

脚本在执行包内代码前核对摘要，随后只用已核对的副本运行许可、CLI、切换、部署 ZIP、回执交付、文件名和双计划修复检查。通过后生成 acceptance.json，记录版本、ZIP 与 CLI 摘要、每项报告的 SHA-256 及平台跳过项。摘要不匹配或各组证据不一致时以非零状态退出。该命令只验证下载包，源码编译、Mooncakes 安装、真实 systemd 启动是独立的验证步骤。

## 从源码构建与验证

配置解析、覆盖顺序、地址规范化和冲突判定由 MoonBit 实现。Node.js 提供文件、摘要和子进程调用。源码构建不安装第三方包，使用 MoonBit 标准库。`select_files` 和 `analyze` 也可独立接受调用方提供的已导出文件。

源码验证需要 `moonc 1.0.0-rc3` 或更新版本与 Node.js 24。安装后运行 `moon version --all` 确认 `moonc` 版本。GitHub Actions 固定使用 `1.0.0-rc3+59b6157b9` 和对应 core，并在构建前核对实际编译器版本。Windows 和 Ubuntu 同时运行普通与 release 模式的 JS 测试。[MoonBit 安装说明](https://www.moonbitlang.com/download/) · [源码验证工作流](.github/workflows/source-validation.yml)

```text
moon run --target js --frozen cmd/verify -- source
moon test --target js --frozen --release --deny-warn
```

第一条命令生成发行 ZIP、可执行 CLI 和 `_build/source-validation/acceptance.json`，覆盖检查、测试、构建和发行包复验。只需生成发行包时可运行 `moon run --target js --frozen cmd/verify -- build`。

### 可选性能对照

```text
python scripts/benchmark.py dist/socket-preflight-v0.3.0.cjs dist/socket-preflight-v0.4.1.cjs --runs 7 --report local-benchmark.json
python scripts/benchmark_core.py 0.3.0 0.4.1 --report core-benchmark.json
python scripts/benchmark_repairs.py dist/socket-preflight-v0.4.1.cjs --runs 7 --report repair-benchmark.json
```

三条基准命令为可选步骤，需要 Python 3.10+，按需准备两份本地 CLI 和包含两个可信版本标签的完整 Git 仓库。内存基准用相同编译器从标签构建下游模块，对 512 条独立、重复及通配监听各预热 25 次，交替测量 9 轮，每轮调用 100 次。记录原始样本、中位数和冲突总数。

MoonBit 构建命令执行类型检查和单元测试，校验两份 Debian 样本及许可全文后生成 `dist/`。在 Windows 或 Ubuntu 上可运行 `moon run --target js --frozen cmd/verify -- source` 一次完成源码构建、发行包（含两份样本许可原文的 SHA-256 校验）、部署门禁复验，以及 MoonBit 下游示例验证。归档测试在独立临时目录解压并运行 CLI。主分支推送与 PR 自动执行同一套检查。[源码验证](https://github.com/HhWw96/socket-preflight/actions/workflows/source-validation.yml)

在单独可丢弃的 Linux VM 中，`sudo env CI=true python3 scripts/verify_systemd.py --disposable-vm` 以私有网络命名空间运行相同样本和变体，对照 `systemd-analyze verify`、manager 加载结果和真实监听。

跨文件系统验证可运行 `moon run --target js --frozen cmd/verify -- paths dist/socket-preflight-v0.4.1.zip case-paths.json`。报告记录实际文件系统是否区分大小写，及各夹具的主文件、drop-in 顺序、端口与退出码。CI 比较各系统的共同检查结果；区分大小写时还检查同目录的大小写不同单元能独立选择。将两种文件系统的报告交给 `moon run --target js --frozen cmd/verify -- parity windows.json linux.json parity.json` 可复核一致性。两份报告须来自不同系统，且一份区分大小写，另一份不区分。复核会逐项对照预期结果，包含区分大小写时独有的同名单元用例。专用 Linux VM 还可用 `scripts/verify_case_systemd.py --disposable-vm --release-zip <发行ZIP> --sha256 <发行ZIP摘要> --report <新JSONL>` 逐例对照 systemd。

如果导出过程会合并不同大小写的文件，预检输入就不再是完整的 Linux 快照。请保留原始部署 ZIP 或在 Linux 文件系统上制作完整导出；包处理会拒绝无法移植的大小写冲突。

在项目源码目录，Windows 和 Linux 可用同一条命令核对发给用户的 ZIP。它解压运行旧接口和部署切换案例，并核对已保存的 systemd 实验回执。下游 MoonBit 模块调用 `analyze_rollout(RolloutInput)`，传入已按加载顺序选择的配置文本。下方第三条命令在一个新的临时 workspace 里运行独立下游模块。

```text
moon run --target js --frozen cmd/verify -- licenses dist/socket-preflight-v0.4.1.zip licenses.json
moon run --target js --frozen cmd/verify -- release dist/socket-preflight-v0.4.1.zip release.json
moon run --target js --frozen cmd/verify -- consumer
```

要从头重做四阶段 systemd 对照，可在一台可丢弃的 Linux VM 执行 `sudo env CI=true python3 scripts/verify_rollout_systemd.py --disposable-vm`。脚本用私有网络命名空间启动测试单元，并输出可保存的 JSONL。

首版在 Ubuntu 24.04.5 / systemd 255 上跑完了 5 个场景、30 次实际启动对照。`systemd-analyze verify` 在 5 个场景均通过，其中两个双栈场景的第二个监听在真实启动时失败。预检器在同两组数据上报告冲突，其余三组与 manager 的生效监听一致。完整记录保存在源码目录的 `verification/`。

版本从 `v0.0.1` 起按 `v0.0.X` 更新。每次修改版本时同步 `moon.mod`、`model.mbt`、示例命令和 [CHANGELOG.md](CHANGELOG.md)。构建时校验 CLI 自报版本与模块版本一致，并写入 `SHA256SUMS`。

## 可复现的版本对比

[进程用例](verification/contracts/)沿用 v0.3.0 的期望结果。主 CI 在 Windows 和 Ubuntu 分别运行检查、构建、测试与许可审计，再比对 24 项可移植的路径观察。构建、主要功能测试和打包判断在 MoonBit 中，Node.js 提供文件、进程和摘要接口。Python 用于真实 Linux 系统对照、样本采集和历史版本基准。仓库没有调整语言分类。

~~~text
moon run --target js --frozen cmd/verify -- debian dist/socket-preflight-v0.4.1.zip scenarios.json
moon run --target js --frozen cmd/verify -- timings dist/socket-preflight-v0.4.1.zip timings.json
~~~

第一条用独立 CLI 进程重演 Debian 的七个结论。第二条单独测 ZIP 读写、计划分析和两种对比，预热 3 次后保存 9 次原始耗时。两条都用于本地可信构建。外部下载包请先核对摘要，再用 `accept`。

## 从 MoonBit 直接读取部署 ZIP

引入 `HhWw96/socket-preflight/bundle`，传入完整的 `Bytes`。JS 目标的[独立项目](examples/moonbit_consumer)在内存中生成四个计划，无需启动 CLI。

- `@bundle.read(data)` 返回 `Result[CheckedBundle, String]`。成功时检查 `exit_code`，0 表示计划通过，1 表示冲突，2 表示信息不完整。通过 `plan` 和 `report` 追溯生效配置。输入错误为 `Err`。
- `@bundle.compare_repairs(before, after, unit)` 返回严格方案报告。只有 `verified` 表示原约束下的修复成立。
- `@bundle.compare_strategy(before, after, unit, permitted)` 返回策略报告。允许中断的范围不等于用户确认。库不写回执、不执行部署。
