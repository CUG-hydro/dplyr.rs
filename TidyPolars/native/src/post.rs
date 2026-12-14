//! Post-summary columns are addressed by output position (keys, then reductions).
use super::Step;
use polars::prelude::*;
use std::cmp::Ordering::{self, Equal, Greater, Less};

fn compare<T: PartialOrd>(a: Option<T>, b: Option<T>, desc: bool) -> Ordering {
    match (a, b) {
        (Some(a), Some(b)) => {
            let cmp = a.partial_cmp(&b).unwrap(); // Float keys exclude NaN.
            if desc {
                cmp.reverse()
            } else {
                cmp
            }
        }
        (Some(_), None) => Less,
        (None, Some(_)) => Greater,
        (None, None) => Equal,
    }
}

enum Key<'a> {
    Int(&'a Int64Chunked),
    Float(&'a Float64Chunked),
    Count(&'a UInt32Chunked),
}

impl<'a> Key<'a> {
    fn new(data: &'a DataFrame, index: u32) -> PolarsResult<Self> {
        let col = data.columns().get(index as usize).ok_or_else(
            || polars_err!(ComputeError: "summary output index {} out of range", index),
        )?;
        Ok(match col.dtype() {
            DataType::Int64 => Self::Int(col.i64()?),
            DataType::Float64 => Self::Float(col.f64()?),
            DataType::UInt32 => Self::Count(col.u32()?),
            kind => polars_bail!(ComputeError: "unsupported summary type: {}", kind),
        })
    }

    fn compare(&self, i: usize, j: usize, desc: bool) -> Ordering {
        match self {
            Self::Int(c) => compare(c.get(i), c.get(j), desc),
            Self::Count(c) => compare(c.get(i), c.get(j), desc),
            Self::Float(c) => {
                let value = |i| c.get(i).filter(|x| !x.is_nan());
                compare(value(i), value(j), desc)
            }
        }
    }

    fn retain(&self, rows: &mut Vec<usize>, step: &Step) -> PolarsResult<()> {
        let op = (step.op - 18) % 6;
        let keep = |cmp| match cmp {
            Some(Greater) => matches!(op, 0 | 1 | 5),
            Some(Less) => matches!(op, 2 | 3 | 5),
            Some(Equal) => matches!(op, 1 | 3 | 4),
            None => false, // Neither null nor NaN passes any comparison, including !=.
        };
        match self {
            Self::Int(c) if step.op < 24 => {
                let rhs = step.int();
                rows.retain(|&i| keep(c.get(i).map(|v| v.cmp(&rhs))))
            }
            Self::Count(c) if step.op < 24 => {
                let rhs = step.int();
                rows.retain(|&i| keep(c.get(i).map(|v| i64::from(v).cmp(&rhs))))
            }
            Self::Float(c) => {
                // The planner admits integer literals here only when exactly representable.
                let rhs = if step.op < 24 { step.int() as f64 } else { step.float() };
                rows.retain(|&i| keep(c.get(i).and_then(|v| v.partial_cmp(&rhs))));
            }
            _ => polars_bail!(ComputeError: "expected an integer literal for integer output"),
        }
        Ok(())
    }
}

pub(super) fn rows(data: &DataFrame, steps: &[Step]) -> PolarsResult<Vec<usize>> {
    let mut rows: Vec<_> = (0..data.height()).collect();
    let mut order = Vec::new();
    // Filters commute with stable sorts. Sort once, last arrange first; preserve key
    // order within each arrange, and the original summary order on complete ties.
    for verb in steps.chunk_by(|_, next| next.op == 31).rev() {
        let s = &verb[0];
        match s.op {
            18..=29 if verb.len() == 1 => Key::new(data, s.column)?.retain(&mut rows, s)?,
            30 => {
                for key in verb {
                    polars_ensure!(key.value <= 1, ComputeError: "invalid arrange direction");
                    order.push((Key::new(data, key.column)?, key.value != 0));
                }
            }
            _ => polars_bail!(ComputeError: "invalid operation after summarise"),
        }
    }
    if !order.is_empty() {
        rows.sort_by(|&i, &j| {
            order
                .iter()
                .map(|(key, desc)| key.compare(i, j, *desc))
                .find(|&c| c != Equal)
                .unwrap_or(Equal)
        });
    }
    Ok(rows)
}
