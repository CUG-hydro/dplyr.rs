# 只运行一次的查询，如何分摊编译成本？——面向交互式数据分析的跨查询代码复用方法

[论文 PDF](Paper.pdf) · [正文](Paper.typ) · [技术附录](appendix.typ) · [Julia 接口](../julia/README.md) · [Rust 接口](../README.md#使用)

## 先试一条查询

[安装 TableAlgebra.jl](../julia/README.md#安装) 后，下面的 Julia 代码可以直接运行。每个测站的流量列分别传给自定义函数 `amplitude`，A 站的极差为 985，B 站为 10。

```julia
using DataFrames, TableAlgebra

obs = DataFrame(site=["A", "A", "B", "B"], flow=[5, 990, 80, 90])
amplitude(x) = maximum(x) - minimum(x)

@dplyr obs |>
    group_by(site) |>
    summarise(peak = maximum(flow), span = amplitude(flow)) |>
    arrange(site)
```

### Rust：独立运行站年查询

将以下依赖加入 `Cargo.toml` 的 `[dependencies]`。

```toml
dplyr = { git = "https://github.com/CUG-hydro/dplyr.rs" }
```

将以下代码保存为 `src/main.rs`，执行 `cargo run`。结果应只有 A 站一行，最高流量 990，最低流量 5。

```rust
use dplyr::{R, tibble};

fn main() -> dplyr::PolarsResult<()> {
    let data = tibble!(
        site = ["A", "A", "B"],
        year = [2016, 2016, 2016],
        flow = [5, 990, 80]
    )?;
    let level = 990;
    let out = R! {
        data |>
            group_by(site, year) |>
            summarise(peak = max(flow), low = min(flow)) |>
            filter(peak >= @level) |>
            arrange(site, year) |>
            collect()
    }?;
    println!("{out}");
    Ok(())
}
```

## 运行随文示例

以下命令均从仓库根目录运行。按 [基准环境说明](../bench/README.md#从干净环境复现-verbssvg) 构建原生库并安装 `bench` 的 Julia 依赖。运行 Julia 示例不需要 R；独立的 Rust 示例不需要 Julia 或 R。

```sh
julia --project=bench -L paper/code/stations.jl -e 'display(result)'
```

[七条观测](code/stations.jl)中，站点 A 的达标比例为 0.5，B 为 0，C 没有有效观测，返回 `missing`。把阈值改为 101，检查 A 的结果是否变成 0：

```sh
julia --project=bench -L paper/code/stations.jl -e 'display(report(obs, 101.0))'
```

[独立 Rust 示例](code/station_peaks.rs)接受带 `site,year,flow` 表头的整数 CSV，输出峰值不低于 990 的站年组合。示例还会核对直接使用 Polars 的结果，计时记录写到标准输出。

```sh
out=$(mktemp -d)
printf 'site,year,flow\n1,2020,990\n1,2020,50\n2,2020,80\n' > "$out/input.csv"
cargo run --profile julia --example station_peaks -- "$out/input.csv" "$out/peaks.csv" > "$out/times.csv"
```

`peaks.csv` 应仅含站点 1 的一行，峰值 990、最低值 50。`julia` 是本仓库的 Cargo 优化配置名，不代表该程序调用 Julia。

### 库存补货模拟

第 5 节使用 [f8e4899 的独立基准](https://github.com/CUG-hydro/dplyr.rs/blob/f8e4899/bench/README.md#蒙特卡洛模拟库存补货策略)，不并入 16 项汇总。模拟函数见 [Julia](../bench/inventory.jl) 和 [R](../bench/inventory.R)。在仓库根目录运行：

```sh
python3 bench/workflows.py --case inventory --verify-only
python3 bench/workflows.py --case inventory --reps 5
```

第一条命令核对 120 种商品的策略与行序；第二条重新核对并测量首次执行（5 个进程）和稳定执行（同一进程 15 次），两者均取中位数。

## 文件与统计口径

| 目录 | 内容 |
|---|---|
| `code/` | Julia、Rust、R 示例，正确性核验与实验驱动。驱动在临时目录生成输入，不向源码目录写数据。 |
| [`Figure2_TableAlgebra_speedup.svg`](Figures/Figure2_TableAlgebra_speedup.svg) | 图 4（也是 README 主图），沿用[四方历史对照](../bench/README.md#表操作10-万行四种执行方式对照)的 16 项任务，加入 DataFramesMeta.jl 后独立复测五种方式。 |
| [`data/queries.csv`](data/queries.csv) | 11 项单动词与 5 项工作流的复测结果。`r`、`meta`、`tidier`、`dplyr`、`pure` 分别指 R dplyr、DataFramesMeta.jl、TidierData.jl、TidyPolars 和 TableAlgebra.jl 路径。`first`、`warm` 为毫秒，`rss_mib` 为 MiB。 |
| `results/` | 论文补充实验的进程级记录。`packed_keys.csv` 为每对进程的批次中位数（µs），`session.csv` 为每步耗时（ms），`rust.csv` 为进程内中位数（ns）。 |

原始计时日志保留当时的名称 `dplyr.jl`；图 4 图例显示为 `TidyPolars` 和 `TableAlgebra.jl`。五种方式均沿用[历史对照的复现步骤](../bench/README.md#复现)。纯 Julia 进程在加载包前禁用原生库，查询使用 `julia_only=true`。DataFramesMeta.jl 使用其宏及 DataFrames.jl 的分组、连接、拼接和排序接口。单动词取 3 个新进程、稳定 21 次的中位数，工作流分别为 5 个进程、41 次。

在原复现步骤的临时 `DPLYR_BENCH_PROJECT` 中加入 DataFramesMeta.jl 0.15.7 后，按下列命令复测。驱动逐项校验结果，再轮换五种方式的启动次序。`$out/data` 是原步骤准备的示例数据目录。

```bash
julia --startup-file=no --project="$DPLYR_BENCH_PROJECT" -e 'using Pkg; Pkg.add(PackageSpec(name="DataFramesMeta", version="0.15.7"))'
python3 bench/verbs.py --case all --rows 100000 --reps 3 --warm-reps 21 --dataframes-meta > "$out/figure4-verbs.log"
python3 bench/workflows.py --case examples --fixtures "$out/data" --reps 5 --dataframes-meta > "$out/figure4-workflows.log"
python3 bench/workflows.py --case huber --reps 5 --dataframes-meta >> "$out/figure4-workflows.log"
python3 paper/code/figure4.py "$out/figure4-verbs.log" "$out/figure4-workflows.log" > "$out/queries.csv"
cp "$out/queries.csv" paper/data/queries.csv
```

只重测部分实现时，给 `bench/verbs.py` 和 `bench/workflows.py` 加 `--engine`（如 `--engine dplyr --engine pure`；可选 `r`、`tidier`、`meta`、`dplyr`、`pure`），再用 `python3 paper/code/figure4.py --existing paper/data/queries.csv "$out/figure4-verbs.log" "$out/figure4-workflows.log" > "$out/queries.csv"` 合并未重测列。

在仓库根目录运行 `Rscript --vanilla bench/plot_verbs.R`（或加 `--paper`）从 `paper/data/queries.csv` 重绘图 4。上述命令在临时目录生成原始日志，并转换为 `paper/data/queries.csv`；正文和附录也读取同一份数据。图 2、图 6 等独立实验不随图 4 更新。

### 含独立 Rust 路径的扩展图

`Rscript --vanilla bench/plot_verbs.R --figures` 读取[已归档的 Rust 样本](results/queries_rs.csv)，输出 `paper/Figures/figures-queries.svg`，无需重新计时。复测沿用前述 16 项输入和采样次数，单线程逐项与 R dplyr 核对。Rust 可执行文件预先构建，构建时间不计入首次查询。

```bash
out=$(mktemp -d)
cargo build --profile julia --example paper_queries
target_dir=$(cargo metadata --no-deps --format-version=1 | python3 -c 'import json, sys; print(json.load(sys.stdin)["target_directory"])')
python3 -B paper/code/dplyr_rs.py --queries-only "$target_dir/julia/examples/paper_queries" "$out/rust"
cp "$out/rust/queries_rs.csv" paper/results/queries_rs.csv
Rscript --vanilla bench/plot_verbs.R --figures
```

主基准使用各项时间比的几何平均，不能将补充实验并入 16 项总体加速比。`references.bib` 是参考文献库。使用 Typst 0.15.1 编译，中文字体为宋体和苹方：

```sh
typst compile paper/Paper.typ paper/Paper.pdf
```

## 预编译与查询计时（图 2）

使用 `bench/` 项目（含 TableAlgebra.jl 与 TidyPolars.jl）和本地原生库。先安装依赖，再在空闲机器上依次运行：

```sh
out=$(mktemp -d)
export POLARS_MAX_THREADS=1 OPENBLAS_NUM_THREADS=1 VECLIB_MAXIMUM_THREADS=1 OMP_NUM_THREADS=1 JULIA_IMAGE_THREADS=1
julia --startup-file=no --project=bench --threads=1 paper/code/query_cost.jl --backends > "$out/query_backends.csv"
python3 -B paper/code/compile_cost.py > "$out/cache.csv"
python3 -B paper/code/compile_cost.py --stages > "$out/expansion_ab.csv"
julia --startup-file=no --project=bench --threads=1 paper/code/query_cost.jl > "$out/query_cost.csv"
# 单独跟踪第三条组合在单步运行后仍需编译的方法；追踪不参与计时。
POLARS_MAX_THREADS=1 julia --startup-file=no --project=bench --threads=1 paper/code/query_cost.jl peaks trace
```

- [图 2](Figures/figure-2.png) 使用 [query_backends.csv](results/query_backends.csv)，与早期缓存、宏展开及预热诊断分开。使用新增 `dense_groups.jl` 的同一份源码、同一张 10 万行整数表。6 个单步、3 条组合，每条各测 7 对独立进程，共 126 次。奇数轮先默认、偶数轮先纯 Julia，逐轮轮换查询顺序。`default` 允许调用 Rust，但不一定调用；`pure` 在进程启动前清空 `DPLYR_JL_LIBRARY` 并使用 `@dplyr julia_only=true`。计时后核对结果与动态库加载状态。首次从 `Meta.parse` 到 `Core.eval` 返回结果，含 `@timed` 的 `compile_time`；先在每个进程内算编译占比，三列分别取中位数。这里每个进程只计一条查询，不等同于连续提交 48 条。
- `cache.csv`：在临时副本中交替保留、清空 `src/precompile.jl`，各 4 次。计时 `Base.compilecache` 生成整个包缓存的墙钟时间（秒），依赖已缓存，不编译 Rust。
- `expansion_ab.csv`：两份包副本只相差 `src/precompile.jl`，共用同一 Rust 库。三条查询各轮换 4 对新进程，分别计时 `Meta.parse`、`macroexpand` 和展开后的 `Core.eval`。各阶段 `@timed` 的总耗时与即时编译均以毫秒计。[表 1](Figures/query-reuse.png) 在每个进程内以 `expand_ms - expand_jit` 计算宏展开的其余耗时，再分别对 `expand_jit` 和差值取中位数。不包括随后执行时构造 Rust 查询计划的时间。
- `query_cost.csv`（早期独立诊断，不再作为图 2 数据源）：10 万行，100 组，各条件独立启动 7 个进程。`first` 从解析查询到结果返回；`primed` 先在原表上分别运行组成管道的单个操作，再首次提交管道；`expand` 仅计 `Meta.parse` 与 `macroexpand`。后两项是独立诊断，不加到首次时间中。`jit_ms` 为 Julia `@timed` 报告的编译时间，包含在 `elapsed_ms` 中。每次计时后核对结果。

## Julia 三包对照（第 4.3–4.5 节）

在临时环境中安装相同版本的 DataFrames 和三个分析包，不修改 `bench/Manifest.toml`。使用本地原生库，先缓存依赖。以下命令从仓库根目录执行：

```sh
out=$(mktemp -d)
julia --startup-file=no --project="$out" -e '
    using Pkg
    Pkg.develop(path=abspath("julia"))
    Pkg.develop(path=abspath("TidyPolars"))
    Pkg.add([PackageSpec(name="DataFrames", version="1.8.3"),
             PackageSpec(name="TidierData", version="0.17.2"),
             PackageSpec(name="DataFramesMeta", version="0.15.7")])
    Pkg.precompile()'
for mode in cache load query; do
    python3 -B paper/code/startup.py "$out" "$mode" > "$out/package_$mode.csv" || exit 1
done
python3 -B paper/code/startup.py "$out" scale > "$out/scaling.csv"
```

- `cache`：只重建目标包缓存，3 轮，每轮轮换包的顺序。单位为秒。
- `load`：7 轮，每个包各用两个新进程，分别直接加载和先加载 DataFrames 再计时；两种情形均另测同一进程再次执行 `using`。单位为毫秒。
- `query`：沿用图 2 的三条管道，各包、各查询独立启动 5 个进程。首次从解析到结果返回，稳定执行取已编译函数 21 次调用的中位数，再跨进程取中位数。逐项核对列名、数值和行序。单位为毫秒。此补充对照不并入 16 项主基准。

- `scale`：仅检验稳定执行。1 万、10 万、100 万行各按 `x` 升序、逆序和整行随机置换。排序固定 100 组，键间距 1 和 1,009，共 18 个场景。两条分组管道各取 10、100、1,000 组，共 54 个场景；筛选后求和明确按组号升序，求最大值后按极值升序。每轮用 `Xoshiro(314159 + 轮次)` 同步生成数据，三包各开一个进程，六轮覆盖全部运行次序。每个场景计时前后均核对结果，记录 11 次单次调用的中位数（ms），跨轮再取中位数；汇总表按场景等权取几何平均，不与首次基准合并。

## 跨查询编译复用（第 4.6–4.7 节）

[图 5、图 6 与配套表格](Figures/query-growth.png) 和第 7.2 节的三路径对照来自同一轮复测。TableAlgebra.jl 使用 `c91ae87` 加本地整数求和与纯 Julia 执行器改动，原生库 `libdplyr_jl.dylib` 的 SHA-256 为 `a8619757d7f9c2d238e7ed974e886f06a928386365383f6df05500b89baacef2`。其余实验各自注明版本与计时边界。

核对第 4.7 节的例子时，ID 1、3、9、10 分别对应 `q01_site`、`q01_zone`、`q03_site`、`q09_site`。第 1 轮中，它们分别是第 7、10、14、19 条提交的查询。按 `round` 和 `id` 配对，按 `position` 还原提交顺序。四包核对列名、数值与行序，不要求整数和浮点数的存储类型相同。

48 条查询逐一对照：[R dplyr](code/queries_48.R) · [TableAlgebra.jl](code/queries_48.jl) · [同一份 10 万行输入](data/groups.csv.gz)。24 个组合逐对列出，每对分别按测站 `site`、区域 `zone` 分组。注释中的 `id` 对应 `combinations.csv`，并非执行顺序。从仓库根目录运行，可查看 `q01_site`、`q01_zone` 等结果表：

```sh
R --vanilla -e 'source("paper/code/queries_48.R"); print(q01_site)'
julia --startup-file=no --project=bench -i paper/code/queries_48.jl
```

复测沿用上面的 Julia 环境 `$out`，另需 R dplyr 1.2.1（若装在非默认库，先设置 `R_LIBS`）。四包测试均由 Julia 在临时目录导出整数输入、参考结果和每轮顺序，R 在计时前读表；示例中的压缩文件是同一份输入的副本。最后一项在两份临时 `julia` 项目中运行，不合并两次实验的绝对时间。

```sh
python3 -Bu paper/code/startup.py "$out" stable > "$out/combinations_stable.csv"
python3 -Bu paper/code/startup.py "$out" combinations > "$out/combinations.csv"
python3 -Bu paper/code/startup.py "$out" specialization > "$out/specialization.csv"
python3 -Bu paper/code/compile_cost.py --combinations > "$out/combinations_ab.csv"
```

[查询生成与独立核验](code/combinations.jl)：10 万行整数表固定种子 `202612`。`id` 对应以下选择的笛卡尔积，第一项变化最快：是否筛选 `x > 0`、分组键、汇总函数、是否筛选组号大于 50 的组、按组号或按汇总值再按组号排序。每轮用 `randperm(Xoshiro(10300 + 轮次), 48)` 生成所有实现共用的顺序。两遍结束后，按原始数据逐组核对列名、数值与行序。时间单位 ms；先按进程、遍次和区间求和，再跨轮取中位数，区间耗时不以两个中位数相减。

[运行顺序](code/startup.py)：四个包的五种执行方式，加一个逐步执行对照，共六种配置。各轮、各配置、首遍与稳定阶段分别开新进程，串行运行。第 1 轮依次为默认路径、TidierData、逐步对照、R、DataFramesMeta、纯 Julia。六轮中，每种配置在每个位置出现一次，每对配置按给定顺序相邻一次。第 4.6–4.7 节只比较正常执行路径；逐步对照只用于第 7.2 节。

- `combinations.csv`：R 计时 `eval(parse(text = src))`，Julia 计时 `Core.eval(Main, Meta.parse(src))`。`jit_ms` 是 Julia `@timed` 报告的编译时间，包含在 `elapsed_ms` 中；R 该列留空，不表示零。重交不是已编译函数的稳定执行。
- `combinations_stable.csv`：另开进程，把每条查询写成函数，预热并核验后计时 11 次，计时后再次核验。取各查询 11 次的中位数，在每轮内按查询求和，再取 6 轮中位数。分层只按汇总前、后是否筛选划分，四组各含 12 条，全部报告。
- `specialization.csv`：[类型对照](code/specialization.jl)从宏展开结果中提取完整计划，在计时前以 `Steps{Tag}` 包装同一指令向量。`Tag` 只影响类型，不改变算法，取固定值、指令数或操作码元组。仅计 `run_bound_post` 至返回表的时间，三组均不预编译新增的包装类型。`type` 为各组内的类型编号。按 `round`、`mode` 分进程，按 `position` 检查首遍：174 次初见类型均测到编译，690 次沿用类型中有 3 次仍测到编译（第 1 轮 `shared`、`length` 的第 4 条和第 5 轮 `shared` 的第 2 条）。第二遍均未测到编译。此实验测量额外特化的代价，不复刻其他包，也不测利用静态类型重写算法可能获得的收益。
- `combinations_ab.csv`：按相同顺序提交查询文本，6 对新进程交替开关 `src/precompile.jl`，比较首遍和后 24 条的累计编译。保留 Julia 默认缓存及同一 Rust 库。

### 同一包的三条执行路径（第 7.2 节）

以下各行都取自上述 [首遍与重交](results/combinations.csv) 和 [稳定执行](results/combinations_stable.csv)，按 `package` 分组。无需另跑实验。历史文件 `backend_first.csv`、`backend_stable.csv` 不参与此次统计。

| 执行路径 | 首遍 | 其中即时编译 | 原文重交 | 稳定执行 |
|---|---:|---:|---:|---:|
| 纯 Julia 逐步执行（`plain`） | 1651.81 | 1541.23 | 87.13 | 36.09 |
| 纯 Julia 统一指令（`pure`） | 83.13 | 4.20 | 79.52 | 9.79 |
| 默认 Julia–Rust（`dplyr`） | 93.73 | 3.45 | 87.78 | 15.56 |

`pure` 和 `plain` 均在加载包前禁用原生库，核查已加载的动态库并使用相同的 `@dplyr julia_only=true` 查询。`plain` 仅在临时源码副本中将 `table_query` 的默认值从 `post=true` 改为 `post=native`，使纯 Julia 逐步执行。脚本复制基准环境的依赖清单，只替换本地包的绝对路径；不改预编译声明，不预编译查询。

六轮中，`pure` 首遍与稳定累计耗时均低于默认路径。汇总前不筛行的 24 条查询，稳定累计为 2.40 对 7.88 ms；先筛行的另 24 条为 7.39 对 7.64 ms。三路径对照同时改变了调度和分组算法；隔离类型划分的影响应看 `specialization.csv`。

## 复核与复测

使用 Python 3 标准库、Julia 和 R dplyr。检查 R 库路径、`bench/Manifest.toml` 及当前原生库，然后在空闲机器上串行运行。复测输出另存，保留论文数据。

```sh
out=$(mktemp -d)
julia --startup-file=no --project=bench --threads=1 paper/code/check_results.jl
python3 -B paper/code/session.py > "$out/session.csv"
cargo build --profile julia --example station_peaks
target_dir=$(cargo metadata --no-deps --format-version 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')
python3 -B paper/code/rust.py "$target_dir/julia/examples/station_peaks" > "$out/rust.csv"
```

- `check_results.jl` 先核验七条观测的达标比例，再用 5 和 990 两个值检验函数绑定：内置 `maximum` 返回 990，同名局部极差函数返回 985。随后使用固定种子 7081 生成数据，调用 `check_results.R`。100 个输入分别验证达标率、分组汇总、并列峰值与重复键左连接。对照按数值和缺失位置核查，不要求 Julia 与 R 的底层类型一致。
- `session.py` 固定种子 7361。运行四步查询时，每轮轮换四种条件的启动次序。无显式预编译的对照使用临时副本，不改动工作树。`rust.py` 复用同一数据生成器，测量第三步对应的独立 Rust 查询，不能与 Julia 首次执行直接比较。
- 多键实验使用同一套 Julia 依赖和两个独立的 Rust 动态库。按 `TidyPolars/deps/compile.jl` 的方法构建，控制其他条件不变；对照和实验的 `TidyPolars/native/src/lib.rs` 分别取自 `558ddb2` 和 `f6db250`。将绝对路径赋给 `OLD_LIB`、`NEW_LIB`，再运行：

```sh
julia --startup-file=no --project=bench --threads=1 paper/code/packed_keys.jl \
  "$OLD_LIB" "$NEW_LIB" > "$out/packed_keys.csv"
```

主基准采样和输出校验见 [bench/README.md](../bench/README.md#复现)。更新数据后须重新检查正文数字、图表和分页，不能仅替换 CSV。
