# KSW2 global affine alignment

Unmodified `ksw2_gg.c`, `ksw2.h` and MIT `LICENSE.txt` from
https://github.com/lh3/ksw2 at commit
`289609bd9e5381a13b16239d0a7703f1ff03f9ca`.

Only the portable scalar global aligner is compiled. No SIMD dispatch, allocator
extension, runtime download or Python dependency. Swift adapter:
`Sources/SeqDeckCore/AffineAlignment.swift`. Edlib remains the fast placement seed and
unit-edit similarity gate. See `docs/comparison.md` for scoring and search limits.
