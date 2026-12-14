use polars::polars_utils::aliases::PlHashMap;
use std::mem::size_of;
use std::{panic, slice};

#[repr(C)]
struct Span {
    data: *const u8,
    len: usize,
}

fn valid_buffer<T>(data: *const T, len: usize) -> bool {
    !data.is_null() && data.is_aligned() && len <= isize::MAX as usize / size_of::<T>()
}

unsafe fn rank(spans: &[Span], codes: *mut i64, reps: *mut usize) -> Option<usize> {
    let mut dict = PlHashMap::default();
    let mut groups = Vec::new();

    for (row, span) in spans.iter().enumerate() {
        let key: &[u8] = if span.len == 0 {
            &[]
        } else if valid_buffer(span.data, span.len) {
            slice::from_raw_parts(span.data, span.len)
        } else {
            return None;
        };
        let id = if let Some(&id) = dict.get(key) {
            id
        } else {
            dict.try_reserve(1).ok()?;
            groups.try_reserve(1).ok()?;
            let id = groups.len();
            dict.insert(key, id);
            groups.push((key, row, id));
            id
        };
        codes.add(row).write(id as i64);
    }
    drop(dict);

    // Reuse the caller's output buffers: first remap dictionary IDs to ranks,
    // then replace that mapping with the representative rows for Julia.
    groups.sort_unstable_by_key(|&(key, _, _)| key);
    for (rank, &(_, _, id)) in groups.iter().enumerate() {
        reps.add(id).write(rank + 1);
    }
    let ranks = slice::from_raw_parts(reps, groups.len());
    for code in slice::from_raw_parts_mut(codes, spans.len()) {
        *code = ranks[*code as usize] as i64;
    }
    for (rank, &(_, row, _)) in groups.iter().enumerate() {
        reps.add(rank).write(row + 1);
    }
    Some(groups.len())
}

// Ranks and first representative rows are one-based and sorted by raw bytes.
// The caller supplies live arrays of length n and readable nonempty spans. The two
// output arrays may be uninitialized and must not overlap each other or the input.
#[no_mangle]
unsafe extern "C" fn dplyr_rank_strings(
    spans: *const Span,
    n: usize,
    codes: *mut i64,
    reps: *mut usize,
) -> usize {
    if n == 0 {
        return 0;
    }
    if !valid_buffer(spans, n) || !valid_buffer(codes, n) || !valid_buffer(reps, n) {
        return usize::MAX;
    }
    panic::catch_unwind(|| rank(slice::from_raw_parts(spans, n), codes, reps))
        .ok()
        .flatten()
        .unwrap_or(usize::MAX)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ptr;

    #[test]
    fn ranks_bytes_and_keeps_first_representative() {
        let duplicate = [0, 255];
        let prefix = b"a\0";
        let keys: &[&[u8]] = &[
            b"b",
            b"\0\xff",
            b"",
            b"\xff",
            prefix,
            &prefix[..1],
            &prefix[..1],
            &duplicate,
            b"\0",
            b"",
            b"b",
        ];
        let spans: Vec<_> = keys
            .iter()
            .map(|key| Span {
                data: if key.is_empty() { ptr::null() } else { key.as_ptr() },
                len: key.len(),
            })
            .collect();
        let (mut codes, mut reps) = ([0; 11], [0; 11]);
        let count = unsafe {
            dplyr_rank_strings(spans.as_ptr(), spans.len(), codes.as_mut_ptr(), reps.as_mut_ptr())
        };
        assert_eq!(count, 7);
        assert_eq!(codes, [6, 3, 1, 7, 5, 4, 4, 3, 2, 1, 6]);
        assert_eq!(reps, [3, 9, 2, 6, 5, 1, 4, 0, 0, 0, 0]);
    }

    #[test]
    fn accepts_empty_input_and_rejects_invalid_buffers() {
        let span = Span { data: ptr::null(), len: 1 };
        let (mut code, mut rep) = (0, 0);
        unsafe {
            assert_eq!(dplyr_rank_strings(ptr::null(), 0, ptr::null_mut(), ptr::null_mut()), 0);
            assert_eq!(dplyr_rank_strings(&span, usize::MAX, &mut code, &mut rep), usize::MAX);
            assert_eq!(dplyr_rank_strings(ptr::null(), 1, &mut code, &mut rep), usize::MAX);
            assert_eq!(dplyr_rank_strings(&span, 1, ptr::null_mut(), &mut rep), usize::MAX);
            assert_eq!(dplyr_rank_strings(&span, 1, &mut code, &mut rep), usize::MAX);
        }
        assert_eq!((code, rep), (0, 0));
    }
}
