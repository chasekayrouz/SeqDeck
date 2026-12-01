# Synthetic circular regressions

Generated entirely from a deterministic 64-bit LCG (seed 20260929), with invented
annotations. No sequence or annotation is copied from laboratory input. These are
arbitrary test strings, not functional biological constructs.

Run `python3 scripts/regression-fixtures.py --check` to verify committed bytes;
omit `--check` to regenerate them. No external packages or network are required.

- `synthetic-circle.gb`: 10,883 bp circular reference, 39 invented regions and an
  origin marker using descending `10867..2`. Tests compare all 40 features and
  qualifiers with the explicit `join(10867..10883,1..2)` equivalent, including
  map coverage, retained source bytes, backup/restore, and atomic rejection for
  linear or unknown topology.
- `synthetic-deletion.gbk`: 10,837 bp reverse-complement query rotated at reference
  base 10867, with C→T substitutions at 2501 and 4249 and deletion 4405–4450.
  Both whole and partial comparison must yield one 46-base deletion and two
  substitutions, edit distance 48, affine cost 59, full reference coverage and
  repeatable columns. Distinct synthetic flanks delimit the deletion.

The Swift tests pin DNA/source checksums and verify coordinate/base accounting.
