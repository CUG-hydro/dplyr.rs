//! Single-threaded dplyr-rs queries for `bench/plot_verbs.R --figures`.
//! See `paper/code/dplyr_rs.py` for the benchmark driver.
use dplyr::{CsvReadOptions, Frame, NullValues, R, fread, join_left, read_csv_with};
use polars::prelude::*;
use polars_io::prelude::{CsvWriter, SerWriter};
use std::{env, fs, hint::black_box, io, path::Path, time::Instant};

fn timed<T>(query: impl FnOnce() -> PolarsResult<T>) -> PolarsResult<(f64, T)> {
    let start = Instant::now();
    let result = black_box(query()?);
    Ok((start.elapsed().as_secs_f64(), result))
}

// Same centered Huber IRLS, cutoff and convergence test as bench/workflows.jl.
fn huber_slope(columns: &mut [Column]) -> PolarsResult<Column> {
    let temp = columns[0].f64()?;
    let sales = columns[1].f64()?;
    let mean = temp.mean().unwrap();
    let (mut intercept, mut slope) = (0., 0.);
    for iter in 0..100 {
        let mut sw = 0.;
        let (mut sx, mut sy, mut sxx, mut sxy) = (0., 0., 0., 0.);
        for (t, y) in temp.into_no_null_iter().zip(sales.into_no_null_iter()) {
            let x = t - mean;
            let residual = (y - (intercept + slope * x)).abs();
            let w = if iter == 0 || residual <= 7. { 1. } else { 7. / residual };
            sw += w;
            sx += w * x;
            sy += w * y;
            sxx += w * (x * x);
            sxy += w * (x * y);
        }
        let det = sw * sxx - sx * sx;
        assert!(det > 0.);
        let a = (sy * sxx - sx * sxy) / det;
        let b = (sw * sxy - sx * sy) / det;
        if iter > 0 && (a - intercept).abs().max((b - slope).abs()) <= 1e-8 {
            return Ok(Column::new("slope".into(), [b]));
        }
        (intercept, slope) = (a, b);
    }
    panic!("Huber fit did not converge");
}

// Custom pipeline steps for operations not exposed by the R! grammar.
fn fit_groups(frame: Frame) -> PolarsResult<DataFrame> {
    let keys = frame.group_vars().to_vec();
    let slope = apply_multiple(
        huber_slope,
        [col("temperature"), col("sales")],
        |_, _| Ok(Field::new("slope".into(), DataType::Float64)),
        true,
    );
    frame
        .collect()?
        .lazy()
        .group_by(keys.iter().map(col).collect::<Vec<_>>())
        .agg([slope.alias("slope")])
        .sort(keys, Default::default())
        .collect()
}

fn left_join(frame: Frame, sites: &DataFrame) -> PolarsResult<DataFrame> {
    join_left(&frame.collect()?, sites, "site")
}

fn bind_rows(frame: Frame, extra: &DataFrame) -> PolarsResult<DataFrame> {
    frame.collect()?.vstack(extra)
}

fn relocate(frame: Frame) -> Frame {
    frame.relocate_before(["w"], "site")
}

fn emit(mut data: DataFrame, groups: Option<DataFrame>) -> PolarsResult<()> {
    CsvWriter::new(io::stdout())
        .with_separator(b'\t')
        .with_null_value("NA".into())
        .finish(&mut data)?;
    if let Some(groups) = groups {
        println!("\nsite\tbatch\t.rows");
        for i in 0..groups.height() {
            let rows = groups[2].list()?.get_as_series(i).unwrap();
            let ids: Vec<_> =
                rows.idx()?.into_no_null_iter().map(|r| (r + 1).to_string()).collect();
            println!(
                "{}\t{}\t{}",
                groups[0].str()?.get(i).unwrap(),
                groups[1].get(i)?,
                ids.join(",")
            );
        }
    }
    Ok(())
}

fn single(case: &str, mode: &str, path: &Path, reps: usize) -> PolarsResult<()> {
    let options = CsvReadOptions::default()
        .map_parse_options(|p| p.with_null_values(Some(NullValues::AllColumns(vec!["NA".into()]))));
    let mut d = read_csv_with(path, options)?.collect()?;
    let mut extra = DataFrame::empty();
    if case == "left_join" {
        d.with_column(Column::new("row_id".into(), (1..=d.height() as i64).collect::<Vec<_>>()))?;
        extra = df!("site" => (0..37).map(|i| format!("s{i:02}")).collect::<Vec<_>>(),
                    "region" => (0..37).map(|i| i % 5).collect::<Vec<_>>())?;
    } else if case == "bind_rows" {
        extra = d.head(Some(1000));
    }
    let query = || {
        let out = match case {
            "mutate" => R! { d |> mutate(total = x + y) |> collect() },
            "across" => R! {
                d |> group_by(site) |> summarise(across(c(x, y), sum)) |>
                    rename(x_sum = x, y_sum = y) |> collect()
            },
            "select" => R! { d |> select(y, site, x) |> collect() },
            "summarize" => R! { d |> summarise(total = sum(x)) |> collect() },
            "rename" => R! { d |> rename(station = site, score = y) |> collect() },
            "arrange" => R! { d |> arrange(x, y) |> collect() },
            "relocate" => R! { d |> relocate() |> collect() },
            "count" => R! { d |> count(site, batch, wt = w) |> collect() },
            "group_by" => {
                // Frame only records key names. Include actual sorted group memberships in the timer.
                let frame = R! { d |> group_by(site, batch) };
                let keys = frame.group_vars().to_vec();
                let data = frame.collect()?;
                let groups =
                    data.group_by_stable(&keys)?.groups()?.sort(keys, Default::default())?;
                return Ok((data, Some(groups)));
            }
            "left_join" => R! { d |> left_join(&extra) },
            "bind_rows" => R! { d |> bind_rows(&extra) },
            "species" => R! {
                d |> group_by(species) |>
                    summarise(rows = n(), height = mean(height, na_rm = true)) |>
                    filter(rows > 1) |> arrange(desc(rows), species) |> collect()
            },
            "hurricanes" => R! {
                d |> group_by(year, name) |>
                    summarise(peak = max(wind), low = min(pressure)) |>
                    filter(peak >= 96) |> arrange(year, desc(peak), name) |> collect()
            },
            "annual_peaks" => {
                let peaks = R! { d |> group_by(year) |> summarise(peak = max(wind)) |> collect() }?;
                let joined = d.inner_join(&peaks, ["year"], ["year"])?;
                R! {
                    joined |> filter(wind == peak) |> distinct(year, name, peak) |>
                        arrange(desc(peak), year, name) |> collect()
                }
            }
            "strong_winds" => R! {
                d |> rename(wind_kt = wind) |> filter(wind_kt >= 64) |>
                    select(year, name, wind_kt) |> collect()
            },
            "huber" => R! { d |> group_by(store) |> fit_groups() },
            _ => panic!("unknown case: {case}"),
        }?;
        Ok((out, None))
    };
    match mode {
        "verify" => {
            let (data, groups) = query()?;
            emit(data, groups)?;
        }
        "cold" => println!("{}", timed(query)?.0),
        "warm" => {
            query()?;
            for _ in 0..reps {
                println!("{}", timed(query)?.0);
            }
        }
        _ => panic!("unknown mode: {mode}"),
    }
    Ok(())
}

// Same Cartesian product and one-based IDs as paper/code/combinations.jl.
fn combination(d: &DataFrame, id: usize) -> PolarsResult<DataFrame> {
    let i = id - 1;
    let input = if i % 2 == 1 {
        R! { *d |> filter(x > 0) }
    } else {
        Frame::from(d)
    };
    macro_rules! by {
        ($key:ident) => {{
            let grouped = R! { input |> group_by($key) };
            let mut out = match (i / 4) % 3 {
                0 => R! { grouped |> summarise(score = sum(y)) },
                1 => R! { grouped |> summarise(score = min(y)) },
                _ => R! { grouped |> summarise(score = max(y)) },
            };
            if (i / 12) % 2 == 1 {
                out = R! { out |> filter($key > 50) };
            }
            if i >= 24 {
                R! { out |> arrange(score, $key) |> collect() }
            } else {
                R! { out |> arrange($key) |> collect() }
            }
        }};
    }
    if i % 4 < 2 { by!(site) } else { by!(zone) }
}

fn batch(mode: &str, dir: &Path, round: usize) -> PolarsResult<()> {
    let d = fread(dir.join("groups.csv"))?.collect()?;
    let order = fs::read_to_string(dir.join(format!("order-{round}.txt")))?;
    let ids: Vec<usize> = order.split_whitespace().map(|x| x.parse().unwrap()).collect();
    let expected = |id| fread(dir.join(format!("{id}.csv")))?.collect();
    if mode == "stable" {
        for id in ids {
            let query = || combination(&d, id);
            let reference = expected(id)?;
            assert_eq!(query()?, reference);
            for rep in 1..=11 {
                let (seconds, _) = timed(query)?;
                println!("{rep},{id},{}", seconds * 1000.);
            }
            assert_eq!(query()?, reference);
        }
    } else {
        let mut results = Vec::new();
        for pass in 1..=2 {
            for &id in &ids {
                let (seconds, table) = timed(|| combination(&d, id))?;
                results.push((pass, id, seconds, table));
            }
        }
        for (pass, id, seconds, table) in results {
            assert_eq!(table, expected(id)?);
            println!("{pass},{id},{}", seconds * 1000.);
        }
    }
    Ok(())
}

fn main() -> PolarsResult<()> {
    assert_eq!(env::var("POLARS_MAX_THREADS").as_deref(), Ok("1"));
    let args: Vec<_> = env::args().collect();
    let path = Path::new(&args[3]);
    let n = args[4].parse().unwrap();
    if args[1] == "batch" { batch(&args[2], path, n) } else { single(&args[1], &args[2], path, n) }
}
