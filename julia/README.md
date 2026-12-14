# TableAlgebra.jl

`@dplyr` 直接读写 DataFrames.jl 的表，不使用 CSV 或子进程。本包只用 Julia 执行；另外加载 [TidyPolars.jl](../TidyPolars/README.md) 后，符合条件的分组汇总交给 Rust 与 Polars，用户函数始终由 Julia 执行。

```julia
using DataFrames, TableAlgebra

obs = DataFrame(site=["A", "B", "A"], Q=[20., 12., 30.])
@dplyr obs |>
    filter(Q > 15) |>
    group_by(site) |>
    summarise(Q_mean = mean(Q, na_rm = true), count = n())
```

单步操作直接把表作为第一个参数，如 `@dplyr summarise(obs, avg=mean(Q); by=site)`。多步查询用 `|>` 或 `@dplyr obs begin … end`。

**纯 Julia 执行。** 三种写法都可在 `@dplyr` 后加 `julia_only=true`，只对当前查询生效。省略或写 `julia_only=false` 保留默认路径。该选项在宏展开时读取，只接受字面量 `true` 或 `false`。

```julia
@dplyr julia_only=true obs |> group_by(site) |> summarise(peak = maximum(Q)) |> arrange(site)
```

纯 Julia 路径不调用 Rust。无分组的 `Int64` 列汇总与默认路径共用整列计算程序。按单个稠密 `Int64` 键分组时，同一 `Int64` 列的 `sum`、`mean` 和 `n()` 共用一次分组累加。单独求 `minimum` 或 `maximum` 时也可同时返回 `n()`。Julia 用键值与最小键的差作下标，仅当键值跨度（最大值 − 最小值 + 1）不超过输入行数时才分配分组数组。不同列或无法共用累加结果的汇总可共用分组行号。两种路径都支持汇总前后筛选和排序。按定宽短字符串分组的 `across` 也可复用 Julia 键编码。其他情况（如稀疏整数键或可缺失数值列）仍可用 DataFrames.jl 逐步执行。浮点归约顺序可能不同。

不加载 TidyPolars 时不会打开任何动态库，所有查询走 Julia 路径。TidyPolars 见[其说明](../TidyPolars/README.md)。

**混合汇总。** 同时求极值、分位数和行数时，Julia 复用同一份分组。下例中 `minimum` 和 `maximum` 一起扫描组内流量，`quantile` 单独取值，`n()` 直接读取组长。

```julia
using Statistics: quantile
@dplyr obs |> group_by(site) |>
    summarise(low=minimum(Q), high=maximum(Q), p90=quantile(Q, 0.9), rows=n())
```

在这条通用路径上，同一普通 `Int64` 或 `Float64` 列的相邻极值、相邻 `sum` 和 `mean` 可分别合并计算。遇到自定义函数后，后续汇总保持独立，以免回调改变输入列。

`mutate` 可直接调用自己编写的 Julia 函数，无需注册。`f(Q)` 传入整列（分组后传入组内列），`f.(Q)` 逐元素调用，两种写法都可传入多个列名。标量结果在组内重复，向量结果须与组内行数相同。赋值按书写顺序执行，返回新表，不修改输入。

```julia
center(x) = x .- sum(x) / length(x)
square(x) = x^2
@dplyr obs begin
    group_by(site)
    mutate(anomaly = center(Q), energy = square.(anomaly))
end
```

`filter` 可组合多个条件；条件为 `missing` 时不保留该行。表达式中的裸名称表示输入列，`!!value` 引用调用方的变量。常用运算符自动按元素计算；其他 Julia 函数用 `f(x)` 接收整列、`f.(x)` 逐元素调用。

`summarise`（亦可写作 `summarize`）对 `Int64` 列求 `sum` 时始终按整数累加，结果为 `Int64`，仅当最终有效和超出 `Int64` 范围时抛出 `OverflowError`。默认保留 `missing`；`na_rm=true` 忽略 `missing` 和 `NaN`，没有有效值时和为零。浮点列的 `sum` 以及 `mean`、`minimum`、`maximum` 返回 `Float64`。其他 Julia 表达式每组计算一个值。

若 `mutate` 与随后的 `summarise` 使用相同的普通字符串分组键，且用户函数没有读取、改写这些键，汇总可复用已有分组。各键定长且合计不超过 7 字节时，用单个整数无损表示键组合；变长、较长或含 `missing` 的键仍按原值分组。这条路径上，单列数值函数若能推断出固定的数值结果类型，可直接写入结果列；不预先试调用用户函数，也不缓存查询结果。

### 选列、批量变换与计数

```julia
g = @dplyr group_by(obs, site)             # GroupedDataFrame，可用于下一次查询
@dplyr g begin
    rename(flow = Q)
    select(flow)                          # 自动保留分组键 site
    summarise(across(where(is_numeric), mean; na_rm=true, names="{col}_mean"))
end
@dplyr count(obs, site; wt=Q, sort=true, name="total")
```

- `select`、`across` 和宽长转换共用选列规则，支持列名、`x:y`、`c(x, y)`、`everything()`、`where(...)`、`starts_with`、`ends_with`、`contains` 和 `matches`。`select(new=old)` 选列时改名；`rename` 与 `rename_with` 不改列序。非空表若不保留任何列，`select` 报错：DataFrames 无法表示有行无列的表。
- `group_by(a, b)` 建立或替换分组，`add=true` 追加，`ungroup()` 解除。`across` 用于 `mutate`、`transmute` 或 `summarise`；每次对每个所选列调用一个函数，自动选择时排除分组键。`transmute` 只保留分组键和新计算的列。
- `tally()` 按现有分组计数，汇总后去掉最后一层分组。`count()` 保留原有分组，`count(a, b)` 临时增加计数键，再恢复输入的分组；计算键（如 `count(odd = isodd.(x))`）在未分组的输入上求值。`wt` 指定权重列，求和时跳过 `missing` 和 `NaN`；`sort=true` 按结果降序。默认输出列名为 `n`，与分组键冲突则依次用 `nn`、`nnn`。`drop=false`（R 的 `.drop = FALSE`）保留分类列的未观测水平；也可从前面的 `group_by(...; drop=false)` 继承。

### 取极值行与去重

```julia
@dplyr obs |> group_by(site) |> slice_max(Q; n=1, with_ties=false)
@dplyr obs |> arrange(site, desc(Q)) |> distinct(site; keep_all=true)
@dplyr obs |> group_by(site) |> summarise(n_flow=n_distinct(Q; na_rm=true))
```

`slice_min/max` 默认保留边界并列，可用 `na_rm=true` 排除缺测。`arrange` 对整表排序，即使输入已分组。`distinct` 保留每个组合首次出现的行；`n_distinct` 只返回组合数。两者均将正负零视为相等，区分 `missing` 和 `NaN`。切片和含 `n_distinct` 的汇总也将分组键中的正负零视为同组；返回的 `GroupedDataFrame` 自身仍按 DataFrames 规则区分正负零。

### 与 TidierData.jl 对照

TableAlgebra.jl 以 R dplyr 为语义基准，保留 Julia 的 `@dplyr` 语法。[TidierData.jl v0.17.2](https://github.com/TidierOrg/TidierData.jl/tree/v0.17.2) 用于功能与性能对照；它导出的 44 个表动词名（含 `summarise` / `summarize`）均可在 `@dplyr` 内调用，但不以兼容其宏语法或重导出为目标。

**已实现的表动词**（与 R dplyr 的差异见[功能测试覆盖表](../tests/testthat/COVERAGE.md)）

| 功能 | `@dplyr` 动词 |
|---|---|
| 行列操作 | `select`、`rename`、`rename_with`、`relocate`、`pull`、`filter`、`arrange`、`distinct`、`head`、`slice`、`slice_head`、`slice_tail`、`slice_min`、`slice_max`、`slice_sample` |
| 变换和分组 | `mutate`、`transmute`、`group_by`、`ungroup`、`summarise`、`summarize`、`count`、`tally` |
| 连接和追加 | `left_join`、`right_join`、`inner_join`、`full_join`、`semi_join`、`anti_join`、`bind_rows`、`bind_cols` |
| 结构和缺测 | `pivot_longer`、`pivot_wider`、`nest`、`unnest_longer`、`unnest_wider`、`separate`、`separate_rows`、`unite`、`drop_missing`、`fill_missing` |
| 查看和清理 | `summary`、`glimpse`、`clean_names` |

```julia
sites = DataFrame(site=["A", "B"], basin=["north", "south"])
@dplyr obs |>
    left_join(sites; by=site) |>
    group_by(basin) |>
    transmute(row=row_number(), flow=Q, previous=lag(Q))
```

**单次分组。** `by=site` 对应 R dplyr 的 `.by = site`，也可用 `by=c(site, year)` 或选列助手。`mutate`、`transmute`、`filter`、`summarise`（含 `summarize`）只在当前动词内分组：变换与筛选保留输入行序，汇总按组首次出现的顺序返回。结果均不带分组；不能在已分组的输入上再指定分组键。在这些动词中，`by=` 是选项，不创建名为 `by` 的输出列。

```julia
@dplyr summarise(obs, avg=mean(Q); by=site)
```

**待对齐 R dplyr**

| 能力 | 当前状态 |
|---|---|
| `across` 多函数 | 每次只接受一个函数；可在同一动词内写多个 `across`，分别指定输出名。 |
| 连接重名列 | 同名非键列按 DataFrames 规则加后缀，不采用 R dplyr 的默认 `.x` / `.y` 后缀。 |

**与 TidierData 的接口差异。** 不复刻逐动词宏、重导出、自动向量化或 `TidierData_set`；普通 Julia 函数用 `f.(x)` 逐元素调用，`f(x)` 接收整列。TidierData 的 `_by` 是其临时分组写法，本项目只在 `nest` 中接受这一拼法。

**性能实测。** [五种执行方式的基准与复现命令](../paper/README.md#文件与统计口径)分别列出 10 万行上的 11 项单动词和 5 条组合查询。首次执行计入解析、宏展开和编译，不含包加载和输入准备；稳定执行单列。参见[首次与稳定执行为什么快](../docs/PERFORMANCE.md)。

**列复制。** `mutate` 返回的普通向量列与输入相互独立。对无元数据、至少 4,096 行的普通表，连续的内置算术变换可暂时共用未改动的列，最后一步再复制。单次算术赋值覆盖已有列时，若表宽不超过 16 列且未启用 DataFrames 的并行复制，还可省去旧列的复制。分组表、视图和自定义函数沿用原路径。

**内存边界。** Rust 汇总只读取表达式引用的列。连续 `Vector{Int64}`、`Vector{Float64}` 原地借用；非连续视图和可缺测数值列才整理成连续缓冲，可缺测列另用每行 1 位的有效性掩码。字符串分组键以整数编码传入 Rust，不逐行复制字符串内容。结果列由 Julia 持有，组装 `DataFrame` 时不再次复制。执行期间不可并发修改输入；筛选和分组自身仍需要工作内存。

**多列分组。** 直接按多列汇总时，Rust 可将整数键和字符串编码分别减去各列最小值，按实际所需位数拼成一个整数，保留原有的分组顺序。总宽度超过 63 位、编码后仍有缺失值，或汇总前需要先筛选时，沿用常规分组方式。

**连续执行。** 在支持的 `summarise → filter → arrange` 片段中，Rust 可以一次完成分组汇总、筛选和排序，只返回最终结果。`!!变量名` 在每次执行时读取当前标量，无须声明 `const`。

```julia
level = 990
@dplyr obs |> group_by(site) |> summarise(peak = maximum(Q)) |>
    filter(peak >= !!level) |> arrange(desc(peak), site)
```

数值阈值支持 `Int64` 范围内的定宽整数和 `Float16/32/64`，前提是原生比较不损失精度。对 `String`、`Date`、`DateTime` 和 `Bool` 分组键，可用同类型标量比较，例如 `filter(site == !!station)`。Julia 按键的顺序编码，Rust 比较编码，结果保留原列类型。即使阈值不在键中也能正确筛选；缺失键不通过任何比较，包括 `!=`。

向量、任意 `!!表达式`、不支持的类型和需要保留原表视图的筛选沿用 Julia 路径。用户函数仍由 Julia 调用，前后符合条件的步骤可分别交给 Rust。Julia 加载新版动态库时调用一次 `dplyr_abi_version()`，确认 ABI 版本为 3 后，直接向 `dplyr_run` 传递 16 字节指令。不兼容的库在加载时即报错。

同一张表反复按**字符串列**分组时，可提前编码一次：

```julia
obs[!, :site] = group_key(obs[!, :site])
```

编码后的列仍可按字符串读取，保留 `missing` 和原有分组顺序；它是只读快照，原字符串列发生变化后应重新编码。查询直接借用每行一个 `Int64` 的编码，不再扫描字符串。单次查询直接用普通字符串即可。若首个 `Float64` 大于正数的筛选淘汰大部分行，只为候选行编码；普通字符串键均不超过 7 字节时，用字节与长度生成保序整数，避免逐行查字典。候选键过长或列可含 `missing` 时仍用字典编码。

对大型乱序 `Vector{String}`，Julia 组装逐行的指针和字节数；Rust 在一次同步调用中建字典、排序不同键，写回保序编号和代表行号。两边均不复制输入字符串的内容，但描述符、编号和字典仍占工作内存。禁用动态库时使用 Julia 编码。

安装或更新时，Julia 预编译查询规划、选列与改名、连接与追加、加权计数、分组变换和结果表构造等通用操作。同一环境的各个终端都可复用缓存，不需要自定义镜像或后台服务。每个新进程仍需加载 DataFrames。

分组列视图按列类型和运算预编译，不以基准查询为单位。`Int32`、`Int64`、`Float32`、`Float64` 均覆盖 `minimum`、`maximum`、`sum`、`prod`、`mean` 和 `length`。分组汇总的单列回调还覆盖 `var`、`std` 和 `median`。双列回调按这四种列类型的 16 种有序组合预编译通用调用接口。用户函数本身仍在首次调用时按实际列类型编译。

## 安装

Julia 1.10 及以上，在 Julia REPL 中运行：

```julia
using Pkg; Pkg.add(url="https://github.com/CUG-hydro/dplyr.rs.git", subdir="julia")
using TableAlgebra
```

不需要原生库。可选加速包 TidyPolars 单独安装：

```julia
using Pkg; Pkg.add(url="https://github.com/CUG-hydro/dplyr.rs.git", subdir="TidyPolars")
```

首次加载 TidyPolars 时，Julia 根据本机架构自动下载、校验并缓存配套的动态库，无需安装 Rust 或 R。两个包均未注册到 General；若运行示例，请另行执行 `Pkg.add("DataFrames")`。

| 系统 | 预编译库（ABI 3） |
|---|---|
| Windows | x86_64 |
| macOS | ARM64（Apple Silicon） |
| Linux（Ubuntu 22.04 或兼容的 glibc 系统） | x86_64、ARM64 |

也可从 [GitHub Releases](https://github.com/CUG-hydro/dplyr.rs/releases) 下载对应平台的完整包，解压后执行 `Pkg.develop(path="/解压目录/dplyr-jl")` 并保留该目录。

### 源码编译

安装 Rust 后，在仓库根目录运行：

```sh
julia TidyPolars/deps/compile.jl
julia --project=julia -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()'
julia --project=julia julia/examples/analysis.jl
```

`TidyPolars/deps/compile.jl` 用 Cargo 构建本平台的动态库，仅需构建一次；已有动态库时可用 `DPLYR_JL_LIBRARY` 指定绝对路径，跳过构建。运行脚本时不调用 Cargo。两个包的测试入口分别为 `julia --project=julia -e 'using Pkg; Pkg.test()'` 与 `julia --project=TidyPolars -e 'using Pkg; Pkg.develop(path="julia"); Pkg.test()'`；参见[性能对照](../bench/README.md)。

发布维护：`main` 和 PR 的 Linux CI 使用 Julia 最新稳定版运行完整测试。`julia-v*` 标签触发四个平台的编译、动态库入口检查和打包，仅在汇总阶段使用 Julia 标准库生成安装清单。发布完成后，将同一 Release 的 `Artifacts.toml` 更新到 `TidyPolars/Artifacts.toml` 并提交，后续通过 `Pkg` 安装的用户才会使用新库。新版动态库统一使用 `dplyr_` 前缀；若修改 ABI，须同步更新 Rust 返回的版本号、Julia 的 `ABI_VERSION` 和打包检查。
