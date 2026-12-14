use polars::prelude::{self as pl, *};
use std::{
    ops::{Add, BitAnd, BitOr, Div, Mul, Neg, Not, Sub},
    sync::Arc,
};

type Builder = dyn Fn(&Schema) -> PolarsResult<Expr> + Send + Sync;

/// 保留 R 的 NA/NaN 语义；表达式在使用时按当前表的列类型解析。
#[derive(Clone)]
pub struct RExpr {
    builder: Arc<Builder>,
    pub(crate) scalar: bool,
    pub(crate) columns: Vec<String>,
}

impl RExpr {
    fn new(
        scalar: bool,
        columns: Vec<String>,
        build: impl Fn(&Schema) -> PolarsResult<Expr> + Send + Sync + 'static,
    ) -> Self {
        Self { builder: Arc::new(build), scalar, columns }
    }

    pub(crate) fn resolve(&self, schema: &Schema) -> PolarsResult<Expr> {
        (self.builder)(schema)
    }

    fn map(self, f: impl Fn(Expr, &Schema) -> PolarsResult<Expr> + Send + Sync + 'static) -> Self {
        Self::new(self.scalar, self.columns.clone(), move |s| f(self.resolve(s)?, s))
    }

    fn binary(
        self,
        rhs: Self,
        f: impl Fn(Expr, Expr, &Schema) -> PolarsResult<Expr> + Send + Sync + 'static,
    ) -> Self {
        let mut columns = self.columns.clone();
        columns.extend(rhs.columns.iter().filter(|c| !self.columns.contains(c)).cloned());
        Self::new(self.scalar && rhs.scalar, columns, move |s| {
            f(self.resolve(s)?, rhs.resolve(s)?, s)
        })
    }

    fn compare(self, rhs: Self, f: fn(Expr, Expr) -> Expr) -> Self {
        self.binary(rhs, move |a, b, s| {
            let missing = missing(&a, s)?.or(missing(&b, s)?);
            Ok(when(missing).then(pl::lit(NULL)).otherwise(f(a, b)))
        })
    }

    pub fn eq(self, rhs: impl Into<Self>) -> Self {
        self.compare(rhs.into(), |a, b| a.eq(b))
    }
    pub fn ne(self, rhs: impl Into<Self>) -> Self {
        self.compare(rhs.into(), |a, b| a.neq(b))
    }
    pub fn gt(self, rhs: impl Into<Self>) -> Self {
        self.compare(rhs.into(), |a, b| a.gt(b))
    }
    pub fn ge(self, rhs: impl Into<Self>) -> Self {
        self.compare(rhs.into(), |a, b| a.gt_eq(b))
    }
    pub fn lt(self, rhs: impl Into<Self>) -> Self {
        self.compare(rhs.into(), |a, b| a.lt(b))
    }
    pub fn le(self, rhs: impl Into<Self>) -> Self {
        self.compare(rhs.into(), |a, b| a.lt_eq(b))
    }

    /// 显式严格类型转换：无效值及溢出报错，不自动制造缺测。
    pub fn cast(self, dtype: DataType) -> Self {
        self.map(move |x, _| Ok(x.strict_cast(dtype.clone())))
    }

    pub fn fill_na(self, value: Self) -> Self {
        self.binary(value, |x, value, s| Ok(when(missing(&x, s)?).then(value).otherwise(x)))
    }
}

pub fn col(name: &str) -> RExpr {
    let name = name.to_owned();
    RExpr::new(false, vec![name.clone()], move |schema| {
        schema.try_get(&name)?;
        Ok(pl::col(name.clone()))
    })
}

pub fn lit(value: impl Literal) -> RExpr {
    let value = value.lit();
    let scalar = !matches!(&value, Expr::Literal(LiteralValue::Series(_) | LiteralValue::Range(_)));
    RExpr::new(scalar, vec![], move |_| Ok(value.clone()))
}

pub fn n() -> RExpr {
    RExpr::new(true, vec![], |_| Ok(pl::len()))
}

/// 按当前行序取首尾值（保留原类型和缺测）；空组返回 null。
pub fn first(x: RExpr) -> RExpr {
    let mut out = x.map(|x, _| Ok(x.first()));
    out.scalar = true;
    out
}

pub fn last(x: RExpr) -> RExpr {
    let mut out = x.map(|x, _| Ok(x.last()));
    out.scalar = true;
    out
}

fn parallel_extreme(x: RExpr, y: RExpr, prefer: fn(Expr, Expr) -> Expr) -> RExpr {
    x.binary(y, move |x, y, s| {
        Ok(when(missing(&y, s)?)
            .then(y.clone())
            .when(missing(&x, s)?)
            .then(x.clone())
            .when(prefer(y.clone(), x.clone()))
            .then(y)
            .otherwise(x))
    })
}

/// 逐元素取较小值；标量可广播，缺测值不参与比较。
pub fn pmin(x: RExpr, y: impl Into<RExpr>) -> RExpr {
    parallel_extreme(x, y.into(), Expr::lt)
}

/// 逐元素取较大值；标量可广播，缺测值不参与比较。
pub fn pmax(x: RExpr, y: impl Into<RExpr>) -> RExpr {
    parallel_extreme(x, y.into(), Expr::gt)
}

/// 平移 Int64 表达式，保留缺测，超出范围时停在边界。
pub fn offset(x: RExpr, by: i64) -> RExpr {
    let x = x.map(|x, s| {
        let field = x.to_field(s)?;
        polars_ensure!(field.dtype() == &DataType::Int64, InvalidOperation: "offset requires Int64");
        Ok(x)
    });
    let bounded = if by < 0 { pmax(x, i64::MIN - by) } else { pmin(x, i64::MAX - by) };
    bounded + by
}

/// 升序坐标中，相邻差严格超过 max_gap 才另起一组；缺测单独成组。
pub fn gap_id(x: RExpr, max_gap: impl Into<RExpr>) -> RExpr {
    let prev = lag(x.clone(), 1);
    cumsum(is_na(x.clone()) | is_na(prev.clone()) | (x - prev).gt(max_gap))
}

fn missing(x: &Expr, s: &Schema) -> PolarsResult<Expr> {
    Ok(if x.to_field(s)?.dtype().is_float() {
        x.clone().is_null().or(x.clone().is_nan())
    } else {
        x.clone().is_null()
    })
}

fn numeric(x: Expr, s: &Schema) -> PolarsResult<Expr> {
    let field = x.to_field(s)?;
    let dtype = field.dtype();
    if dtype.is_primitive_numeric() || matches!(dtype, DataType::Boolean | DataType::Null) {
        Ok(if dtype.is_bool() { x.cast(DataType::Int64) } else { x })
    } else {
        Err(PolarsError::InvalidOperation(
            format!("expected numeric or logical expression, found {dtype}").into(),
        ))
    }
}

fn logical(x: Expr, s: &Schema) -> PolarsResult<Expr> {
    let x = numeric(x, s)?;
    Ok(when(missing(&x, s)?).then(pl::lit(NULL)).otherwise(x.cast(DataType::Boolean)))
}

pub fn is_na(x: RExpr) -> RExpr {
    x.map(|x, s| missing(&x, s))
}

pub fn is_nan(x: RExpr) -> RExpr {
    x.map(|x, s| {
        Ok(if x.to_field(s)?.dtype().is_float() {
            x.is_nan().fill_null(pl::lit(false))
        } else {
            x.is_null().and(pl::lit(false))
        })
    })
}

#[derive(Clone, Copy)]
enum Summary {
    Sum,
    Mean,
    Min,
    Max,
}

fn summarise(x: RExpr, na_rm: bool, operation: Summary) -> RExpr {
    let mut result = x.map(move |x, s| {
        let x = numeric(x, s)?;
        let float = x.to_field(s)?.dtype().is_float();
        let x = x.cast(DataType::Float64);
        // Polars reductions skip nulls; only floating NaNs need an explicit filter.
        let values =
            if na_rm && float { x.clone().filter(x.clone().is_not_nan()) } else { x.clone() };
        let value = match operation {
            Summary::Sum => values.sum(),
            Summary::Mean => values.mean().fill_null(pl::lit(f64::NAN)),
            Summary::Min => values.min().fill_null(pl::lit(f64::INFINITY)),
            Summary::Max => values.max().fill_null(pl::lit(f64::NEG_INFINITY)),
        };
        if na_rm {
            return Ok(value);
        }
        let has_null = x.clone().null_count().gt(pl::lit(0u32));
        if float && matches!(operation, Summary::Sum) {
            // 对齐 R/base：sum 保留最先遇到的 NA 或 NaN。
            let missing = x.clone().is_null().or(x.clone().is_nan());
            return Ok(when(has_null).then(x.filter(missing).first()).otherwise(value));
        }
        let value = if float && matches!(operation, Summary::Min | Summary::Max) {
            when(x.is_nan().any(false)).then(pl::lit(f64::NAN)).otherwise(value)
        } else {
            value // mean already propagates NaN.
        };
        Ok(when(has_null).then(pl::lit(NULL)).otherwise(value))
    });
    result.scalar = true;
    result
}

// The Julia bridge supplies a scalar reduction over one borrowed input column.
#[cfg(feature = "julia-internal")]
#[doc(hidden)]
pub fn __julia_aggregate(
    name: &str,
    reduce: impl Fn(Expr) -> Expr + Send + Sync + 'static,
) -> RExpr {
    let mut result = col(name).map(move |x, _| Ok(reduce(x)));
    result.scalar = true;
    result
}

pub fn sum(x: RExpr, na_rm: bool) -> RExpr {
    summarise(x, na_rm, Summary::Sum)
}
pub fn mean(x: RExpr, na_rm: bool) -> RExpr {
    summarise(x, na_rm, Summary::Mean)
}
pub fn min(x: RExpr, na_rm: bool) -> RExpr {
    summarise(x, na_rm, Summary::Min)
}
pub fn max(x: RExpr, na_rm: bool) -> RExpr {
    summarise(x, na_rm, Summary::Max)
}

/// 统计不同值或不同元组的数量；`na_rm` 排除任一分量含 NA/NaN 的元组。
pub fn n_distinct(values: impl IntoIterator<Item = RExpr>, na_rm: bool) -> RExpr {
    let values: Vec<_> = values.into_iter().collect();
    let columns = values.iter().flat_map(|x| x.columns.iter().cloned()).collect();
    RExpr::new(true, columns, move |s| {
        polars_ensure!(!values.is_empty(), InvalidOperation: "n_distinct requires at least one expression");
        let exprs = values.iter().map(|x| x.resolve(s)).collect::<PolarsResult<Vec<_>>>()?;
        Ok(apply_multiple(
            move |columns| crate::distinct::n_distinct_columns(columns, na_rm),
            exprs,
            |_, fields| Ok(Field::new(fields[0].name().clone(), DataType::IDX_DTYPE)),
            true,
        ))
    })
}

pub fn paste(x: RExpr, collapse: &str) -> RExpr {
    let collapse = collapse.to_owned();
    let mut result = x.map(move |x, _| {
        Ok(x.cast(DataType::String).fill_null(pl::lit("NA")).str().join(&collapse, false))
    });
    result.scalar = true;
    result
}

/// 将 Unix 秒转为 UTC 日期时间（毫秒精度）。
pub fn as_datetime(x: RExpr) -> RExpr {
    x.map(|x, _| {
        Ok((x.cast(DataType::Float64) * pl::lit(1000.0))
            .strict_cast(DataType::Int64)
            .cast(DataType::Datetime(TimeUnit::Milliseconds, None)))
    })
}

/// 按日期时间格式逐项生成文本。
pub fn format(x: RExpr, pattern: &str) -> RExpr {
    let pattern = pattern.to_owned();
    x.map(move |x, _| Ok(x.dt().strftime(&pattern)))
}

/// 逐项格式化数值；支持一个 `%f` 或 `%.Nf`（N 为 0–99）。
pub fn sprintf(pattern: &str, x: RExpr) -> RExpr {
    let pattern = pattern.to_owned();
    x.map(move |x, _| {
        let invalid = || PolarsError::ComputeError("sprintf requires one %f or %.Nf".into());
        let (prefix, spec) = pattern.split_once('%').ok_or_else(invalid)?;
        let (digits, suffix) = spec.split_once('f').ok_or_else(invalid)?;
        let precision = if digits.is_empty() {
            6
        } else {
            digits
                .strip_prefix('.')
                .filter(|s| s.bytes().all(|b| b.is_ascii_digit()))
                .and_then(|s| s.parse::<usize>().ok())
                .filter(|&n| n <= 99)
                .ok_or_else(invalid)?
        };
        if suffix.contains('%') {
            return Err(invalid());
        }
        let (prefix, suffix) = (prefix.to_owned(), suffix.to_owned());
        Ok(x.strict_cast(DataType::Float64).map_with_fmt_str(
            move |column| {
                let values = column.f64()?.iter().map(|value| match value {
                    None => format!("{prefix}NA{suffix}"),
                    Some(f64::INFINITY) => format!("{prefix}Inf{suffix}"),
                    Some(f64::NEG_INFINITY) => format!("{prefix}-Inf{suffix}"),
                    Some(value) => format!("{prefix}{value:.precision$}{suffix}"),
                });
                Ok(StringChunked::from_iter_values(column.name().clone(), values).into_column())
            },
            |_, field| Ok(Field::new(field.name().clone(), DataType::String)),
            "sprintf",
        ))
    })
}

fn shift(x: RExpr, n: i64, forward: bool) -> RExpr {
    let mut result = x.map(move |x, _| {
        if n < 0 {
            return Err(PolarsError::InvalidOperation("lag/lead requires n >= 0".into()));
        }
        Ok(x.shift(pl::lit(if forward { -n } else { n })))
    });
    result.scalar = false;
    result
}

pub fn lag(x: RExpr, n: i64) -> RExpr {
    shift(x, n, false)
}
pub fn lead(x: RExpr, n: i64) -> RExpr {
    shift(x, n, true)
}

pub fn lag_default(x: RExpr, n: i64, default: RExpr) -> RExpr {
    let scalar = default.scalar;
    let mut result = x.binary(default, move |x, default, s| {
        if n < 0 || !scalar {
            return Err(PolarsError::InvalidOperation(
                "lag requires n >= 0 and a scalar default".into(),
            ));
        }
        let dtype = x.to_field(s)?.dtype().clone();
        // Polars 的 strict_cast 仍会截断小数；dplyr 不允许有损填充。
        let default = if dtype.is_integer() && default.to_field(s)?.dtype().is_float() {
            default.cast(DataType::Float64).map(
                |column| {
                    if column.f64()?.iter().flatten().any(|v| v.fract() != 0.0) {
                        return Err(PolarsError::InvalidOperation(
                            "lossy integer lag default".into(),
                        ));
                    }
                    Ok(column)
                },
                |_, field| Ok(field.clone()),
            )
        } else {
            default
        };
        Ok(x.shift_and_fill(pl::lit(n), default.strict_cast(dtype)))
    });
    result.scalar = false;
    result
}

/// 与 R 的 diff 一样缩短长度；lag 大于样本数时返回空向量。
pub fn diff(x: RExpr, lag: i64) -> RExpr {
    let mut result = x.map(move |x, s| {
        if lag <= 0 {
            return Err(PolarsError::InvalidOperation("diff requires lag > 0".into()));
        }
        let x = numeric(x, s)?;
        Ok((x.clone() - x.shift(pl::lit(lag))).slice(pl::lit(lag), pl::len()))
    });
    result.scalar = false;
    result
}

pub fn cumsum(x: RExpr) -> RExpr {
    let mut result = x.map(|x, s| {
        let x = numeric(x, s)?.cast(DataType::Float64);
        let null_seen = x.clone().is_null().cum_max(false);
        Ok(when(null_seen).then(pl::lit(NULL)).otherwise(x.fill_null(pl::lit(0.0)).cum_sum(false)))
    });
    result.scalar = false;
    result
}

macro_rules! arithmetic {
    ($($trait:ident::$method:ident => $op:tt),* $(,)?) => {$ (
        impl<T: Into<RExpr>> $trait<T> for RExpr {
            type Output = RExpr;
            fn $method(self, rhs: T) -> Self::Output {
                self.binary(rhs.into(), |a, b, s| Ok(numeric(a, s)? $op numeric(b, s)?))
            }
        }
    )*};
}
arithmetic!(Add::add => +, Sub::sub => -, Mul::mul => *);

impl<T: Into<RExpr>> Div<T> for RExpr {
    type Output = RExpr;
    fn div(self, rhs: T) -> Self::Output {
        self.binary(rhs.into(), |a, b, s| {
            Ok(numeric(a, s)?.cast(DataType::Float64) / numeric(b, s)?.cast(DataType::Float64))
        })
    }
}

macro_rules! boolean {
    ($($trait:ident::$method:ident => $name:ident),* $(,)?) => {$ (
        impl<T: Into<RExpr>> $trait<T> for RExpr {
            type Output = RExpr;
            fn $method(self, rhs: T) -> Self::Output {
                self.binary(rhs.into(), |a, b, s| Ok(logical(a, s)?.$name(logical(b, s)?)))
            }
        }
    )*};
}
boolean!(BitAnd::bitand => and, BitOr::bitor => or);

impl Not for RExpr {
    type Output = RExpr;
    fn not(self) -> Self::Output {
        self.map(|x, s| Ok(logical(x, s)?.not()))
    }
}

impl Neg for RExpr {
    type Output = RExpr;
    fn neg(self) -> Self::Output {
        self.map(|x, s| Ok(-numeric(x, s)?))
    }
}

macro_rules! literal_from {
    ($($ty:ty),* $(,)?) => {$ (
        impl From<$ty> for RExpr { fn from(value: $ty) -> Self { lit(value) } }
    )*};
}
literal_from!(f64, i64, i32, bool, &str, String);
