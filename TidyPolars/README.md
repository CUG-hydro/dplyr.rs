# TidyPolars.jl

TableAlgebra.jl 的可选原生后端：通过 Rust 调用 Polars。加载后 `@dplyr` 自动使用原生执行器，无需修改查询。

```julia
using DataFrames, TableAlgebra, TidyPolars

obs = DataFrame(site=["A", "B", "A"], Q=[20., 12., 30.])
@dplyr obs |>
    filter(Q > 15) |>
    group_by(site) |>
    summarise(Q_mean = mean(Q), count = n())
```

不加载 TidyPolars 时，`@dplyr` 使用 TableAlgebra 的 Julia 执行器。原生执行器只支持 `Int64` 和 `Float64` 列的筛选与归约；不支持的操作用 `@dplyr julia_only=true` 或在查询中调用 Julia 函数。

## 安装

原生库由 release 的 Artifacts 提供。本地构建：

```julia
julia TidyPolars/deps/compile.jl   # 在仓库根运行
```

也可用 `DPLYR_JL_LIBRARY` 指定动态库路径；设为空串表示不加载。
