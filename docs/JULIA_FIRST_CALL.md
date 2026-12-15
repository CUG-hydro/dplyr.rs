# TableAlgebra.jl：为什么计算方法没变，首次执行却快了？

**首次执行既要算出结果，也可能要为这次调用编译代码。** `mutate` 和 `arrange` 各省下了约 1 ms，但原因不同：前者把两处相同的取列逻辑合并为一个函数，后者补齐了排序前类型判断的预编译。两处改动都没有减少输入行数，也没有改变逐行运算或排序算法。

## 先看整条查询

在同一份 10 万行数据上，交替运行修改前后的纯 Julia 版本。耗时为中位数，单位为 ms。

| 查询 | 首次：改前 → 改后 | 首次降幅 | 稳定：改前 → 改后 |
|---|---:|---:|---:|
| `@dplyr mutate(d, total=x + y)` | 3.265 → 2.046 | 37.3% | 0.184 → 0.116 |
| `@dplyr arrange(d, x, y)` | 2.297 → 1.377 | 40.1% | 0.837 → 0.766 |

首次执行从解析查询代码开始，到返回结果表为止，包括宏展开、即时编译（JIT）、计算和构表。此时包已加载，输入表已在内存。稳定执行则在同一进程中预热一次后重复计时。**两列时间之差不能直接当作 JIT 耗时**：首次还包含解析、宏展开等工作。下文另用编译追踪和分段计时定位开销。

## `mutate`：为什么把一行代码提成函数？

计算 `total=x + y` 时，执行器先根据列名 `[:x, :y]` 取出两个列向量，再对它们做广播加法。追踪显示，额外编译发生在**收集列向量**时，而不是做加法时。

原先，[逐行运算](../julia/src/mutate.jl#L58)和[列表达式求值](../julia/src/grouped_expression.jl#L36)各自写了一次推导式：

```julia
cols = AbstractVector[df[!, c] for c in m.inputs]
```

`df[!, c]` 引用原列，不复制列中的 10 万个值。推导式构造的是一个装有列引用的小向量。修改前，首次查询为这个外层向量的 `LinearIndices` 构造方法编译了约 1.0 ms。这里的 1.0 ms 是生成机器码的时间，不是遍历两列的时间。

现在，两处都调用同一个[取列函数](../julia/src/mutate.jl#L56)：

```julia
mutation_columns(df, inputs) = AbstractVector[df[!, name] for name in inputs]

cols = mutation_columns(df, m.inputs)
```

Julia 通常按函数及实参类型组合生成专门的代码。两个调用点即使写了相同的推导式，也不意味着编译器会把它们当作同一个函数来推断。提取之后，普通表和列名向量有了共同的调用入口 `mutation_columns(::DataFrame, ::Vector{Symbol})`。列名从 `[:x, :y]` 换成 `[:a, :b]` 不改变这组参数类型。

**证据与限度。** 单独在预编译阶段执行一次逐行变换，`LinearIndices` 的编译记录仍在；改用公共函数后，该记录消失，整条查询首次少用 1.219 ms。实验没有进一步分离类型推断、内联和缓存复用各自的贡献，不能据此推断任意推导式拆成函数都会更快。

### 为什么没采用更快的版本？

一个实验版本提前取得 `+` 对应的函数，首次只需 0.795 ms，但改变了局部运算符在组间重新绑定时的结果。例如，两组分别计算 `2 + 2` 和 `3 + 3`，局部 `+` 最初执行乘法，并在第一次调用时把自己改为减法：

```julia
using DataFrames, TableAlgebra

d = DataFrame(g=[1, 2], x=[2, 3], y=[2, 3])
let (+) = Base.:+
    change(a, b) = ((+) = (-); a * b)
    (+) = change
    out = @dplyr groupby(d, :g) mutate(total=x + y)
    @assert parent(out).total == [4, 0]
end
```

原逻辑在第二组读到减法，得到 `3 - 3 = 0`。提前固定运算符则仍做乘法，得到 `9`。因此保留了[原有的运算符解析时机](../julia/src/mutate.jl#L11)，只改取列逻辑。

## `arrange`：为什么预编译了排序，还要预编译类型判断？

排序前，执行器要决定能否使用内置类型的排序路径。自定义类型可能定义了自己的比较规则，不能直接套用内置算法。这个选择发生在[进入排序算法之前](../julia/src/order.jl#L152)：

```julia
function arrange_builtin(col)
    T = eltype(col)
    T === Missing || (T <: ArrangeBuiltin && isconcretetype(Base.nonmissingtype(T)))
end
```

判断只读取列类型，不扫描列值。但执行器把不同类型的排序键收在一起，容器中记录的列类型是 `AbstractVector`。提前编译外层排序函数，并不保证已经为运行时遇到的每一种具体列类型生成了判断代码。

定位时，先对字符串列排序，再对整数列排序：首次换到整数列时出现约 1.2 ms 的 JIT，再增加一列整数键却没有同等开销。另起进程，先单独调用 `arrange_builtin(d.x)`，约 1.0 ms 的 JIT 就出现在这一步。随后排序只剩约 0.14 ms 的 JIT。由此将排查范围从排序算法缩小到单列类型判断。

修复只需在[现有的列类型循环](../julia/src/precompile.jl#L51)中补一行：

```julia
precompile(arrange_builtin, (Vector{K},))
```

`K` 遍历常见的数值、字符串、符号等类型及其允许 `missing` 的形式。这样无需枚举列名、排序方向和多列组合，也无需把基准查询放进预编译。分段测量中，宏展开后求值阶段的 JIT 由约 1.1 ms 降至 0.13 ms。这是诊断数据，不是整条查询的首次耗时。

## 如何复测

在仓库根目录按[基准说明](../bench/README.md#复现)准备环境。使用 Julia 1.13.4、DataFrames 1.8.3、R dplyr 1.2.1，单线程，不使用自定义系统镜像。以下命令复测当前版本，先与 R 核对结果，再取 3 个新进程的首次中位数和同进程 21 次稳定执行的中位数：

```bash
# 查看 python3 bench/verbs.py --help：新版用 TableAlgebra.jl，旧版用 pure。
engine=pure
for verb in mutate arrange; do
    python3 bench/verbs.py --engine "$engine" --case "$verb" \
        --rows 100000 --reps 3 --warm-reps 21
done
```

做前后对照时，固定[查询及输入生成方式](../bench/verbs.py)，只切换 Julia 项目。本文对照仅包含取列函数及两个调用点、`arrange_builtin` 预编译这一行的差异。两项查询均与 R 的 10 万行结果一致，相关测试 423 项通过。稳定耗时随批次有波动，不把单轮差值解释为算法加速。

诊断时可用 `--trace-compile-timing` 配合 `--trace-compile=文件名` 查看新编译的方法，并用 `@timed` 的 `compile_time` 交叉核对。`arrange` 正是一个反例：整条查询的追踪文件里没有明显的新方法记录，分段计时却仍能测到 JIT。**先核对结果，再比较整条查询；分段计时用于解释差异，不替代用户实际等待的时间。**
