#set document(title: "图解 dplyr.jl 的运行框架")
#let ink = rgb("#18344b")
#let muted = rgb("#486276")
#let teal = rgb("#006d62")
#let mint = rgb("#e1f4ee")
#let blue = rgb("#e7effb")
#let gray = rgb("#f1f5f8")
#let sand = rgb("#fff0d9")
#set page(
  paper: "a4", margin: (x: 19mm, y: 21mm),
  header: text(size: 9pt, fill: muted)[TableAlgebra.jl #h(1fr) dplyr.jl / 运行框架],
  footer: align(right, text(size: 9pt, fill: muted)[#context counter(page).display("1 / 1", both: true)]),
)
#set text(lang: "zh", font: ("Libertinus Serif", "PingFang SC"), size: 11pt, fill: ink)
#set par(leading: 0.65em)
#show heading.where(level: 1): set text(size: 22pt)
#show heading.where(level: 2): set text(size: 14pt, fill: teal)
#show raw: set text(font: ("DejaVu Sans Mono", "PingFang SC"), size: 9pt)
#show raw.where(block: true): it => block(width: 100%, fill: gray, inset: 10pt, radius: 4pt, it)

#let arrow = text(size: 16pt, fill: teal)[→]
#let node(body, color: gray) = block(width: 100%, inset: (x: 3pt, y: 8pt), radius: 4pt, fill: color, align(center, body))
#let flow(..items) = grid(
  columns: items.pos().map(x => 1fr).intersperse(21pt), align: center + horizon,
  ..items.pos().intersperse(arrow),
)
#let stage(title, label, color: gray) = node(color: color)[*#title* #v(3pt) #label]
#let small(body) = text(size: 9.5pt, fill: muted, body)

= 一条管道，两个阶段

*宏展开时读代码，运行时读数据。* 以计算各站点流量均值为例：

```julia
using DataFrames, TableAlgebra
obs = DataFrame(site=[2, 1, 2, 1], Q=[10., 20., 50., 40.])

result = @dplyr obs |>
    filter(Q > 15) |>
    group_by(site) |>
    summarise(avg=mean(Q), rows=n())
```

== 数据怎样变成结果？

#let data(cols, ..cells) = table(
    columns: (1fr,) * cols, align: center, stroke: none, inset: (x: 1pt, y: 6pt),
    fill: (_, y) => if y == 0 { ink } else { gray },
    ..cells.pos().enumerate().map(((i, x)) => if i < cols { text(size: 10pt, fill: white, x) } else { x }),
)
#let group(color, body) = table.cell(fill: color, body)
#grid(
  columns: (1fr, 22pt, 1fr, 22pt, 1fr, 22pt, 1fr), align: center + top, row-gutter: 7pt,
  [*原表*], [], [*筛选*], [], [*分组*], [], [*汇总*],
  data(2, [site], [Q], group(sand, [2]), group(sand, [#strike[10]]), [1], [20], [2], [50], [1], [40]),
  align(horizon, arrow), data(2, [site], [Q], [1], [20], [2], [50], [1], [40]),
  align(horizon, arrow), data(2, [site], [Q], group(mint, [1]), group(mint, [20, 40]), group(blue, [2]), group(blue, [50])),
  align(horizon, arrow), data(3, [site], [avg], [rows], group(mint, [1]), group(mint, [30]), group(mint, [2]),
    group(blue, [2]), group(blue, [50]), group(blue, [1])),
)

#small[站点 2 的 10 被筛掉，只剩 50。图中展示计算顺序，并不意味着每一步都要创建一张表。]

== 为什么能把三步合在一起？

`@dplyr` 从最外层的 `|>` 开始拆解，再把动词还原为书写顺序。

#node[
  `((obs |> filter(…)) |> group_by(…)) |> summarise(…)` \
  #text(fill: teal, size: 15pt)[↓] \
  输入表 `obs` #h(16pt) 动词列表 `[filter(…), group_by(…), summarise(…)]`
]

#v(4pt)
*① 宏展开*　把三个动词编成一份计划，生成调用执行器的代码。

#flow(
  stage([拆开管道], [`@dplyr`], color: mint),
  stage([判断能否合并], [`can_fuse`], color: mint),
  stage([生成汇总计划], [`plan`], color: mint),
)
#v(4pt)
*② 运行时*　把表和计划交给执行器。本例只需调用一次 Rust。

#flow(
  stage([输入表和计划], [`obs` + `plan(…)`], color: blue),
  stage([执行计划], [`run_plan`], color: blue),
  stage([返回结果表], [`DataFrame`], color: blue),
)
#align(center, small[三个动词描述计算顺序，但 Julia 只需接收最后的两行结果。])

#pagebreak()
= 一份计划，怎样执行？

== 计划里写了什么？

`plan` 把上一页的查询拆成三部分。中间的 `steps` 是一个 `Vector{Step}`。

#flow(
  stage([输入列], [`Q, site`]),
  stage([操作步骤], [按顺序执行 4 步], color: mint),
  stage([输出列], [`site, avg, rows`]),
)

#table(
  columns: (1fr, auto, 1fr), align: (left, center, left), stroke: none, inset: 6pt,
  fill: (x, y) => if y == 0 { blue } else if x == 1 { mint } else { gray },
  [*查询中的操作*], [*计划中的指令*], [*含义*],
  [`filter(Q > 15)`], [`Step(0, 0, 15)`], [第 0 列大于 15],
  [`group_by(site)`], [`Step(12, 1, 0)`], [按第 1 列分组，P3 占位],
  [`avg = mean(Q)`], [`Step(14, 0, false)`], [第 0 列求均值，`na_rm=false`],
  [`rows = n()`], [`Step(13, 0, 0)`], [统计行数，P2、P3 占位],
)
#grid(
  columns: (1fr, 1fr, 2fr), gutter: 2pt,
  node(color: blue)[P1 · 操作码 `op` \ 4 字节],
  node(color: gray)[P2 · 列号 `column` \ 4 字节],
  node(color: mint)[P3 · 参数 `value` \ 8 字节],
)
#small[每条指令 16 字节，列号从 0 开始。`value::UInt64` 只负责存储，操作码决定如何读取：`Step(0, 0, 15)` 按 `Int64` 读取；`Step(6, 0, 15.5)` 保存 `Float64` 的原始位模式。Julia 用 `reinterpret`，Rust 用 `f64::from_bits`，均可无损还原 `15.5`。加载时用 `dplyr_abi_version()` 核对版本。仅支持 ABI 3，`dplyr_run` 直接读取指令。]

== 谁来执行？

#grid(
  columns: (1fr, 1fr), column-gutter: 12pt, align: center,
  grid.cell(colspan: 2, node[*`run_plan`*　选择执行路径]),
  [#text(fill: teal, size: 16pt)[↙]], [#text(fill: teal, size: 16pt)[↘]],
  stage([Julia 执行器], [`run_julia`], color: mint),
  stage([Rust 执行器], [`run_native`], color: blue),
  [↓], [↓],
  node[无分组汇总 `run_ungrouped` \ 分组汇总 `run_grouped`],
  node[`ccall` → Rust `query` \ 本例的筛选、分组和汇总一次提交],
)

#small[*默认*：无筛选、无分组的汇总先尝试 Julia 整数优化，不适用时调用 Rust。\
*`julia_only=true`*：只走左侧。计划不支持的操作由 Julia 逐步执行，不调用 Rust。]

== 整条管道不能合并怎么办？

`table_query` 逐段生成代码。比如先选列，再按站点汇总，后两步仍可合并：

#grid(
  columns: (1fr, 24pt, 2fr), align: center + horizon,
  stage([Julia 选列], [`select(site, Q)`], color: mint), arrow,
  stage([合并为一段执行], [`group_by(site) |> summarise(avg=mean(Q))`], color: blue),
)

#small[源码入口（相对 `julia/`）：`src/plan.jl` 解析管道，`src/table.jl` 分段，`src/summary.jl` 选择执行路径，`src/TableAlgebra.jl` 提供后端接口，可选包 TidyPolars 的 `native/src/lib.rs` 提供原生执行。]

#pagebreak()
= Julia 怎样汇总数据？

`run_julia` 有两条路径：*不分组，整张表返回一行；按站点分组，每个站点返回一行。*

== 无分组 `run_ungrouped`：直接读整列

不筛选，把首页的 `Q` 改为 `Int64`。均值和最大值各扫描一次，行数直接从表中读取。

#image("run_ungrouped.svg", width: 100%)

#small[整数快速路径要求输入列为 `StridedVector{Int64}`。若无法保证累加安全，`sum` 改用 `Int128` 并检查结果是否溢出；`mean` 则返回 `nothing`，由上层换用其他实现。]

== 分组 `run_grouped`：一次累加，得到三项汇总

整数列 `Q` 经 `Q > 15` 筛选后按站点分组。*求均值时，已经算出了总和与计数。*

#align(center)[`summarise(total=sum(Q), avg=mean(Q), rows=n())`]

#image("run_grouped.svg", width: 100%)

*怎样找到站点的总和？* 对单个稠密整数键，用 `站点编号 − 最小编号 + 1` 作下标。第 3 行又遇到站点 1，直接把 40 加到已有的 20 上，不必记录组内行号。

*如果还要求分位数呢？* 这时先分组，再共用组内行号。站点 1 对应第 1、3 行：

#grid(
  columns: (1.3fr, 1fr, 0.7fr), gutter: 5pt,
  node(color: mint)[`minimum(Q), maximum(Q)` \ 一次遍历得到 20、40],
  node(color: blue)[`quantile(Q, 0.9)` \ 单独计算得到 38],
  node[`n()` \ 组长为 2],
)

#small[稠密：最大键 − 最小键 + 1 ≤ 行数。源码（`src/`）：`summary.jl`、`dense_groups.jl`、`across.jl`。]
