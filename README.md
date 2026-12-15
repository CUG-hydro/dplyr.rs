# dplyr.rs

[![CI](https://github.com/CUG-hydro/dplyr.rs/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/CUG-hydro/dplyr.rs/actions/workflows/ci.yml)
[![Rust coverage](https://img.shields.io/codecov/c/github/CUG-hydro/dplyr.rs/main?flag=rust&label=Rust%20coverage)](https://app.codecov.io/gh/CUG-hydro/dplyr.rs?flags%5B0%5D=rust)
[![Julia coverage](https://img.shields.io/codecov/c/github/CUG-hydro/dplyr.rs/main?flag=julia&label=Julia%20coverage)](https://app.codecov.io/gh/CUG-hydro/dplyr.rs?flags%5B0%5D=julia)

在 Rust 中使用接近 R 的 dplyr / data.table 写法：裸列名、命名赋值和连续管道。
`R! { ... }` 在编译时展开为列式计算，底层使用 Polars，并补齐本库明确支持的 R 语义。

如果已有普通 `.R` 脚本，可用 [`dplyr-run`](crates/runner/README.md) 执行受支持的 dplyr 子集，无需安装 R。

## Julia：与 TidierData.jl 对照

`TableAlgebra.jl`（旧名 dplyr.jl）以 R dplyr 为语义基准，保留 Julia 的 `@dplyr` 语法。TidierData 用于功能与性能对照，不是接口兼容目标。

[安装 dplyr.jl](julia/README.md#安装)（Julia 1.10 及以上）：

```julia
using Pkg; Pkg.add(url="https://github.com/CUG-hydro/dplyr.rs.git", subdir="julia")
# 可选：原生加速包
using Pkg; Pkg.add(url="https://github.com/CUG-hydro/dplyr.rs.git", subdir="TidyPolars")
```

- **已实现**：TidierData v0.17.2 的 44 个表动词均可在 `@dplyr` 中调用，涵盖筛选、分组汇总、连接、宽长转换、嵌套和缺测处理。
- **查询写法**：单步把表放在第一个参数，如 `@dplyr summarise(df, avg=mean(Q); by=site)`；多步用 `|>` 串联。`by` 对应 R 的 `.by`，分组只在当前操作内生效。
- **执行方式**：主包只用 Julia 执行；加载 [TidyPolars.jl](TidyPolars/README.md) 后默认路径可调用 Rust。加上 `julia_only=true` 即可让当前查询全程在 Julia 执行，例如 `@dplyr julia_only=true df |> group_by(site) |> summarise(peak=maximum(Q))`。
- **待对齐 R dplyr**：单次 `across` 应用多个函数，以及连接的默认重名后缀。参见[逐项清单](julia/README.md#与-tidierdatajl-对照)。
- **性能**：论文基准比较 R dplyr、DataFramesMeta.jl、TidierData.jl、TidyPolars 及 TableAlgebra.jl 五种执行方式，覆盖 10 万行上的 11 项单动词与 5 项工作流。首次与稳定耗时分别报告，见[实测结果](paper/Figures/Figure2_TableAlgebra_speedup.svg)和[复现步骤](paper/README.md#文件与统计口径)。

[库存补货模拟](bench/README.md#蒙特卡洛模拟库存补货策略)展示了在分组查询中运行自定义 Julia 数值循环的收益。对 120 个模拟商品做同语义查询（单线程），dplyr.jl 首次用时 **0.37 秒**，向量化 R dplyr **1.74 秒**，TidierData.jl **2.06 秒**。稳定执行时，两种 Julia 实现均约 **0.10 秒**，R 为 **1.73 秒**。

![五种执行方式的首次与稳定耗时：11 项单动词和 5 项工作流](paper/Figures/Figure2_TableAlgebra_speedup.svg)

## 使用

```toml
[dependencies]
dplyr = { git = "https://github.com/CUG-hydro/dplyr.rs" }
```

```rust
use dplyr::{tibble, R};

let d = tibble!(site = ["A", "A", "B"], Q = [1.0, 5.0, 9.0])?;
let q_min = 2.0;

let result = R! {
    d |>
        filter(Q > @q_min) |>
        mutate(Q2 = Q * 2, Q3 = Q2 + 1) |>
        group_by(site) |>
        summarise(Q_max = max(Q, na_rm = true), Q_mean = mean(Q3)) |>
        collect()
}?;
```

`Q`、`site` 等普通名称表示列；`@q_min` 表示外部 Rust 值，复杂外部表达式写
`@(config.q_min)`。默认统计保留缺测，需要忽略时写 `na_rm = true`。
`collect()` 放在管道最后；省略它时返回可继续组合的 `Frame`。
`tibble!` 按名称建表，仅长度为 1 的列会自动重复，如 `tibble!(site = ["A"], Q = [1.0, 5.0])`。
管道统一采用 R 常用的行尾 `|>` 排版，后续操作缩进一级；换行和缩进不改变计算含义。

## CSV 与 Arrow IPC 读写

`auto_read` / `auto_write` 按后缀选择格式（不区分大小写）：`.csv` 使用带表头的 CSV；`.arrow`、`.ipc`、`.feather` 使用 Arrow IPC 文件格式（Feather V2）。无后缀或未知后缀报错。`auto_write` 接受 `Frame` 或 `DataFrame`，覆盖目标文件。`fread` / `fwrite` 是对应别名。

```rust
use dplyr::{auto_read, auto_write, R};

let d = auto_read("flow.csv")?;
auto_write(R! { d |> filter(Q > 0) }, "positive.arrow")?;
```

## data.table 风格与混用

```rust
use dplyr::{dt, R};

let result = R! {
    dt!(d, Q > 2, [Q_max = max(Q, na_rm = true)], by = site) |>
        mutate(Q_max2 = Q_max * 2) |>
        arrange(desc(Q_max)) |>
        collect()
}?;
```

`dt!` 对应 `i / j / by`，多个分组键写 `by = (site, year)`，排序分组写 `keyby`。
其结果直接接入 `R!`，无需转换表类型。批量赋值使用管道中的 `assign(...)`。

| 操作 | 宏内写法 |
|---|---|
| 筛选、选择 | `filter(Q > 2)`、`select(site, Q)` |
| 新增、替换列 | `mutate(Q2 = Q * 2, Q3 = Q2 + 1)` |
| 批量赋值读取旧列 | `assign(Q = Q + 1, Q2 = Q * 2)` |
| 重命名、删除列 | `rename(Q_obs = Q)`、`drop(P)` |
| 分组与汇总 | `group_by(site)`、`summarise(n = n(), peak = max(Q))` |
| 计数 | `count(site, wt = Q, sort = TRUE, name = "total")` |
| data.table 分组顺序 | `by(site)`、`keyby(site)` |
| 排序 | `arrange(site, desc(Q))` |
| 按列应用同一函数 | `summarise(across(where(is_numeric), ~mean(.x, na_rm = true)))` |
| 解除分组 | `ungroup()` |
| 位移、差分、累积 | `lag(Q)`、`lead(Q)`、`diff(Q)`、`cumsum(Q)` |
| 按间隔划分事件 | `mutate(group = gap_id(time, @max_gap))` |
| 各组首尾值 | `summarise(start = first(time), end = last(time))` |
| 复用自定义步骤 | `event_info()`；`x \|> f(a)` 等价于 `f(x, a)`，额外参数是 Rust 表达式 |

`join_left(&x, &y, "site")` 和 `join_right(&x, &y, "site")` 对两个 `DataFrame` 按同名键连接，分别保留左表或右表的全部行。

[洪水划分实例](examples/flood_divide.rs)还用到两个表函数：`slice_ranges!(x, ranges, ("time", "start", "end"))` 按闭区间取行，并附上区间表中除边界外的列；`semi_join` 按键筛选，不改变左表行序。

`count()` 统计总行数（已有分组时按组统计）；`count(site, year)` 临时增加分组键，结果仍保留输入的分组。
`wt` 对权重求和并忽略 NA/NaN；`sort = TRUE` 按计数降序，同值保持原顺序。
默认结果列名从 `n` 开始，遇到同名分组键就追加 `n`；显式同名时用计数替换该键。
`.drop = FALSE` 对普通分组键无影响；若分组键含 Polars `Categorical` 或 `Enum`，则明确报错，不会只返回已出现的分组。详见 [R 兼容说明](docs/R_COMPAT.md#count)。

显式接口仍可用，如 `Frame::select`、`mutate`、`summarise`、`pipe`，便于动态构造查询。
Rust 中可用 `frame.count(["site"])`，或用 `frame.count_with(["site"], options)` 传入 `CountOptions`。

可用 R 的 `<-` 接收会返回 `Result` 的管道结果，不必在宏后写 `?`：
`R! { out <- data |> filter(Q > 2) |> collect() }`。`out` 在当前作用域可用；失败时错误交给调用方，不会 panic。
一个 `R!` 块可以连续写多条管道，用分号分隔，中间也可穿插 Rust 语句。
以 `let` 开头时，变量留在块内，末尾值自动包成 `Ok`；`?` 和显式 `return` 仍作用于所在函数。

`R!` 和 `dt!` 可直接使用 `DataFrame` 或 `Frame`，原表可反复使用，不必写 `&`、`copy()` 或 `Frame::new()`。
`slice_ranges!` 和 `semi_join!` 同样可直接传表名。
[R 原生调用原型](examples/flood-r/)封装了同一套洪水划分逻辑，无需在 R 中写宏或调用命令行。
需要显式复制时，`copy(&data)` 共享列缓冲区，`deepcopy(&data)?` 则复制缓冲区。

## 语义与边界

- `mutate` 按书写顺序求值；`assign` 的所有右侧读取赋值前的列。
- `None` 和 `Some(f64::NAN)` 分别保留 NA 与 NaN；比较、逻辑和统计按已验证的 R 规则处理。
- 比较、`! & |` 与算术采用 R 的优先级；宏表达式中无后缀数字按 R 默认 numeric 处理。
- `group_by` 按键排序，`by` 保留分组首次出现顺序，`keyby` 按键排序并将缺测键置前。
- R 代码需要少量改写：`%>%` 改为宏内的 `|>`，`na.rm` 改为 `na_rm`，外部值加 `@`。
- 尚未覆盖通用多表连接、完整 tidyselect / .SD、日期与 S3 属性、完整整数溢出及引用副作用。
  同一次 summarise 依赖前一结果时，拆成 summarise → mutate。
- `NA/NULL` 不作通用表达式常量（`count` 的 `wt` 和 `name` 参数可写 `NULL`）；缺测输入使用 `None`。`&&/||`、比较链和未支持的函数会明确报错。

完整操作对照和限制见 [R_COMPAT.md](docs/R_COMPAT.md)。

## 验证

```sh
cargo run --example pipeline
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace --all-targets
```

[dplyr 功能测试覆盖表](tests/testthat/COVERAGE.md)逐项列出 Rust、Julia 已测行为及缺口。按上游索引整理的 94 项本地功能中，45 项至少有一端做过直接测试，尚无一项核实了全部上游场景。

测试包括 40 个真实 R 对照案例，并覆盖接口边界、宏前端和解析器。
对照检查单元格、NA/NaN/Inf、行列顺序和分组元数据；允许数值存储宽度不同，有限浮点数
使用容差比较。参考输出已保存，正常测试不需要安装 R。Windows、macOS 和 Linux 运行同一套 CI。

需要重新生成 R 参考输出时，安装 dplyr、data.table 后运行：

```sh
Rscript tests/fixtures/r_semantics/generate_oracle.R
cargo test --test r_semantics
```

## 来源

通用列式适配层及宏抽取自
[HydroFloods.R 的 Rust 实现](https://github.com/jl-pkgs/HydroFloods.R/tree/932df57035df6070a84c3ad67e6efefe6c9270dd/rust)。
本仓库独立维护数据操作接口；洪水划分算法仍由 HydroFloods.R 维护。沿用 MIT 许可证。
