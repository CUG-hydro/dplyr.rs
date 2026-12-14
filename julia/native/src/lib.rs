//! Private C ABI for dplyr.jl. All buffers are borrowed for one synchronous call.
use dplyr::{col, lit, Frame, RExpr};
use polars::prelude::*;
use std::ffi::{c_char, c_void, CString};
use std::{panic, ptr, slice};

mod integer;
mod post;
mod rank;
#[cfg(test)]
mod tests;

#[repr(C)]
struct Input {
    data: *const c_void,
    valid: *const u8,
    kind: u32, // 1: Int64, 2: Float64 (string keys arrive as sorted integer ranks)
}

#[repr(C)]
struct Step {
    op: u32,
    column: u32,
    integer: i64,
    real: f64,
}

// Called on the originating Julia thread, after collect. Julia copies the result before returning.
type Emit = extern "C" fn(*mut c_void, usize, u32, *const c_void, usize, *const u8, usize) -> i32;

unsafe fn input(x: &Input, name: PlSmallStr, rows: usize) -> PolarsResult<Column> {
    macro_rules! numeric {
        ($ty:ty) => {{
            let values = if rows == 0 { &[] } else { slice::from_raw_parts(x.data.cast(), rows) };
            // The Julia owner stays GC-rooted until the entire query and all callbacks finish.
            let mut ca = <$ty>::mmap_slice(name, values);
            if !x.valid.is_null() && rows != 0 {
                let bytes = slice::from_raw_parts(x.valid, rows.div_ceil(8));
                let valid = polars_arrow::ffi::mmap::bitmap(bytes, 0, rows)?;
                ca.set_validity(Some(valid.values().clone()));
            }
            ca.into_column()
        }};
    }
    Ok(match x.kind {
        1 => numeric!(Int64Chunked),
        2 => numeric!(Float64Chunked),
        _ => polars_bail!(ComputeError: "unknown input type"),
    })
}

const PACKED_KEY: &str = "_key";

// Integer keys include ordered string ranks. Concatenating their offsets preserves
// lexicographic order; leave nullable or wider tuples to Polars' multi-key grouper.
fn packed_key(data: &DataFrame, steps: &[Step]) -> Option<Column> {
    // Don't scan full columns before a filter that might discard most rows.
    if steps.len() < 2 || steps[0].op != 12 || steps[1].op != 12 {
        return None;
    }
    let mut fields = Vec::new();
    let mut bits = 0;
    for step in steps.iter().filter(|s| s.op == 12) {
        let col = data.column(&step.column.to_string()).ok()?.i64().ok()?;
        let values = col.cont_slice().ok()?;
        let (lo, hi) = col.min_max()?;
        let width = u64::BITS - hi.abs_diff(lo).leading_zeros();
        bits += width;
        if bits > 63 {
            return None;
        }
        fields.push((values, lo, width));
    }
    let mut codes = vec![0i64; data.height()];
    for (values, lo, width) in fields {
        for (code, &v) in codes.iter_mut().zip(values) {
            *code = (*code << width) | (v - lo);
        }
    }
    Some(Column::new(PACKED_KEY.into(), codes))
}

fn query(mut data: DataFrame, steps: &[Step]) -> PolarsResult<DataFrame> {
    let key = packed_key(&data, steps);
    let packed = key.is_some();
    if let Some(key) = key {
        data.with_column(key)?;
    }
    let mut frame = Frame::new(data.clone());
    let mut keys = Vec::new();
    let mut summaries = Vec::new();
    for step in steps {
        let name = step.column.to_string();
        let x = col(&name);
        let expr: RExpr = match step.op {
            // Each comparison has an integer and a floating-point literal form.
            0..=11 => {
                let rhs = if step.op < 6 { lit(step.integer) } else { lit(step.real) };
                frame = frame.filter(match step.op % 6 {
                    0 => x.gt(rhs),
                    1 => x.ge(rhs),
                    2 => x.lt(rhs),
                    3 => x.le(rhs),
                    4 => x.eq(rhs),
                    _ => x.ne(rhs),
                });
                continue;
            }
            // The original keys are constant within each group and precede all summaries.
            12 if packed => dplyr::first(x),
            12 => {
                keys.push(name);
                continue;
            }
            13 => dplyr::n(),
            14 => dplyr::mean(x, step.integer != 0),
            15 => integer::sum(&data, &name, step.integer != 0)?,
            16 => dplyr::min(x, step.integer != 0),
            17 => dplyr::max(x, step.integer != 0),
            _ => polars_bail!(ComputeError: "unknown query operation"),
        };
        summaries.push((format!("s{}", summaries.len()), expr));
    }
    if packed {
        frame = frame.group_by([PACKED_KEY]);
    } else if !keys.is_empty() {
        frame = frame.group_by(keys);
    }
    let mut out =
        frame.summarise(summaries.iter().map(|(s, e)| (s.as_str(), e.clone()))).collect()?;
    if packed {
        out.drop_in_place(PACKED_KEY)?;
    }
    Ok(out)
}

fn emit_column(
    ctx: *mut c_void,
    emit: Emit,
    i: usize,
    column: &Column,
    rows: Option<&[usize]>,
) -> PolarsResult<()> {
    use polars_arrow::{array::PrimitiveArray, types::NativeType};

    fn send<T: NativeType>(
        array: &PrimitiveArray<T>,
        rows: Option<&[usize]>,
        callback: impl FnOnce(*const c_void, usize, *const u8, usize) -> i32,
    ) -> i32 {
        if let Some(rows) = rows {
            let values: Vec<_> = rows.iter().map(|&i| array.value(i)).collect();
            // Bitmap presence determines Julia's eltype, even for an empty selection.
            let valid = array.validity().map(|b| {
                let mut bits = vec![0u8; rows.len().div_ceil(8)];
                for (j, &i) in rows.iter().enumerate() {
                    bits[j / 8] |= u8::from(b.get_bit(i)) << (j % 8);
                }
                bits
            });
            let bits = valid.as_ref().map_or(ptr::null(), |b| b.as_ptr());
            callback(values.as_ptr().cast(), values.len(), bits, 0)
        } else {
            let (bits, offset) = array.validity().map_or((ptr::null(), 0), |b| {
                let (bytes, offset, _) = b.as_slice();
                (bytes.as_ptr(), offset)
            });
            callback(array.values().as_ptr().cast(), array.len(), bits, offset)
        }
    }

    let series = column.as_materialized_series().rechunk();
    let callback =
        |kind| move |data, len, bits, offset| emit(ctx, i, kind, data, len, bits, offset);
    let status = match series.dtype() {
        DataType::Int64 => send(series.i64()?.downcast_as_array(), rows, callback(1)),
        DataType::Float64 => send(series.f64()?.downcast_as_array(), rows, callback(2)),
        DataType::UInt32 => send(series.u32()?.downcast_as_array(), rows, callback(3)), // n()
        kind => polars_bail!(ComputeError: "unsupported result type: {}", kind),
    };
    polars_ensure!(status == 0, ComputeError: "Julia could not receive the result");
    Ok(())
}

// Private entry points. The caller supplies aligned, live arrays and a non-throwing callback.
#[no_mangle]
unsafe extern "C" fn dj_run(
    inputs: *const Input,
    width: usize,
    rows: usize,
    steps: *const Step,
    count: usize,
    ctx: *mut c_void,
    emit: Emit,
) -> *mut c_char {
    dj_run_v2(inputs, width, rows, steps, count, ctx, emit)
}

// Older libraries silently convert integer sums to Float64.
#[no_mangle]
extern "C" fn dj_integer_sum() {}

// Probe this symbol before sending post-summary steps. Their columns index
// [group keys..., summaries...] rather than the input table.
#[no_mangle]
unsafe extern "C" fn dj_run_v2(
    inputs: *const Input,
    width: usize,
    rows: usize,
    steps: *const Step,
    count: usize,
    ctx: *mut c_void,
    emit: Emit,
) -> *mut c_char {
    let result = panic::catch_unwind(|| -> PolarsResult<()> {
        let steps = if count == 0 { &[] } else { slice::from_raw_parts(steps, count) };
        let split = steps.iter().position(|s| s.op >= 18).unwrap_or(steps.len());
        let (steps, post) = steps.split_at(split);
        // A count-only query needs the table height, not a Polars plan or input buffers.
        if width == 0 && !steps.is_empty() && steps.iter().all(|step| step.op == 13) {
            let rows = u32::try_from(rows)
                .map_err(|_| polars_err!(ComputeError: "row count exceeds UInt32"))?;
            let len = if post.is_empty() {
                1
            } else {
                let cols =
                    (0..steps.len()).map(|i| Column::new(i.to_string().into(), [rows])).collect();
                post::rows(&DataFrame::new(1, cols)?, post)?.len()
            };
            for i in 0..steps.len() {
                let status = emit(ctx, i, 3, ptr::from_ref(&rows).cast(), len, ptr::null(), 0);
                polars_ensure!(status == 0, ComputeError: "Julia could not receive the result");
            }
            return Ok(());
        }
        let inputs = if width == 0 { &[] } else { slice::from_raw_parts(inputs, width) };
        let columns = inputs
            .iter()
            .enumerate()
            .map(|(i, x)| input(x, i.to_string().into(), rows))
            .collect::<PolarsResult<_>>()?;
        let data = query(DataFrame::new(rows, columns)?, steps)?;
        let selected = if post.is_empty() { None } else { Some(post::rows(&data, post)?) };
        let selected = selected.as_deref().filter(|r| r.len() != data.height() || !r.is_sorted());
        for (i, column) in data.columns().iter().enumerate() {
            emit_column(ctx, emit, i, column, selected)?;
        }
        Ok(())
    });
    let message = match result {
        Ok(Ok(())) => return ptr::null_mut(),
        Ok(Err(err)) => err.to_string(),
        Err(_) => "panic in dplyr.jl native kernel".into(),
    };
    CString::new(message.replace('\0', " ")).unwrap().into_raw()
}

#[no_mangle]
unsafe extern "C" fn dj_free_error(error: *mut c_char) {
    drop(CString::from_raw(error));
}
