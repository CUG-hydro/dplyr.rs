use super::*;

fn step(op: u32, column: u32, integer: i64) -> Step {
    Step { op, column, value: integer.cast_unsigned() }
}

#[test]
fn step_abi_layout_and_payload_bits() {
    assert_eq!(dplyr_abi_version(), 3);
    assert_eq!(std::mem::size_of::<Step>(), 16);
    assert_eq!(std::mem::offset_of!(Step, op), 0);
    assert_eq!(std::mem::offset_of!(Step, column), 4);
    assert_eq!(std::mem::offset_of!(Step, value), 8);
    for integer in [i64::MIN, -1, 0, i64::MAX] {
        assert_eq!(step(0, 0, integer).int(), integer);
    }
    for float in [-0.0, f64::INFINITY, f64::from_bits(0x7ff8_0000_0000_0042)] {
        let s = Step { op: 28, column: 0, value: float.to_bits() };
        assert_eq!(s.float().to_bits(), float.to_bits());
    }
}

#[test]
fn packed_groups_keep_key_order_and_allow_reducing_a_key() -> PolarsResult<()> {
    let data = df!(
        "0" => [i64::MIN + 1, i64::MIN, i64::MIN, i64::MIN + 1],
        "1" => [7i64; 4],
        "2" => [-2i64, 5, -2, -2],
    )?;
    let steps = [step(12, 0, 0), step(12, 1, 0), step(12, 2, 0), step(15, 2, 0), step(13, 0, 0)];
    assert!(packed_key(&data, &steps).is_some());
    let out = query(data, &steps)?;
    let expected = df!(
        "a" => [i64::MIN, i64::MIN, i64::MIN + 1], "b" => [7i64; 3],
        "c" => [-2i64, 5, -2], "total" => [-2i64, 5, -4], "n" => [1u32, 1, 2],
    )?;
    assert_eq!(out.shape(), expected.shape());
    for (a, b) in out.columns().iter().zip(expected.columns()) {
        assert_eq!(a.dtype(), b.dtype());
        assert!(a.equals(b));
    }
    Ok(())
}

#[test]
fn julia_integer_sum_does_not_change_rust_sum() -> PolarsResult<()> {
    let data = df!("x" => [1i64, 2])?;
    let out = Frame::new(data).summarise([("total", dplyr::sum(col("x"), false))]).collect()?;
    assert_eq!(out.column("total")?.f64()?.get(0), Some(3.0));
    Ok(())
}

#[test]
fn integer_sums_only_check_final_non_null_results() -> PolarsResult<()> {
    let data = df!(
        "0" => [1i64, 1, 1, 2, 2, 2],
        "1" => [Some(i64::MAX), Some(1), Some(-1), Some(i64::MIN), Some(-1), None],
    )?;
    let out = query(data.clone(), &[step(12, 0, 0), step(15, 1, 0)])?;
    assert_eq!(out.columns()[1].i64()?.iter().collect::<Vec<_>>(), [Some(i64::MAX), None]);
    let error = query(data, &[step(12, 0, 0), step(15, 1, 1)]).unwrap_err();
    assert!(error.to_string().contains("Int64 sum overflow"));
    Ok(())
}

#[test]
fn packed_groups_reject_missing_or_overflowing_keys() -> PolarsResult<()> {
    let steps = [step(12, 0, 0), step(12, 1, 0)];
    let limit = df!("0" => [0i64, i64::MAX], "1" => [1i64, 1])?;
    assert!(packed_key(&limit, &steps).is_some());
    for data in [
        df!("0" => [i64::MIN, i64::MAX], "1" => [0i64, 1])?,
        df!("0" => [0i64, i64::MAX], "1" => [0i64, 1])?,
        df!("0" => [Some(0i64), None], "1" => [0i64, 1])?,
    ] {
        assert!(packed_key(&data, &steps).is_none());
    }
    Ok(())
}

#[test]
fn filters_and_stable_sorts_address_summary_outputs() -> PolarsResult<()> {
    let data = df!("0" => [2i64, 4, 6, 6, 4, 8, 6], "1" => [2i64, 1, 3, 2, 4, 4, 3])?;
    let summary = query(data, &[step(12, 1, 0), step(15, 0, 0), step(13, 0, 0)])?;
    // Output columns: lexical string rank, sum, n. Equal sums retain the preceding rank order.
    let steps = [step(18, 2, 1), step(30, 0, 1), step(19, 1, 8), step(30, 2, 0), step(31, 1, 0)];
    assert_eq!(post::rows(&summary, &steps)?, [1, 3, 2]);
    Ok(())
}

#[test]
fn sort_keeps_null_and_nan_last_and_signed_zeros_tied() -> PolarsResult<()> {
    let data = df!("x" => [None, Some(0.0), Some(f64::NAN), Some(-0.0), Some(f64::INFINITY)])?;
    assert_eq!(post::rows(&data, &[step(30, 0, 0)])?, [1, 3, 4, 0, 2]);
    assert_eq!(post::rows(&data, &[step(30, 0, 1)])?, [4, 1, 3, 0, 2]);
    Ok(())
}

#[test]
fn literal_predicates_drop_null_and_nan_and_compare_integers_exactly() -> PolarsResult<()> {
    let data = df!("x" => [None, Some(f64::NAN), Some(-1.0), Some(0.0), Some(1.0)])?;
    let expected: &[&[usize]] = &[&[4], &[3, 4], &[2], &[2, 3], &[3], &[2, 4]];
    for op in 18..30 {
        assert_eq!(post::rows(&data, &[step(op, 0, 0)])?, expected[(op as usize - 18) % 6]);
    }
    let pred = |op, value: f64| Step { op, column: 0, value: value.to_bits() };
    assert_eq!(post::rows(&data, &[pred(28, -0.0)])?, [3]);
    assert_eq!(post::rows(&data, &[pred(24, -0.5)])?, [3, 4]);
    assert!(post::rows(&data, &[pred(29, f64::NAN)])?.is_empty());

    let n = 1i64 << 53;
    let data = df!("x" => [i64::MIN, i64::MIN + 1, n, n + 1])?;
    assert_eq!(post::rows(&data, &[step(18, 0, n)])?, [3]);
    assert_eq!(post::rows(&data, &[step(22, 0, i64::MIN)])?, [0]);
    assert!(post::rows(&data, &[step(30, 0, -1)]).is_err());
    assert!(post::rows(&data, &[step(31, 0, 0)]).is_err());
    assert!(post::rows(&data, &[step(18, 1, 0)]).is_err());
    Ok(())
}

#[derive(Default)]
struct Received {
    values: Vec<Option<i64>>,
    nullable: bool,
}

extern "C" fn receive(
    ctx: *mut c_void,
    _: usize,
    kind: u32,
    data: *const c_void,
    n: usize,
    valid: *const u8,
    offset: usize,
) -> i32 {
    if kind != 1 && kind != 3 {
        return 1;
    }
    let out = unsafe { &mut *ctx.cast::<Received>() };
    out.nullable = !valid.is_null();
    out.values = (0..n)
        .map(|i| unsafe {
            if out.nullable && *valid.add((offset + i) / 8) >> ((offset + i) % 8) & 1 == 0 {
                None
            } else if kind == 3 {
                Some(i64::from(*data.cast::<u32>().add(i)))
            } else {
                Some(*data.cast::<i64>().add(i))
            }
        })
        .collect();
    0
}

#[test]
fn emit_keeps_original_eltype_even_after_dropping_every_null() -> PolarsResult<()> {
    let col = Column::new("x".into(), [Some(8i64), None, Some(3)]);
    let mut out = Received::default();
    let ctx = ptr::from_mut(&mut out).cast();
    for (rows, values) in [
        (&[2, 1, 0][..], &[Some(3), None, Some(8)][..]),
        (&[0][..], &[Some(8)][..]),
        (&[][..], &[][..]),
    ] {
        emit_column(ctx, receive, 0, &col, Some(rows))?;
        assert!(out.nullable);
        assert_eq!(out.values, values);
    }
    Ok(())
}

#[test]
fn count_only_abi_uses_input_height_without_buffers() {
    let mut out = Received::default();
    let ctx = ptr::from_mut(&mut out).cast();
    for (limit, expected) in [(5, vec![Some(6)]), (6, vec![])] {
        let steps = [step(13, 0, 0), step(18, 0, limit), step(30, 0, 1)];
        let err =
            unsafe { dplyr_run(ptr::null(), 0, 6, steps.as_ptr(), steps.len(), ctx, receive) };
        assert!(err.is_null());
        assert_eq!(out.values, expected);
        assert!(!out.nullable);
    }
    if let Some(too_many) = (u32::MAX as usize).checked_add(1) {
        let steps = [step(13, 0, 0), step(30, 0, 0)];
        let err = unsafe {
            dplyr_run(ptr::null(), 0, too_many, steps.as_ptr(), steps.len(), ctx, receive)
        };
        assert!(!err.is_null());
        unsafe { dplyr_free_error(err) };
    }
}
