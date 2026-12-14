use dplyr::RExpr;
use polars::prelude::*;

pub(super) fn sum(data: &DataFrame, name: &str, na_rm: bool) -> PolarsResult<RExpr> {
    let column = data.column(name)?;
    if column.dtype() != &DataType::Int64 {
        return Ok(dplyr::sum(dplyr::col(name), na_rm));
    }

    // A bound over the input also covers every filtered group and partial sum.
    let bound = i64::MAX / data.height().max(1) as i64;
    let safe = column.i64()?.min_max().is_none_or(|(lo, hi)| lo >= -bound && hi <= bound);
    let propagate = !na_rm && column.null_count() > 0;
    Ok(dplyr::__julia_aggregate(name, move |x| {
        if !safe {
            return x.agg_with_fmt_str(
                move |c| wide_sum(c, propagate),
                |_, f| Ok(f.clone()),
                "integer_sum",
            );
        }
        if propagate {
            when(x.clone().null_count().gt(lit(0u32))).then(lit(NULL)).otherwise(x.sum())
        } else {
            x.sum()
        }
    }))
}

// A missing result takes precedence over overflow. Intermediate excess can cancel out.
fn wide_sum(c: Column, propagate: bool) -> PolarsResult<Column> {
    let value = if propagate && c.null_count() > 0 {
        None
    } else {
        let total: i128 = c.i64()?.iter().flatten().map(i128::from).sum();
        Some(i64::try_from(total).map_err(|_| polars_err!(ComputeError: "Int64 sum overflow"))?)
    };
    Ok(Column::new(c.name().clone(), [value]))
}
