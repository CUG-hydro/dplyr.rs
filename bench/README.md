# TableAlgebra.jl 性能对照

[主基准](../paper/README.md#文件与统计口径)对照五种执行方式。本页保留[四方历史对照](#表操作10-万行四种执行方式对照)：R dplyr、TidierData.jl、TidyPolars 及 TableAlgebra.jl。TidyPolars 路径可调用 Rust，但并非每条查询都调用；TableAlgebra.jl 为纯 Julia，禁用动态库，每个宏都加 `julia_only=true`。两者共用查询定义。历史记录中的 `dplyr.jl` 是旧名。Apple M5 Max，单线程，普通包，无自定义系统镜像。各实现读取相同输入，先核对结果，再计时。其余历史实验保留各自的对照组。

## 真实数据工作流

- **纽约臭氧观测**：R 内置 `airquality`，153 行。筛选气温 ≥80 °F 且臭氧 >15 ppb 的观测，按月统计条数、臭氧均值和峰值。
- **纽约航班延误**：[nycflights13](https://github.com/tidyverse/nycflights13) 的 336,776 条记录。筛选起飞延误 >15 分钟的航班，按航空公司和出发机场统计条数、平均延误和累计延误。

脚本按固定提交下载航班数据，可传 `--fixtures <目录>` 复用原始 CSV：

```sh
python3 bench/workflows.py --flight-copies 1 3 9 --reps 7
python3 bench/workflows.py --case mutate --reps 7
```

规模对照将原始行完整重复至 336,776、1,010,328 和 3,030,984 行，保留约 21% 的筛选比例和 35 个输出组；重复数据不代表新增真实航班。`mutate` 工作流在三种实现中均调用自定义函数：`center` 对组内延误去均值，`square` 计算离差平方，最后汇总各组的平均平方离差。

三方的列名、组序和数值均一致。首次执行从解析查询代码到返回结果表，计入宏展开、首次 JIT 和结果排序，不计包加载与建表。TidierData 在计时内对齐 R 的组序；航班结果也解除剩余分组。首次与峰值 RSS 各取 7 个进程的中位数；稳定执行取同一进程 41 次单次查询的中位数。各格依次为首次执行（ms）／稳定执行（ms）／进程峰值（MiB）。

| 工作流 | R dplyr | TidierData.jl | TableAlgebra.jl |
|---|---:|---:|---:|
| 臭氧，5 组 | 5.52 / 0.92 / 89.5 | 2573.23 / 0.12 / 449.1 | 12.25 / 0.11 / 344.5 |
| 航班筛选分组，33.7 万行 | 8.81 / 2.98 / 136.1 | 2934.85 / 1.68 / 526.4 | 15.78 / 1.99 / 395.4 |
| 航班筛选分组，101 万行 | 26.57 / 7.97 / 176.1 | 2928.96 / 7.89 / 626.2 | 22.50 / 6.82 / 530.0 |
| 航班筛选分组，303 万行 | 46.63 / 20.15 / 400.1 | 3081.24 / 35.81 / 1004.1 | 41.24 / 21.96 / 868.8 |
| 航班分组 `mutate` 后汇总，33.7 万行 | 14.96 / 4.81 / 232.3 | 3438.85 / 3.67 / 527.3 | 59.83 / 2.44 / 403.5 |

另在固定代码快照上仅切换 `mutate` 的参数解析、逐行计算和行数处理路径，交替启动新进程，各取 5 次中位数：航班工作流首次执行为 76.11／77.17 ms（改动前／后）。该工作流走分组自定义函数与汇总路径，不能将上表整包复测的变化归因于这项改动。

<details>
<summary>开发记录：改用管道语法前的航班工作流剖析</summary>

航班本地 A/B（9 次中位数）：跳过淘汰行的字符串编码后，dplyr.jl 首次执行 **22.34 → 14.67 ms**、稳定执行 **9.29 → 3.38 ms**，结果不变。峰值 RSS **386.1 → 385.8 MiB**，基本不变。分阶段独立进程的峰值为：空 Julia **204 MiB**，加载包 **313 MiB**，读表后 **366 MiB**，执行查询后 **386 MiB**。这是各阶段全进程峰值，不是查询自身分配量。

303 万行中有 636,966 行通过筛选。单独剖析发现瓶颈是两个字符串键的字典编码；改用保序整数后，两列合计编码时间从 36.07 降至 8.86 ms。这是阶段计时，不能替代整条查询：后者首次从 107.5 降至 43.9 ms，稳定从 56.54 降至 26.34 ms，仍比当时的 R 慢 3.80 ms。进程峰值 RSS 从 848.2 增至 883.4 MiB，并未降低。

分组 `mutate` 后汇总仍复用已有分组，数值结果直接写入输出列；同一查询首次从 77.5 降至 66.7 ms，稳定从 1.85 降至 1.83 ms。另测无分组 `mutate` 的 Julia 堆分配：10 万行加 16 个未引用 `Float64` 列，稳定每次分配由 **1.54 MiB** 增至 **13.79 MiB**，主要来自输入列复制；此数字不是进程 RSS。

</details>

## 自定义数值计算：分组 Huber 回归

用 1,000 家模拟门店各 365 天的气温和冷饮销量（共 365,000 行，约 5% 为模拟异常日），估计每家店气温升高 1 °C 所对应的销量变化。Huber 回归降低异常日对斜率的影响；这里估计的是关联，不是因果效应。

```julia
@dplyr sales_data |> group_by(store) |>
    summarise(slope = huber_slope(temperature, sales))
```

三方从普通最小二乘开始，用相同的 Huber 阈值（7 个销量单位），迭代加权最小二乘，直到截距和斜率的变化均不超过 `1e-8`。R 用向量化权重和 `crossprod()`；两种 Julia 实现共用一个函数，在每轮循环内一次累计五个加权和。这里比较整条查询，不是单独的拟合函数。输入生成和读表均不计时。

Julia 函数接收 `AbstractVector{Float64}`，同时支持普通向量和列视图；实际调用仍按具体类型特化。累加器由 `0.0` 推断为 `Float64`，循环不创建残差、权重或加权项向量。`eachindex` 先检查索引兼容，再用 `@inbounds` 省掉循环内的重复检查。

```sh
python3 bench/workflows.py --case huber --reps 5
```

Apple M5 Max，单线程。三方的 1,000 个斜率和门店顺序一致（数值相对容差 `1e-13`）。首次为 5 个新进程的中位数，稳定为同进程 41 次的中位数。`@inferred` 确认普通向量和间接索引视图均返回 `Float64`；两者在小样例上预热后单次拟合均为 0 字节堆分配，不含分组和构表。

三方耗时见[组合查询表中的 `huber`](#组合查询文档案例与-huber-回归)。

**分组标量自定义函数 A/B（不入图）。** 相对 `cc32373`，预编译通用分组汇总执行器，不预编译用户函数或查询。单线程交替运行 7 对新进程，整条查询的首次耗时中位数：Huber **155.05 → 95.22 ms**，`mixed_label`（8,192 行，含缺失分组键的 `String × Int → Bool` 汇总）**707.45 → 646.27 ms**。首次包含解析、宏展开、JIT 和构表，不含包加载、输入准备和结果核对。

稳定执行另用每进程 13 批复测（每批分别调用 5 次和 512 次），折合每次 **8,076.18 → 8,074.14 µs**、**154.19 → 154.04 µs**；配对差异在 ±1.42% 内。短测（每进程 41 次）分别为 8,087.62 → 8,111.92 µs、164.75 → 170.38 µs，不据此声称稳定提速。缓存后包加载基本不变，未计一次性安装预编译。

## 蒙特卡洛模拟：库存补货策略

为 120 个商品选补货方案。每个商品对比 9 个补货点和 3 个订货量，所有候选方案共用该商品的 256 条模拟需求路径，每条 90 天。每天先接收三天前的订单，再用现货满足需求；缺货不积压。当现货加在途库存不超过补货点时，下单一批。选择**缺货量占需求量低于 2%、总成本最低**的方案；同成本时选较小的补货点，再选较小的订货量。

三方使用同一份 276 万行需求，每个实现约做 7,465 万次日状态更新。各方案从 120 件库存开始，按日以期末库存量、缺货量的 20 倍及每笔 35 的订货费用计成本。不同路径无依赖，但同一路径的库存与在途订单必须逐日更新。Julia 用标量记录在途订单，在热循环内不分配；R 在每一天对全部路径做向量化运算。

```julia
inventory_table(@dplyr demand_data |> group_by(sku) |>
    summarise(policy = inventory_policy(demand)))
```

```sh
python3 bench/workflows.py --case inventory --reps 5
```

三方先核对手算案例，再逐行核对补货点、订货量、缺货率和总成本。生成、加载需求数据不计时，路径重排、分组、模拟和结果构表均计入。默认生成 `demand.bin`；若提供 `--fixtures`，其中每个需求以一个无符号字节存储，依次按商品、路径、日期排列（日期变化最快）。

Apple M5 Max，单线程。首次与进程峰值 RSS 取 5 个新进程的中位数；稳定执行取同一进程 15 次的中位数。

| 实现 | 首次执行（ms） | 稳定执行（ms） | 进程峰值 RSS（MiB） |
|---|---:|---:|---:|
| R dplyr | 1735.641 | 1732.293 | 341.5 |
| TidierData.jl | 2061.665 | 96.128 | 557.1 |
| dplyr.jl | 371.787 | 99.301 | 491.9 |

dplyr.jl 首次比向量化 R 少用约 1.36 秒；稳定时两种 Julia 实现接近，耗时均约为 R 的 6%。两种 Julia 实现共用模拟函数，R 对照未使用 C++ 扩展。

## 组合查询：文档案例与 Huber 回归

以下五项查询独立于单动词基准，均未纳入包预编译。前四项直接使用 R dplyr 1.2.1 随包数据，不扩增行数；Huber 回归使用模拟门店数据。每项均先用同一份 CSV 核对四种执行方式的列名、缺失位置、数值和行序。

- **物种身高**：改编自 [dplyr 分组教程](https://dplyr.tidyverse.org/articles/grouping.html)。在 `starwars` 的 87 个角色中，按物种计数并计算平均身高；忽略缺失身高，但保留未知物种，只报告至少两人的组。
- **强飓风清单**：对 [`storms`](https://dplyr.tidyverse.org/reference/storms.html) 的 20,778 条观测，按年份和风暴名汇总最高风速与最低气压，筛选峰值至少 96 节的组，按年份、强度和名称排序。
- **年度最强风暴**：沿用 [dplyr 双表操作](https://dplyr.tidyverse.org/articles/two-table.html)的思路。按年计算风速峰值，再连接回全部观测，保留达到峰值的风暴。重复观测去重，并列风暴全部保留。聚合和连接均在计时内。
- **强风观测**：将 `storms` 的 `wind` 改名为 `wind_kt`，筛选风速至少 64 节的观测，仅保留年份、风暴名和风速。保留重复观测和输入行序，不分组。
- **Huber 回归**：对 365,000 条模拟门店日记录分组，逐店估计气温与销量的关联，详见[计算说明](#自定义数值计算分组-huber-回归)。

五项工作流的前四列均来自本轮复测。各格为首次 ms／稳定 ms／峰值 MiB。首次和峰值取 5 个新进程的中位数，稳定取同进程 41 次的中位数。末列保留前三项在大表优化前的工作树快照（基于 `794045e`，含当时未提交的优化），本轮未重测，不入图。

| 查询 | R dplyr | TidierData.jl | TidyPolars | TableAlgebra.jl | 该轮优化前 dplyr.jl |
|---|---:|---:|---:|---:|---:|
| `species`（9 行） | 6.935 / 1.572 / 191.0 | 2967.755 / 0.094 / 464.3 | 9.928 / 0.052 / 421.1 | 7.242 / 0.013 / 362.8 | 82.714 / 0.048 / 359.2 |
| `hurricanes`（140 行） | 9.365 / 3.765 / 193.4 | 3283.313 / 0.481 / 472.0 | 10.097 / 0.331 / 437.8 | 8.050 / 0.350 / 367.0 | 91.474 / 0.425 / 368.8 |
| `annual_peaks`（57 行） | 9.535 / 2.979 / 198.3 | 4539.029 / 0.370 / 493.3 | 7.061 / 0.154 / 437.8 | 5.993 / 0.096 / 366.6 | 162.966 / 0.281 / 371.3 |
| `strong_winds`（5,246 行） | 5.555 / 0.754 / 194.5 | 1963.723 / 0.120 / 419.0 | 2.328 / 0.040 / 424.8 | 2.444 / 0.041 / 365.3 | — |
| `huber`（模拟数据，1,000 行结果） | 69.323 / 50.813 / 290.1 | 2018.599 / 7.061 / 463.6 | 25.166 / 7.234 / 460.7 | 41.348 / 7.301 / 399.6 | — |

TidyPolars 路径首次有 3/5 项快于 R，TableAlgebra.jl 路径有 4/5 项；两者首次均有 5/5 项快于 TidierData。稳定执行时，TidyPolars 路径有 5/5 项快于 R、4/5 项快于 TidierData，TableAlgebra.jl 路径同样为 5/5 和 4/5 项。TableAlgebra.jl 路径让多个汇总列共用一份分组行号，筛选后再排序。物种统计和飓风统计的首次耗时分别为 7.242 和 8.050 ms，比 TidyPolars 路径分别快 2.686 和 2.047 ms。TidierData.jl、TidyPolars 和 TableAlgebra.jl 在 Huber 的稳定耗时分别为 7.061、7.234 和 7.301 ms，相差不超过 0.25 ms，不据此判定快慢。

**中间表复制。** 在无元数据、由普通数值或字符串向量组成的未分组表上，连续的静态 `rename` 和 `select` 之间若只有内置的列与常量比较，中间步骤可借用列，最后一步再复制结果。单独调用仍返回独立列。自定义选择器、重绑定的比较运算符和分组表沿用原路径。用 `python3 bench/workflows.py --case strong_winds --reps 5` 可单独复测。

**稳定执行与 `e3f4059` 的配对复测（不入图）。** 对紧邻 `group_by` 的直接标量函数调用，复用刚建立的分组。Huber 回归从 **8.116 降至 6.975 ms**，每次分配从 12.64 降至 6.41 MB。10 万行整数 `summarize` 在求和时同步检查精度，从 **20.56 降至 9.22 µs**。两项均为单线程、7 对新进程，每进程 13 批，每批分别执行 5 次和 500 次；先取各进程单次均摊耗时的中位数，再取进程间中位数。相同测法下 TidierData.jl 分别为 7.024 ms 和 11.36 µs。Huber 与 TidierData.jl 的差距不足 1%，不据此判定快慢。

**相对 `10ac84a` 的独立复测（不入图）。** 单线程交替运行 7 对新进程。年度峰值首次 **16.760 → 7.540 ms**，Huber 回归首次 **110.975 → 38.410 ms**；两项均为 7 对全部更快。另用 5 对进程各测 13 批（每批分别为 48 和 5 次），稳定耗时的配对变化中位数分别为 −8.6% 和 −1.3%。加载 DataFrames 和 Statistics 后，`using dplyr` 耗时 74.35 → 74.62 ms。

连接预筛、去重和排序共用按行号取列的入口；右侧整数键唯一且集中时，连接预筛复用直接寻址逻辑。分组汇总预编译 DataFrames 的多列标量调用接口，用户函数仍在首次调用时编译。

**历史对照：`c9a8265` 至 `10ac84a`（不入图）。** 物种统计与飓风统计各用一次 Rust 查询完成分组、汇总、筛选及排序。首次耗时分别为 **74.975 → 6.233 ms** 和 **69.820 → 8.067 ms**。仅合并 Rust 操作、尚未简化 Julia 参数解析和预编译通用检查入口时，分别为 51.574 和 49.460 ms。另用 5 对进程批量复测稳定耗时（每进程 13 批，每批分别为 160 和 40 次），折合每次 40.48 → 39.75 µs、400.86 → 403.41 µs。加载 DataFrames 与 Statistics 后，`using dplyr` 耗时 75.92 → 75.66 ms。

年度峰值需要连接原表，Huber 回归调用 Julia 自定义函数，两者均未走新增的汇总后处理路径。年度峰值首次 16.091 → 16.414 ms，稳定 0.182 → 0.180 ms。Huber 首批 5 对首次 94.430 → 109.726 ms，追加 7 对后方向反转；合计 12 对中位数 101.688 → 100.683 ms，未见一致提速。上述数据仅说明该轮结果的波动，不计入本次图表。

真实数据案例用 `python3 bench/workflows.py --case examples --reps 5` 复测，模拟回归将 `examples` 替换为 `huber`；只核对结果用 `--verify-only`。对照旧版时可给单项查询加 `--baseline-project <旧版 bench 环境>`，旧版也须先通过相同的结果校验。

## 航班大表回归

两条航班查询曾作为留出查询，后用于定位大表热点，下表保留上轮大表优化时的测量，不再作为独立验收。输入为同一份 336,776 行 `flights.csv`。`flight_delays` 排除缺失延误，按机场和航司汇总，筛选后排序；`flight_peaks` 将机场最大延误回连，按原始行序保留所有并列航班。三方逐行一致。各格为首次 ms／稳定 ms／峰值 MiB。

| 查询 | R dplyr | TidierData.jl | dplyr.jl | 该轮优化前 dplyr.jl |
|---|---:|---:|---:|---:|
| `flight_delays`（23 行） | 16.927 / 9.145 / 141.5 | 3266.724 / 9.633 / 548.2 | 109.252 / 8.089 / 443.4 | 400.762 / 17.929 / 463.4 |
| `flight_peaks`（3 行） | 37.984 / 15.569 / 147.8 | 3492.777 / 17.093 / 579.2 | 84.687 / 9.151 / 429.9 | 277.384 / 16.815 / 462.0 |

首次耗时分别下降 73% 和 69%，仍慢于 R。稳定耗时分别下降 55% 和 46%，均低于 R 和 TidierData.jl。主要改动是复用筛选器的编译结果、短字符串键直接编码，以及在右键唯一时先筛选再物化连接结果。

## 独立验收：PBC 随访

大表优化期间未用本案例调优。`survival::pbcseq` 有 1,945 次访视，`pbc` 有 418 位患者；排除入组日及胆固醇或血小板缺失的访视，再按患者关联基线表，分期、分性别汇总次数与平均胆固醇。三方均保留 837 次访视，得到相同的 8 组及行序。下表为该轮结果，计时口径与航班相同。

| 查询 | R dplyr | TidierData.jl | dplyr.jl | 该轮优化前 dplyr.jl |
|---|---:|---:|---:|---:|
| `pbc` | 8.123 / 1.890 / 91.5 | 4119.323 / 0.208 / 488.2 | 170.305 / 0.135 / 373.0 | 347.260 / 0.137 / 389.4 |

## 首次执行优化：修复后验收

该阶段以 `f862c36` 为基线，使用相同输入、锁定依赖和原生库。先逐行核对列名、缺失值、数值和行序，再单线程计时。各格为首次 ms／稳定 ms／峰值 MiB（5 个新进程及同进程 41 次的中位数，口径同上）。以下为历史计时，不入图。

| 查询 | R dplyr | TidierData.jl | dplyr.jl（修复后） | dplyr.jl（`f862c36`） |
|---|---:|---:|---:|---:|
| `annual_peaks`（57 行） | 8.690 / 2.379 / 93.7 | 3632.757 / 0.357 / 496.8 | 110.974 / 0.213 / 371.3 | 143.880 / 0.188 / 372.0 |
| `pbc`（8 行） | 7.905 / 1.878 / 91.6 | 4066.395 / 0.210 / 493.6 | 106.099 / 0.149 / 372.2 | 156.770 / 0.133 / 373.0 |

相对基线，年度峰值与 PBC 的首次耗时分别下降 22.9% 和 32.3%，但稳定耗时分别增加 13.3%（0.025 ms）和 12.0%（0.016 ms）。两项首次仍慢于 R，稳定耗时仍低于 R 和 TidierData.jl。

## PBC 随访：采用方案复测

复用上述 PBC 输入：1,945 次访视、418 位患者；保留 837 次访视，汇总为 8 行。先与 R 和 TidierData.jl 逐行核对，再在相同输入、锁定依赖和原生库下用 `bench/workflows.py --case pbc --baseline-project <基线项目目录>` 对测 `f862c36`。单线程；各格为首次 ms／稳定 ms／进程峰值 RSS MiB，首次与 RSS 取新进程中位数，稳定取同进程 41 次中位数。

| 查询 | R dplyr | TidierData.jl | dplyr.jl（采用方案） | dplyr.jl（`f862c36`） |
|---|---:|---:|---:|---:|
| `pbc`（8 行） | 7.942 / 1.975 / 91.6 | 4101.518 / 0.206 / 495.7 | 7.051 / 0.129 / 365.2 | 157.128 / 0.142 / 373.5 |

首次耗时下降 95.5%，稳定耗时下降 9.2%，进程峰值 RSS 减少 8.3 MiB。这是 Julia 查询路径改动与通用预编译的合计收益；对照共用同一原生库，不能据此估计 Rust 的单独贡献。PBC 已用于本轮调优，不再作为本轮的独立验收。

`annual_peaks` 另有一组与 `f862c36` 的对照（7 个新进程、同进程 41 次，57 行逐行对齐）：首次 146.659 → 15.929 ms，稳定 0.200 → 0.176 ms，峰值 RSS 372.7 → 369.6 MiB；首次仍慢于同组里的 R（8.721 ms）。该对照不入图。

## 表操作：10 万行四种执行方式对照

![R dplyr、DataFramesMeta.jl、TidierData.jl、TidyPolars 与 TableAlgebra.jl 的首次和稳定耗时（ms，对数轴）：虚线左侧为 11 项单动词，右侧为 5 项工作流。](../paper/Figures/Figure2_TableAlgebra_speedup.svg)

虚线左侧为 11 项单动词，右侧为[五项工作流](#组合查询文档案例与-huber-回归)。图中 16 项均按原输入和计时口径在本轮复测。输入规模不同，不宜横向比较不同任务的耗时。红框对 TidyPolars 与 TableAlgebra.jl 两条路径使用相同标准：首次耗时至少为 R dplyr 的 10 倍，或稳定耗时高于 R dplyr、TidierData.jl 与 DataFramesMeta.jl 三者中最快者。

[Full-size chart](../paper/Figures/Figure2_TableAlgebra_speedup.svg) · [Plot script](plot_verbs.R) (`Rscript bench/plot_verbs.R` from the repository root)

`python3 bench/verbs.py --case <动词> --rows 100000 --reps 3 --warm-reps 21`。Apple M5 Max，单线程，R 4.6.2 / dplyr 1.2.1，Julia 1.13.4 / DataFrames 1.8.3 / TidierData 0.17.2。各格依次为首次执行 ms／稳定执行 ms／新进程峰值 MiB。首次取 3 个新进程的中位数，包含解析、宏展开、首次 JIT 和结果构造，不含包加载和输入准备；稳定取同一进程 21 次单次查询的中位数。

| 查询 | R dplyr | TidierData.jl | TidyPolars | TableAlgebra.jl |
|---|---:|---:|---:|---:|
| `mutate`，逐行新增列 total = x + y | 2.816 / 0.380 / 199.9 | 964.403 / 0.182 / 404.4 | 7.364 / 0.212 / 436.5 | 2.071 / 0.289 / 375.9 |
| 分组 `across`，两列求和 | 9.411 / 2.252 / 208.7 | 1937.984 / 0.919 / 444.8 | 1.206 / 0.486 / 432.8 | 1.205 / 0.478 / 373.4 |
| `select` 三列 | 3.594 / 0.245 / 203.7 | 571.282 / 0.186 / 385.4 | 0.556 / 0.151 / 433.2 | 0.602 / 0.211 / 375.0 |
| `summarize`，对 x 列求和 | 3.037 / 0.227 / 201.5 | 888.637 / 0.013 / 396.4 | 0.556 / 0.010 / 431.0 | 0.666 / 0.010 / 373.1 |
| `rename` 两列 | 3.179 / 0.232 / 201.5 | 559.858 / 0.131 / 384.3 | 4.493 / 0.177 / 435.2 | 0.539 / 0.154 / 376.3 |
| `arrange`，按 x、y 升序排列 | 4.635 / 1.619 / 211.2 | 940.781 / 8.249 / 433.1 | 6.868 / 0.733 / 435.7 | 1.353 / 0.743 / 375.8 |
| `relocate`，将 w 移到首列 | 3.169 / 0.220 / 204.9 | 408.411 / 0.190 / 375.9 | 0.707 / 0.144 / 435.4 | 0.619 / 0.214 / 376.6 |
| 两键加权 `count` | 8.060 / 2.788 / 203.2 | 2773.635 / 1.230 / 469.4 | 1.042 / 0.392 / 432.1 | 1.042 / 0.412 / 373.7 |
| 独立 `group_by`，两键 | 4.327 / 1.520 / 201.5 | 996.052 / 1.027 / 428.0 | 1.731 / 0.932 / 434.0 | 1.615 / 0.857 / 376.0 |
| `left_join`，连接 37 行查找表 | 5.602 / 3.089 / 213.6 | 1312.440 / 2.178 / 437.3 | 2.132 / 1.848 / 439.6 | 2.052 / 1.424 / 378.5 |
| `bind_rows`，追加 1 000 行 | 0.990 / 0.564 / 204.0 | 132.677 / 0.531 / 366.2 | 4.505 / 0.114 / 435.2 | 0.554 / 0.146 / 375.8 |

十一项结果的列名、数值及行顺序均逐行一致；独立分组另核对分组键、组顺序及组内行号。为保证同序，TidierData 查询对 `across`、`count` 的结果和分组视图按键排序，连接结果按输入行号排序。按中位数计，TidyPolars 路径首次有 7/11 项快于 R，TableAlgebra.jl 路径有 11/11 项；两条路径首次均有 11/11 项快于 TidierData。稳定执行时，TidyPolars 路径分别有 11/11 和 9/11 项快于 R 和 TidierData；TableAlgebra.jl 路径分别有 11/11 和 7/11 项。`mutate` 与 `arrange` 的 TableAlgebra.jl 一列取 3 轮同口径复测（每轮 3 个新进程、21 次稳定执行）的中位数。`rename` 和 `relocate` 的两条路径共用同一实现，列复制耗时随进程波动，不据单轮结果判定二者快慢。

单步新增列的 `mutate` 仍复制所有输入列。分段诊断中，垃圾回收落在查询内时可增加约 3.4 ms；`bind_rows`、`rename` 和 `relocate` 已基本不触发方法 JIT。诊断不改变主图的计时边界。历史上另用 3 对新进程复测稳定执行，每进程取 21 次的中位数，dplyr.jl 为 0.192、0.175、0.154 ms，TidierData.jl 为 0.156、0.329、0.360 ms。两者快慢随轮次变化，不能据图中单次对照认定稳定领先。追加复测不入图。

整数权重的 `count` 按组号累加，再按各组首行取回分组键。普通整数键和定宽短字符串键的组合值域不大时，直接把键值编码为组号；稀疏值域、缺失键和分类列沿用 DataFrames 分组。`left_join` 对符合条件的同名单键连接，在右键唯一时按左表顺序查找匹配行；右键重复时回退到 DataFrames。`across` 对编码范围紧凑的定宽短字符串键直接分组汇总；`rename` 复制表后一次改名，不共享输入列。普通向量上的无分组逐行 `mutate` 直接广播计算；普通向量表的 `bind_rows` 按列名取并集，一次分配结果列，再按行段复制或补缺失。

上一轮仅优化简单算子时，另用未写入预编译的表达式核对改动（非当前执行器结果）：行号 `i=1:100000`，`high=sin(i)`、`low=cos(i)`，每 20 行循环分配站点。逐项校验输出，每个版本取 5 个新进程的首次执行中位数。将 `high` 每第 17 个值设为 `missing` 后，先减 `low` 再取绝对值，由 152.0 降至 92.8 ms；按 20 个站点调用自定义函数去均值并计算 `n()`，由 398.1 降至 224.6 ms；单列公式 `high * 1.8 + 32` 为 132.8／135.1 ms，未见改善。

## 汇总、排序与列移动：执行路径

无分组 `summarize` 在共享执行器按规约计划选路，单动词和组合查询使用相同规则。普通及定步长视图中的 `Int64` 列可直接求极值；求和与均值在累加时对整数绝对值按位取或，得到最大绝对值的上界；若上界过大，再检查实际极值。`Int64` 求和不转浮点数：有溢出风险时改用 `Int128` 累加，仅在最终有效和越界时抛错。均值另检查浮点精度。TidyPolars 与 TableAlgebra.jl 两条路径共用该整列归约，不能使用时，纯 Julia 路径改用通用 Julia 汇总。

`arrange` 在间接索引的行视图上只收集排序键，避免每次比较都回查父表；不复制整张输入表来排序。对值域紧凑的整数键作稳定计数排序。混排重复字符串时，先按字典序给不同标签编号，再使用同一排序路径；标签过多或键含缺失值时不强制编码。一般内置类型只在前序键并列的行中比较下一键，自定义类型保留原比较逻辑。`relocate` 只解析一次字面列名，再按输入表的列号排出目标顺序，一次复制所有列，不与输入共享列。宽表对照（16 行、512 列，移动每四列中的一列）中，稳定耗时由 114.7 降至 71.8 µs，单次分配由 211 降至 154 kB。窄而长的表主要耗时在列复制，不能按此比例外推。

下表为另外三条未预编译的查询（首次／稳定，ms）。设置同上；列名、数值和行序均与另两方一致。

| 查询 | R dplyr | TidierData.jl | dplyr.jl |
|---|---:|---:|---:|
| `summarize_multi`：三列分别求最小值、和、最大值 | 3.607 / 0.422 | 1065.885 / 0.044 | 4.195 / 0.044 |
| `arrange_mixed`：整数升序、整数降序、字符串升序 | 6.181 / 2.852 | 1162.605 / 16.785 | 15.595 / 2.459 |
| `relocate_after`：两列移至指定列之后 | 3.410 / 0.303 | 449.955 / 0.186 | 6.282 / 0.102 |

同机复测改动前版本（`734ab48`），这三条查询的首次中位数分别为 17.368、184.836、52.908 ms；三个基础案例分别为 66.551、180.667、44.424 ms。改动前，基础与带锚点 `relocate` 的稳定耗时分别为 0.144、0.134 ms；本次复测为 0.100、0.102 ms。复测命令如 `python3 bench/verbs.py --case arrange_mixed --rows 100000 --reps 3 --warm-reps 21`。

## 复杂查询：10 万行，首次与稳定执行

以下四条查询均未写入包的预编译工作负载。数据和计时边界同上；每格为首次／稳定中位数（ms）。`mutate_nested` 分两步计算 `(x - y) * (w + 1)`、`abs(score) + x * x`；`mutate_grouped` 先减去组内最小值，再按行加权并解除分组；`mutate_mixed` 换用整数分组键，分别求两列的组内极值，再混合浮点与整数运算；`bind_union` 追加 1 000 行，两侧各有独有列，须填补缺失并将一列从整数提升为浮点数。三方均逐行核对列名、行序、数值和缺失位置。

| 查询 | R dplyr | TidierData.jl | dplyr.jl |
|---|---:|---:|---:|
| `mutate_nested` | 3.618 / 1.038 | 1391.873 / 0.598 | 4.631 / 0.507 |
| `mutate_grouped` | 8.070 / 3.116 | 2313.468 / 3.066 | 28.602 / 5.408 |
| `mutate_mixed` | 7.644 / 2.801 | 2358.256 / 2.960 | 22.750 / 3.050 |
| `bind_union` | 1.262 / 0.700 | 295.615 / 0.625 | 3.936 / 0.205 |

新执行器将列引用、常量和运算表示为数据，同一执行器可组合已编译的算子，无须为每个新公式编译一遍。对固定数值类型和不会改变异常顺序的算术，可只按组求规约，再按原行序计算其余表达式。自定义函数和不满足条件的分组表达式保留原语义；首次遇到的新函数或参数类型仍可能触发 JIT。

另用纯 Julia 路径交替复测上述两个分组案例，各取 3 个新进程并核对全部结果。仅缓存通用的分组视图与变换准备入口后，`mutate_grouped` 首次由 41.923 降至 37.729 ms，`mutate_mixed` 由 34.003 降至 30.450 ms；稳定耗时分别为 4.929 → 5.340 ms、2.838 → 2.692 ms，未见一致改善。这组实验只比较缓存前后，不替代上表的跨实现对照。

复测：`python3 bench/verbs.py --case mutate_nested --reps 3 --warm-reps 21`，替换 `--case` 即可复现其余三项。

## 三方对照：数值键，筛选后分组求均值和计数

`filter(Q > 15) → group_by(site) → summarise(mean(Q), n())`，200 组，7 次中位数。

| 实现 | 新进程到结果（ms） | 首次查询（ms） | 稳定查询（ms） | 首次峰值 RSS（MiB） |
|---|---:|---:|---:|---:|
| R dplyr | 228.2 | 37.0 | 29.5 | 168.3 |
| TidierData.jl | 2889.3 | 2387.2 | 7.9 | 501.2 |
| dplyr.jl | 365.6 | 13.9 | 7.1 | 383.5 |

新进程到结果以 R 最快；数据已在内存中时，dplyr.jl 首次最快，稳定执行与 TidierData 接近。

同一百万行查询，交替测试预编译前后的两种语法（各 7 个新进程，稳定执行每进程 41 次）。显式预编译管道宏后，`|>` 的首次宏展开从 **8.60 ms** 降至 **1.10 ms**，整条查询的首次执行从 **24.35 ms** 降至 **16.88 ms**，稳定执行从 **7.30 ms** 到 **7.11 ms**。块语法作对照：首次 **19.15 → 18.68 ms**，稳定 **7.19 → 7.18 ms**。

历史函数调用测量不含解析与宏展开：补充预编译后，dplyr.jl 的数值管道首次调用 **10.5 ms**，R 为 **36.0 ms**；新进程分别为 **331.0 ms** 和 **223.8 ms**（7 次中位数）。当时仅启动 Julia 并加载 DataFrames 就约 **242 ms**，已超过 R 的端到端耗时。

单独执行 `summarise(rows = n())` 时，百万行、9 次交替复测：绕过 Polars 查询计划后，dplyr.jl 首次执行从 **4.94 ms** 降到 **4.52 ms**，R 为 **2.00 ms**。该次计时从解析查询代码开始，包含宏展开和首次编译，不含包加载和输入构造。

## 三方对照：字符串键，分组计数和求和

`group_by(site) → summarise(rows = n(), total = sum(value))`。报告 7 次中位数；新进程包括启动、加载、读入组号和构造字符串表，首次查询从输入表已就绪算起。三版均使用默认组序，不把额外排序计入任何一方。`dplyr.jl + group_key` 的首次查询包含编码，稳定查询复用已经编码的列。

| 输入 | 实现 | 新进程到结果（ms） | 首次查询（ms） | 稳定查询（ms） | 首次峰值 RSS（MiB） |
|---|---|---:|---:|---:|---:|
| 200 组，有序 | R dplyr | 201.6 | 8.6 | 4.7 | 125.4 |
| | TidierData.jl | 2371.8 | 1842.2 | 8.8 | 508.0 |
| | dplyr.jl | 427.9 | 29.0 | 11.4 | 386.1 |
| | dplyr.jl + `group_key` | 424.5 | 29.4 | 9.2 | 386.4 |
| 200 组，乱序 | R dplyr | 214.7 | 21.0 | 16.6 | 145.2 |
| | TidierData.jl | 2384.2 | 1849.9 | 6.3 | 506.4 |
| | dplyr.jl | 430.2 | 32.0 | 15.0 | 392.5 |
| | dplyr.jl + `group_key` | 431.7 | 33.1 | 7.7 | 392.5 |
| 10 万组，乱序 | R dplyr | 626.6 | 419.5 | 412.3 | 232.2 |
| | TidierData.jl | 2396.2 | 1844.4 | 16.2 | 504.3 |
| | dplyr.jl（Rust 编码） | 509.2 | 75.9 | 36.2 | 434.4 |
| | dplyr.jl（下沉前，Julia 编码） | 516.7 | 80.9 | 40.5 | 423.9 |
| | dplyr.jl（本轮优化前） | 518.6 | 87.3 | 49.1 | 421.6 |
| | dplyr.jl + `group_key` | 504.0 | 74.6 | 14.5 | 434.7 |

本轮仅复测百万行、10 万个乱序键。将建字典、不同键排序和逐行编号移入 Rust 后，**完整查询**相对已优化的 Julia 编码由 80.9 / 40.5 ms 降至 **75.9 / 36.2 ms**（首次／稳定），峰值 RSS 增加 10.5 MiB；这才是下沉本身的净收益。仍不能把预先编码后的 14.5 ms 当作普通字符串的成绩。200 组两项沿用旧测量。两种乱序输入中 TidierData 的输出行序与 R 不同，按键核对后的计数、总和完全相同；额外排序的成本不在表内。

<details>
<summary>开发记录：改用管道语法前的 dplyr.jl 优化对照</summary>

### 函数调用

普通包模式，无镜像。每个函数用新进程加载包并建好百万行输入，再计第一次调用（含函数首次 JIT 和结果表构造）；同进程再调用 9 次取中位数。引用实现核对放在计时之外。单列归约跳过 `NaN`，分组管道一次计算计数、和、均值、最小值、最大值。

```sh
for f in n sum mean minimum maximum grouped; do
  POLARS_MAX_THREADS=1 julia --startup-file=no --threads=1 --project=julia bench/kernels.jl "$f"
done
```

Apple M5 Max，Julia 1.13.4，Polars 单线程。新旧版交替测试 5 轮，表中为毫秒中位数。`n()` 直接使用行数，不扫描列。

| 查询 | 首次调用：优化前 → 后 | 稳定调用：优化前 → 后 |
|---|---:|---:|
| `n` | 17.03 → 5.04 | 0.02 → 0.02 |
| `sum` | 12.75 → 2.47 | 0.45 → 0.43 |
| `mean` | 12.73 → 2.46 | 0.46 → 0.43 |
| `minimum` | 12.45 → 2.56 | 0.49 → 0.48 |
| `maximum` | 12.56 → 2.63 | 0.51 → 0.47 |
| 筛选、分组、五项汇总 | 52.78 → 20.57 | 14.16 → 12.91 |

### 字符串编码

单线程，百万行 `String` 键，`group_by(site)` 后同时求 `n()` 和整数列的 `sum()`。每个结果都与 DataFrames.jl 的排序分组输出对照。新旧版交替运行 5 轮，每轮查询预热后再运行 9 次，取中位数。

| 输入 | 首次调用（ms） | 稳定调用（ms） | 稳定调用的 Julia 堆分配（MiB） | 首次进程峰值 RSS（MiB） |
|---|---:|---:|---:|---:|
| 200 组，按键排序 | 23.52 → 18.24 | 16.17 → 11.44 | 7.67 → 7.65 | 384.2 → 383.4 |
| 200 组，随机打散 | 27.18 → 21.95 | 17.67 → 14.01 | 7.68 → 7.67 | 390.2 → 389.7 |
| 10 万组，随机打散 | 63.36 → 59.19 | 57.72 → 53.32 | 19.31 → 17.53 | 401.0 → 398.3 |

箭头表示优化前 → 后。`--once` 只执行一次查询：首次调用不含加载包和构造输入；另测的进程峰值 RSS 包含这两项和 Rust 分配，并非仅算子的内存。

```sh
for layout in ordered shuffled high; do
  POLARS_MAX_THREADS=1 julia --startup-file=no --threads=1 --project=julia bench/string_keys.jl "$layout"
done
```

</details>

## 系统镜像对照（本轮包预编译优化之前）

Apple M5 Max，单线程，100 万行、200 组，7 次中位数。R 4.6.2（dplyr 1.2.1），Julia 1.13.4（DataFrames 1.8.3、TidierData 0.17.2）。三版输出已核对一致。

| 实现 | 首次运行（ms） | 稳定运行（ms） | 首次峰值 RSS（MiB） |
|---|---:|---:|---:|
| R dplyr | 241.8 | 31.0 | 167.8 |
| TidierData.jl | 3477.9 | 7.0 | 614.3 |
| dplyr.jl | 370.2 | 8.0 | 372.9 |
| dplyr.jl + 系统镜像 | **141.8** | 7.8 | 365.9 |

镜像将 dplyr.jl 首次耗时降低 62%，比 R 少用 41% 时间；稳定运行约为 R 的四分之一。峰值内存只减少 7 MiB，仍是 R 的 2.18 倍。作为参照，本机不带自定义镜像、只执行 `nothing` 的 Julia 进程峰值已约 182 MiB。

## 复现

### 从干净环境复现 `paper/Figures/Figure2_TableAlgebra_speedup.svg`

从**包含本图和对应脚本的仓库根目录**运行以下 Bash 命令。图左是 11 项合成数据单动词，图右是 5 项工作流：4 项真实数据案例和 1 项模拟数据 Huber 回归。`bench/run.py` 不是本图的入口。

**1. 准备环境。** macOS 或 Linux，`PATH` 中需有 `cargo`、`rustc`、`julia`、`Rscript`、`python3`（Python 只用标准库）。参照环境为 Apple M5 Max、Julia 1.13.4、DataFrames 1.8.3、TidierData 0.17.2、DataFramesMeta 0.15.7、R dplyr 1.2.1。不要使用自定义 Julia 系统镜像，不要更新 `bench/Manifest.toml`。在空闲机器上顺序运行；驱动已将 Julia、Polars 和 BLAS 等限制为单线程。

```bash
set -euo pipefail
out=$(mktemp -d); echo "基准输出：$out"
# 若 R 包在非默认库，先 export R_LIBS=/实际库目录；驱动调用 Rscript --vanilla。
# 空 R 库可先执行（需要联网及可写的 R 包库）：
# Rscript --vanilla -e 'options(repos=c(CRAN="https://cloud.r-project.org")); install.packages(c("remotes","ggplot2","scales","xml2","svglite")); remotes::install_version("dplyr", "1.2.1", upgrade="never")'
Rscript --vanilla -e 'for (p in c("dplyr","ggplot2","scales","xml2","svglite")) print(packageVersion(p)); stopifnot(packageVersion("dplyr") == "1.2.1")'
unset DPLYR_JL_LIBRARY  # 避免误用其他检出的原生库
julia TidyPolars/deps/compile.jl
# 单独解析本地包的依赖，不改 bench/Manifest.toml。
export DPLYR_BENCH_PROJECT="$out/project"
export VECLIB_MAXIMUM_THREADS=1 JULIA_IMAGE_THREADS=1
julia --startup-file=no --project="$DPLYR_BENCH_PROJECT" -e '
    using Pkg
    Pkg.develop(path="julia")
    Pkg.develop(path="TidyPolars")
    Pkg.add([PackageSpec(name="DataFrames", version="1.8.3"),
             PackageSpec(name="TidierData", version="0.17.2"),
             PackageSpec(name="DataFramesMeta", version="0.15.7")])
    using TableAlgebra, TidyPolars
    @assert realpath(pathof(TableAlgebra)) == realpath("julia/src/TableAlgebra.jl")
    @assert realpath(pathof(TidyPolars)) == realpath("TidyPolars/src/TidyPolars.jl")'
{ git rev-parse HEAD; git status --short; uname -sm; julia --version; Rscript --version; rustc --version; python3 --version; } > "$out/environment.txt" 2>&1
```

**2. 先验结果，再测图右。** 前四项输入取自 `dplyr::starwars`（87 行）和 `dplyr::storms`（20,778 行），第五项由驱动生成 365,000 行模拟门店数据，无需下载航班数据。五种方式使用同一份 CSV；查询定义分别在 `workflows.R` 和 `workflows.jl`。首次为 5 个新进程的查询耗时中位数，稳定为同一进程 41 次的中位数；不含读表和包加载。

```bash
mkdir "$out/data"
Rscript --vanilla bench/workflows.R prepare_examples "$out/data"
python3 bench/workflows.py --fixtures "$out/data" --case examples --verify-only
python3 bench/workflows.py --fixtures "$out/data" --case examples --reps 5 --dataframes-meta > "$out/figure4-workflows.log"
python3 bench/workflows.py --case huber --verify-only
python3 bench/workflows.py --case huber --reps 5 --dataframes-meta >> "$out/figure4-workflows.log"
```

应依次得到 `species: 9`、`hurricanes: 140`、`annual_peaks: 57`、`strong_winds: 5246` 行；Huber 回归返回 `huber: 1000` 行。各查询的列名、行序、缺失值和数值与 R 对齐。校验失败先排查，不用该轮耗时。要测单项，将 `examples` 换成案例名。

航班回归和 PBC 独立验收单列，不计入图右。航班沿用 `--case holdout` 参数；使用已有 `flights.csv` 时，将 `--fixtures` 指向其目录，否则由驱动准备固定版本的 `nycflights13` 数据。PBC 数据来自 R 的 `survival` 包，无需下载航班数据。

```bash
python3 bench/workflows.py --case holdout --fixtures "$out/data" --reps 5  # 该目录须已有 flights.csv
python3 bench/workflows.py --case pbc --reps 5
```

**3. 复测图左（只测新案例可跳过）。** 固定种子、10 万行，每项先校验再取 3 次首次与 21 次稳定执行的中位数。不要用 `--case all` 代替下列清单，它还会运行图外案例。

```bash
for verb in mutate across select summarize rename arrange relocate count group_by left_join bind_rows; do
  python3 bench/verbs.py --case "$verb" --rows 100000 --reps 3 --warm-reps 21 --dataframes-meta
done | tee "$out/figure4-verbs.log"
```

**4. 与历史版本对照（可选）。** 下例取 `ed52e9c`，不是上表的工作树快照；沿用当前驱动、Julia 依赖和输入。步骤布局已改变，历史源码必须与其原生库配套，不能复用第 1 步构建的库。

```bash
ref="$out/reference"; mkdir -p "$ref"
git archive ed52e9c | tar -x -C "$ref"
cp bench/{Project,Manifest}.toml "$ref/bench/"  # Manifest 以 ../julia 定位待测包
julia "$ref/julia/deps/compile.jl"
for case in hurricanes annual_peaks; do
  python3 bench/workflows.py --case "$case" --fixtures "$out/data" --reps 5 \
    --baseline-project "$ref/bench"
done | tee "$out/baseline.log"
```

**5. 更新图。** 先用 `python3 paper/code/figure4.py "$out/figure4-verbs.log" "$out/figure4-workflows.log" > "$out/queries.csv"` 汇总日志，再复制为 `paper/data/queries.csv`。只重测部分实现时，在第 2、3 步加 `--engine`（如 `--engine TidyPolars --engine TableAlgebra.jl`；可选 `R dplyr`、`TidierData.jl`、`DataFramesMeta.jl`、`TidyPolars`、`TableAlgebra.jl`），并给上一条命令加 `--existing paper/data/queries.csv` 合并旧列。`Rscript --vanilla bench/plot_verbs.R` 从该 CSV 生成 `paper/Figures/Figure2_TableAlgebra_speedup.svg`，**不会运行基准**。检查图中 11＋5 项、两个面板、五个图例和 160 个数据点，再运行 `git diff --check`。复现要求语义和计时边界一致，不要求毫秒数完全相同。

### 其他基准：数值、字符串与系统镜像

完成上述环境准备后运行：

```sh
python3 bench/run.py --rows 1000000 --reps 7
for layout in ordered shuffled high; do
  python3 bench/run.py --keys "$layout" --rows 1000000 --reps 7
done
```

可选：预先生成包含 DataFrames 和 dplyr 的本机系统镜像，再把镜像版加入同一轮对照（下例为 macOS，Linux 后缀为 `.so`）：

```sh
julia --project=julia -e 'using Pkg; Pkg.instantiate()'
julia --project=bench/sysimage -e 'using Pkg; Pkg.instantiate()'
julia --project=bench/sysimage bench/sysimage/build.jl
python3 bench/run.py --sysimage dist/dplyr-small.dylib
```

日常脚本用 `julia -J dist/dplyr-small.dylib --project=bench analysis.jl`。镜像约 264 MiB，构建和预编译成本前移到部署阶段；更换 Julia 版本、包版本或 CPU 目标需重建。镜像用独立的字符串分组样例预热，不包含基准脚本或测试数据，也不替代 Rust 动态库。

- **首次运行**：每轮启动新进程，包含语言启动、加载包、脚本首次编译、读取输入及执行一次查询。依赖已安装，Julia 包已预编译；由于先做正确性对照，磁盘缓存通常已热，不代表下载安装后第一次打开镜像的耗时。各实现轮换测试顺序。
- **表中的首次查询**：包已加载、输入表已建好，从解析查询代码到结果表构造完成，计入宏展开和首次 JIT；与[用户首次执行](../AGENTS.md#用户体验的性能口径)一致。历史的函数调用对照不计解析和宏展开。
- **稳定运行**：在**同一进程、同一份内存表**上，预热一次后重复调用同一查询。包含构造结果表，不含进程启动、读表、网络。衡量常驻服务中的单请求计算，不代表并发吞吐。
- **内存**：记录每次首次运行的进程峰值 RSS，中位数包含语言运行时、输入和中间结果，不等于仅算子的分配量。
- **数据与核对**：数值基准读两列 `Float64`，每 17 行有一个 `NaN`。字符串基准读同一份 `Int32` 组号，三版均还原为普通字符串列而非分类列，另一列为行号模 13 的整数。输入构造计入端到端，不计入查询。对 100 行和全量输入检查列名、分组、计数及汇总值。dplyr.jl 还要求与 R 的行序一致；TidierData 的乱序字符串组按键核对，不在查询中额外排序。
