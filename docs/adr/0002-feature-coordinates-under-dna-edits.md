# Transform feature coordinates deterministically under DNA edits

**Status:** Accepted — 2026-11-17. This ADR extends [ADR 0001](0001-feature-location-expressions.md):
expressions stay authoritative, and resolved spans are still only derived.

## Context

Before this decision, a record's DNA, topology and original import were all immutable; original imports
still are. This decision covers the operations that change DNA and its coordinates:
- stored set origin and reverse complement;
- set topology;
- Edit DNA (insert, delete, replace);
- paste with features, including a reverse-complement paste;
- accepting comparison discrepancies.

Each operation must say exactly what happens to every stored feature expression: `span`, `join`, `order`,
`complement`, `between`, partial `<`/`>` boundaries and unresolved or remote parts. It must also say what
happens to qualifiers whose meaning depends on the DNA (`/translation`, `/codon_start` and coordinate-bearing
qualifiers).

Binding constraints (SeqDeck's data-integrity rules and ADR 0001):
- Never silently discard, coerce or guess DNA or locations.
- Preserve compound order and strand.
- Never flatten raw or unresolved locations.
- Use zero-based half-open coordinates internally.
- Keep every content change a versioned commit.

## Decision summary

1. **Every operation is an exact edit script.** It is never a diff inferred after the fact. Features are transformed by a
   pure, deterministic function of (expression, edit script, explicit user choices). Edits are never
   reconstructed by aligning the old and new DNA.
2. **Equal-length substitutions never move or remove a feature.** Only content-derived qualifiers react.
3. **Insertions grow a feature only when they land strictly inside one of its segments** (or at a contiguous
   `join` junction). An insertion exactly at a feature boundary does **not** extend the feature by default. The
   review sheet offers a per-insertion "Extend" choice; there is no global preference.
4. **A length-changing replacement inside a segment grows or shrinks that segment** to cover the new bases, provided at least one
   original base of the segment survives. Partly overlapped segments are trimmed. Segments whose bases are all
   deleted or replaced disappear.
5. **Trimmed outer ends become partial** (`<` on a lower coordinate, `>` on an upper coordinate). A CDS whose 5′
   end is trimmed gets an adjusted `/codon_start`.
6. **A feature with no surviving local base or site is removed.** The review lists it, the previous version keeps it,
   and ⌘Z restores it exactly.
7. **SeqDeck never guesses.** A feature whose location, or coordinate-bearing qualifier, cannot be interpreted is
   **blocked** by any edit that would move it. The user must remove that feature or cancel the operation. The same
   applies to a translation-exception feature whose bases would change.
8. **`/translation` survives when the feature's traversed sequence and reading frame are unchanged.** That covers shifts,
   set origin, reverse complement and untouched features. Otherwise the old value is superseded into a note and a new
   one is derived where supported.
9. **Untouched locations keep their exact spelling.** Transformed locations get canonical text that parses back to
   the identical expression.
10. **One operation is one version.** ⌘Z appends an `undo` version that reproduces the earlier snapshot exactly. Undo is never a
    rewind and never an inverse transform.
11. **Destructive-looking operations need a review sheet before commit.** These are operations that remove, trim or block a feature, change a CDS
    translation, move the origin as a side effect, or drop circularity.

## Model

### Coordinates, bonds and primitives

A molecule of length `n` has bases `0..<n` and bonds `0...n`; bond `j` lies immediately before base `j`. On a
circular molecule bond `0` and bond `n` are the same molecular junction (the origin). The two values remain
distinct *edit positions*, because a caret before base 1 and a caret after base `n` put new text at
different coordinates. Display stays one-based: "after base 30" is bond 30.

Every DNA operation is a sequence of three primitives:

| Primitive | Meaning | Topology |
| --- | --- | --- |
| `Replace(a, b, S)` | Replace bases `[a, b)` (`0 ≤ a ≤ b ≤ n`) with IUPAC text `S`. Covers insertion (`a = b`), deletion (`S` empty), substitution (`S` as long as `b − a`) and length-changing replacement. | any |
| `Rotate(k)` | New base `i` = old base `(i + k) mod n` (set origin to old base `k`). | circular only |
| `ReverseComplement` | New base `i` = complement of old base `n − 1 − i`; every strand flips. | any |

Let `k = b − a` (replaced length) and `m = |S|` (inserted length). An operation on an origin-crossing region
`[a, n) ∪ [0, b)` of a circular molecule is defined as `Rotate(a)` followed by `Replace(0, k, S)`, unless
it is an equal-length substitution (see "Circular origin"). An Edit DNA session commits its primitives in
order. The feature transform is the sequential composition of the per-primitive transforms below, and the
stored edit script lets validators replay the DNA exactly.

### Feature-level terms

- **Segment:** one local `span` leaf. A `between` leaf is a **site**. An `unresolved` leaf is opaque.
- **Traversal:** the biological reading order given by `FeatureLocation.segments`, including the reversal by
  `complement`. A feature's **outer ends** are the first base of its first traversal element and the last base
  of its last element. Every other segment end is a **junction end**.
- **Contiguous junction:** two consecutive children of a `join` (never an `order`) that are
  molecularly adjacent on the same strand. Either one ends at bond `p` and the next starts at bond `p`, or
  on a circular molecule one ends at `n` and the next starts at `0`, with no partial marker at the junction. The
  INSDC definition of `join` ("joined, placed end-to-end, to form one contiguous sequence") makes such a junction
  interior to the feature. `order` "implies nothing about the reasonableness of joining" its elements, so its junctions are never
  interior.
- **Origin artefact:** a contiguous junction at the circular origin (`…..n` followed by `1..…`). The importer
  already creates these when it normalizes descending circular ranges.

## Rules for one segment `[s, e)` under `Replace(a, b, S)`

**Substitution (`m = k ≥ 1`):** no coordinate changes anywhere, on any topology, including across the
origin. Only qualifiers react (see "Qualifiers and CDS consequences").

**Insertion (`k = 0`, bond `a`):**

| Case | Result |
| --- | --- |
| `e ≤ a` | unchanged |
| `s ≥ a` | shifted by `+m` (so `s = a`, a boundary, is shifted, not extended) |
| `s < a < e` | grows to `[s, e + m)` |
| `a` is a contiguous junction of this feature (takes precedence over the rows above) | the inserted bases join the feature. They attach to the segment ending at `a` if one exists in linear coordinates, otherwise to the segment starting at `a`. |
| boundary with the user's explicit "Extend" choice | `[s, e + m)` when `e = a`; `[a, e + m)` when `s = a` (5′ `/codon_start` adjusted, see below) |

**Length-changing replacement or deletion (`k ≥ 1`, `m ≠ k`):** checked in this order.

| Case | Result | Trimmed boundary |
| --- | --- | --- |
| `e ≤ a` | unchanged | — |
| `s ≥ b` | shifted by `m − k` | — |
| `s ≤ a`, `b ≤ e`, not (`s = a` and `e = b`) | `[s, e + m − k)`: the segment keeps its surviving bases and covers the new text | when `m = 0`, a flush end (`s = a` or `e = b`) is trimmed |
| `a ≤ s`, `e ≤ b` | segment removed (all its bases are deleted or replaced) | neighbour junction ends, see below |
| `s < a < e < b` | `[s, a)` (new text is not absorbed: its alignment to the old tail is unknown) | upper |
| `a < s < b < e` | `[a + m, e + m − k)` | lower |

These six cases are exhaustive for `s < e`, `a < b`. A deletion of every base of the molecule is refused,
because a record keeps at least one base (v1 constraint); Trash is the way to discard a record.

## Compound expressions

- **Structure is preserved.** Each leaf is transformed in place. `complement`, `join` and `order` nodes keep
  their order, nesting and strand. Gaps between `join`/`order` children are just DNA between segments: an
  edit inside a gap shifts later children and lengthens or shortens the intron. It never extends a segment.
- **Removed children.** A removed segment or site leaves its compound node. When a removed child was at an
  outer end, the neighbouring junction end becomes an outer end and counts as trimmed (so it becomes partial).
  A removed interior child adds no partial marker.
- **Normalization.** Applied only to transformed features. Each step preserves the ordered, stranded base traversal and the
  between-sites exactly.
  - **N1:** a `join`/`order` left with one child becomes that child.
  - **N2:** a `join` nested directly inside a `join` is spliced into its parent (concatenation is associative). Rotation can create this nesting.
  - **N3:** two consecutive `join` children that formed an origin artefact merge into one segment once the
    junction is no longer at the origin. This makes `Rotate` exactly invertible. Within one operation, a junction
    that the operation itself moved to the origin is not an artefact (see the normalization identity limit).
  - **N4:** a `join` of two or more children that are all `complement(…)` is written `complement(join(…))`, with the
    inner children reversed. This is the GenBank-conventional form.
  - **N5:** `complement(complement(X))` becomes `X`.

  No other merging happens. For example, `join(1..4,5..9)` produced by deleting an intron stays a two-part join, because
  the junction position is information.
- **No join/order mixing introduced.** The INSDC table disallows combining `join` and `order` in one location. A
  transform that would have to put a split segment inside an `order` blocks that feature. An input that already mixes them is
  preserved as is.

## Between-base sites (`x^y`)

A site is a bond `j` (`between(l, r)` with `r = l + 1`, or the circular origin `(n − 1)^0`, bond 0 ≡ `n`).

- `Replace(a, b, S)` with `k ≥ 1`:
  - A bond strictly inside `(a, b)` is destroyed, and the site is removed.
  - Bond `a` maps to `a`, and bond `b` maps to `a + m`. The site survives and is flagged "flank changed" in the review.
  - Other bonds shift like bases.
- An insertion exactly at the site's bond splits it. The site stays attached to its **left** flanking base, so
  the new text is to its right. It is flagged, with no block. Its expression is often unchanged, and then its spelling is kept.
- `Rotate(k)` maps bond `j` to `(j − k) mod n`, so the site at old bond `k` becomes `n^1`.
- `ReverseComplement` maps bond `j` to `n − j`, so `30^31` becomes `70^71` when `n = 100`. The origin site stays at the origin.

## Partial markers

INSDC defines `<345..500` as a feature that "begins at some base previous to the first base specified (which
need not be contained in the presented sequence)". After an edit removes a feature's first or last bases, the
feature's true end is no longer in the presented sequence. Therefore:

- **Trim rule:** a boundary that loses old feature bases and is an outer end of the resulting feature becomes
  partial. Lower-coordinate boundaries get `<`, and upper-coordinate boundaries get `>`, regardless of strand. On `complement(…)` the
  lower coordinate is the 3′ end, which INSDC spells the same way.
- Junction ends never gain markers.
- Existing markers on surviving boundaries are kept.
- An absorbing replacement (`s ≤ a < b ≤ e`, `m > 0`) is not a trim, because the feature still starts or ends on new bases put in place of old ones.
- Rotation splits create exact (non-partial) junction ends. Reverse complement swaps lower and upper markers
  with the mirror image.

## Unresolved and remote parts; blocked features

`FeatureLocation.unresolved(text)` leaves are classified syntactically, erring toward blocking:

- **Remote:** text matching `^[A-Za-z][A-Za-z0-9_]*(\.[0-9]+)?:` (an `accession.version:location`). Its
  coordinates belong to another entry, so local operations never change it. Its text and position in the
  expression are preserved. Under reverse complement it obeys the structural rule below.
- **Local but uninterpretable:** everything else, such as `one-of(…)`, legacy `3.9`, `(3.9)..10` and `gap()`. It cannot be
  placed, so any operation that changes an existing base index **blocks** the feature. Only appending after the
  last base of a non-circular molecule, an equal-length substitution (which moves nothing; decision 2, row S1) and
  set topology leave it untouched. A substitution still blocks such a feature when it carries `/translation` or a
  translation exception, because whether its bases changed cannot be established.

A **blocked** feature cannot be transformed without guessing. The review sheet requires **Remove feature**
(per feature or for all blocked) or **Cancel**. A blocked feature is never kept with stale coordinates. Blocking also covers:
- a coordinate-bearing qualifier that the bounded grammar below cannot parse;
- a translation-exception feature whose traversed bases change or whose segments are split, trimmed or extended;
- an `order` that would need an internal `join`.

If no local segment or site survives, a feature is removed even when remote parts remain. A purely remote
annotation has no meaning on this record.

## Circular origin

- **Insertion at the origin:** bond `0` puts text before base 1, and bond `n` appends after base `n`. An origin-artefact
  feature such as `join(91..100,1..10)` absorbs the text either way, because the origin is a contiguous junction. Bond 0 extends `1..10`, and
  bond `n` extends `91..100`. Plain features follow the boundary rule.
- **Length-changing edits across the origin:** `Rotate(a)` then `Replace(0, k, S)`. The origin moves to the start
  of the new text, or for a deletion to the first base after the deleted region. The review says so, and
  Set Origin can move it back afterwards. **Equal-length substitutions across the origin keep the origin**,
  because nothing moves.
- **Set origin (`Rotate(k)`):** circular records only (unknown topology must be declared circular first).
  - Each segment maps by `(i − k) mod n`. A segment straddling `k` splits into `join(tail..n, 1..head)` in
    traversal order, or the complement equivalent.
  - Origin artefacts that no longer straddle merge (N3).
  - Within one operation, `Rotate(k)` followed by `Rotate(n − k)` returns identical expressions for canonical
    inputs. As two separate versions it preserves traversal (see the normalization identity limit below). `k = 0`
    is a no-op, so no version is created.
- **Set topology:** never changes coordinates.
  - Circular → linear or unknown keeps origin-crossing joins unchanged and warns that they now read as joins of
    the two ends. That remains a valid INSDC `join`.
  - Circular → linear or unknown blocks an origin site `n^1`, because INSDC allows that site only on circular molecules.
  - Any → circular changes nothing.

## Reverse complement of the molecule

The traversal of every feature is preserved; only coordinates and strands change. Define `mirror([s, e)) =
[n − e, n − s)` (swapping the lower and upper partial markers), and transforms `T` (the feature as written) and `R` (inside a
`complement`):

| Node | `T(node)` | `R(node)` |
| --- | --- | --- |
| span | `complement(mirror(span))` | `mirror(span)` |
| between `j` | between `n − j` | between `n − j` |
| `join/order(c₁…cₖ)` | `join/order(T(c₁)…T(cₖ))` | `join/order(R(cₖ)…R(c₁))` |
| `complement(X)` | `R(X)` | `T(X)` |
| remote | unchanged | `complement(remote)` |
| local unresolved | blocked | blocked |

N4 and N5 then normalize the result. Applying the operation twice preserves traversal, sites, partial flags and
`join`/`order` semantics; identical expression trees have the normalization limits below.

**Normalization identity limit (implementation clarification, 2026-11-17).** The rules above
do not establish expression-tree identity for every canonical input.
- *Origin junctions.* An expression carries no history. A contiguous `join` junction stored at the origin is
  therefore an origin artefact when an operation begins, however it got there, and N3 merges it once a rotation
  moves it away. Within one operation the history is known. A junction that the operation itself moved to the
  origin is not treated as an artefact and keeps its position ("No other merging happens"). That covers an
  authored junction at the rotation point, or one made by deleting an intron across the origin. Junctions made
  by rotation splits in the same operation stay artefacts and merge back. So `Rotate(4)` then `Rotate(96)` in one
  operation returns `join(1..4,5..9)` exactly. As two separate Set Origin versions, the second merges it to `1..9`
  (the outcome carries the merged-at-origin effect), and ⌘Z restores the earlier version exactly.
- *Distributed complements.* The T/R table distributes a `complement` over its children, and N4 factors it back
  out only of a `join` whose children are all `complement(…)`. A complement over an `order`, or over a join with a
  strandless site, therefore comes back distributed after two reverse complements:
  `complement(order(10..20,30..40))` becomes `order(complement(30..40),complement(10..20))`, and
  `complement(join(10..20,25^26))` becomes `join(25^26,complement(10..20))`.

These are consequences of the approved normalization and T/R rules, not different base-coordinate policies. Algebra
checks require identical expressions where those rules permit it, and otherwise identical ordered, stranded
traversal, sites and partial boundaries. Undo remains exact because it reproduces a snapshot, never an inverse
transform.

## Qualifiers and CDS consequences

- **`/translation`:** compare the feature's traversed DNA string and its `/codon_start`/`/transl_table` before
  and after.
  - If both are unchanged (shift, set origin, reverse complement, edits elsewhere), every `/translation`
    is kept as is.
  - Otherwise the existing values are superseded into `/note="SeqDeck previous /translation (superseded annotation): …"`.
    Annotation edits use the same wording. A new value is derived only when `Translation.evaluate` supports it.
  - This criterion replaces `reconcile`'s "location changed ⇒ biology changed" test for DNA operations. A pure shift
    must not supersede a valid translation, and a substitution under an unchanged location must.
- **`/codon_start`:** INSDC defines it relative to the feature's first base.
  - If the biological 5′ end loses `t` bases (trimmed, or whole 5′ parts removed), `c ← ((c − 1 − t) mod 3) + 1`. This keeps the remaining
    codons in register.
  - An explicit 5′ extension by `t` uses `((c − 1 + t) mod 3) + 1`.
  - An absorbing replacement does not change it. Internal indels never change it: their frameshift is real and is reported.
  - A feature with more than one `/codon_start` whose 5′ end moves is blocked.
- **Coordinate-bearing qualifiers:** `/transl_except=(pos:L,aa:…)`, `/anticodon=(pos:L,aa:…,seq:…)`,
  `/rpt_unit_range=L` and `/tag_peptide=L`.
  - `L` is parsed with `LocationParser`, transformed by the same rules and rewritten in canonical text, with every other character of the value preserved.
  - If `L` loses or gains bases, or cannot be parsed, the feature is blocked.
  - Untouched qualifiers keep their raw text.
- **Translation exceptions:** these are features carrying `/transl_except`, `/exception` or `/ribosomal_slippage`.
  - They may be shifted, rotated and reverse-complemented, and their coordinate qualifiers move with them.
  - Any change to their traversed bases or segment extents blocks them. This matches the annotation editor, which refuses
    location, type, frame and genetic-code changes to these features.
- **Everything else is preserved:** other qualifiers, the type, the label and ordinal order (except renumbering after removals).
- **Provenance:** a transformed feature's provenance gains `; edited in SeqDeck` once, as for annotation edits. The
  version's operation record holds the details.
- **Reported in the review:** CDS consequences are display-only and do not change what is stored:
  - frameshift ±1/±2;
  - premature or lost stop;
  - changed initiation codon;
  - protein length before → after.

## Features that would vanish

**Decision:** remove them, and list them in the review under "Removed".
- The predecessor version retains them byte for byte.
- ⌘Z (an undo version) restores them with their original UUIDs and spelling.
- History diffs list them as removed.

**Rationale:** a location with no bases cannot be represented. Keeping an orphan would need an invented or
unresolved location, which ADR 0001 forbids. Refusing the edit would make ordinary insert replacement impossible. Removal is
visible, versioned and undoable, so it is not silent. SnapGene and Benchling are believed to behave the same way for fully deleted
features (see Alternatives).

## Raw-location spelling

- **Untouched:** an untouched feature keeps its exact `rawLocation` bytes, even though the record length changed. "Untouched" means its
  `FeatureLocation` compares equal after the transform and no coordinate-bearing qualifier changed.
- **Transformed:** a transformed feature gets canonical text with no whitespace:
  - spans are `s+1..e`, with `<` and `>` prefixes for partial ends;
  - an exact single base is `s+1`, and a partial single base is `<7..7`, `7..>7` or `<7..>7`;
  - sites are `l+1^r+1`;
  - operators are `complement(…)`, `join(…,…)` and `order(…,…)`;
  - remote leaves are written verbatim.

  The repository invariant `LocationParser.parse(rawLocation, length) == location` holds for every output.
- **Original import:** the original import spelling remains in the immutable source bytes.

## Paste with features

- **Region:**
  - The source is one contiguous region of a source record version, which may cross that record's origin.
  - Feature-carrying paste refuses multi-range selections.
  - The source features are first expressed in fragment coordinates `0..<L`. A rotation is applied for origin-crossing regions.
- **Reverse-complement paste** applies `T` to the fragment's features before insertion.
- **Target:** the paste is `Replace(a, b, fragment)` on the target.
  - Target features follow the rules above. In the plasmid case, old insert features inside the replaced region are removed, and flanking features are trimmed.
  - Carried features are offset by `a` and appended after the target's features, in source order.
- **Which features are carried:**
  - **By default, only features entirely inside the region** (every local segment and site). This is Biopython's
    `SeqRecord` slicing rule.
  - Partly overlapping features are listed as "not carried". An opt-in "Include clipped (partial)" applies the trim rule to them.
  - `source` features are excluded unless explicitly included.
  - Features that would be blocked are listed and not carried.
- **Identity and provenance:**
  - Each carried feature gets a **new UUID**. `features.id` is a global primary key, and a copy is a distinct annotation.
  - Provenance reads `Pasted in SeqDeck from record <UUID>, version <UUID>, feature <UUID>`. The version's operation record keeps the
    full new → source ID map and the source content SHA-256.
  - Qualifiers are copied with their raw text. `/translation` is kept when the traversal is unchanged (contained, or reverse complement), and superseded when clipped.
- **Plain paste** in Edit DNA carries no features. It accepts IUPAC letters only.
  - Whitespace and digits (GenBank line numbers) are removed, and the counts are shown.
  - Case is uppercased.
  - `U`, gaps, `*` and any other character are refused, with their positions. Nothing is coerced.

## Accept change from a comparison

The comparison stays a read-only analysis until the user stages changes. Accepting applies reference edits under the rules above.

- **Edit for each event:**
  - A substitution run becomes an equal-length `Replace`, so no feature moves.
  - A reference-only run becomes a deletion.
  - A query-only run becomes an insertion at its `referenceBoundary`. Boundary 0 on a circle means bond 0.
- **Canonical indels:** each indel is left-normalized within the reference before grouping and applying, without
  crossing the origin. Equivalent placements in a homopolymer or repeat therefore become one change, applied at its leftmost position.
- **Never accepted:**
  - a change that writes an ambiguous query base. An ambiguous *reference* base may be replaced by a definite read base;
  - a change from a query with a non-unique placement (`alternativePlacements > 0`);
  - a change whose region crosses a circular origin (use Set Origin first).
  Search-limited placements may be accepted with their warning shown.
- **Aggregation across reads:**
  - Each canonical change records:
    - **support:** reads containing exactly that change;
    - **coverage:** reads spanning it, including a flanking base for insertions;
    - **contradiction:** covering reads that show the reference allele.
  - Ambiguous read bases neither support nor contradict.
  - Overlapping alternative changes are a **conflict**. At most one of them can be staged, and none is staged automatically.
- **Apply:**
  - Staged changes must not overlap. They are applied right to left as one `accept_changes` version.
  - The operation record lists each change and its evidence:
    - reference interval, old bases and new bases;
    - supporting reads: name, source and checksums, orientation and query coordinates;
    - the support, coverage and contradiction counts;
    - the engine settings.
  - The comparison then reruns automatically against the new version.
- **No verification status is created.** Agreement with reads is an analysis result, not certification.

The following clarify how the approved rules above are applied. They change no approved decision.

**One replacement per mixed block (implementation clarification, 2026-11-17).** A read's run of unpaired
columns first loses the bases it shares with the reference at either end. If deleted and inserted bases both
remain, with different lengths, the run is **one** length-changing `Replace`, not a deletion and a separate
insertion; with equal lengths it is per-base substitutions. The replacement then follows the segment rules
(it is absorbed when it lies inside one segment). Only indels are left-normalized.

**Changes at the circular origin (implementation clarification, 2026-11-17).** Substitutions are aggregated per
base, so adjacent substitutions either side of the origin are separate changes and may be accepted: they
move nothing and cross nothing. A length-changing change spanning the origin is refused. So is an indel
that could slide across the origin, or an insertion that could slide to bond `n`: which side of bond 0 it
belongs on is undetermined. An insertion at bond 0 that cannot slide across the origin is accepted and puts
its bases before base 1.

**Coverage of an insertion (implementation clarification, 2026-11-17).** Coverage is judged over a change's
whole equivalence window. A read covers an insertion, or a length-changing replacement, only when it also
spans **both** flanking bases of that window, not just one. A whole-sequence read covers the ends of a linear
molecule; a partial read never does. A change that none of its supporting reads covers cannot be accepted.

**Placement of an indel on a record (implementation clarification, 2026-11-17).** Normalization and
aggregation are unchanged: reads are grouped by the leftmost (canonical) placement. Every placement in the
equivalence window gives identical DNA, but the leftmost one can fall on a feature boundary that the change
does not biologically touch. For example, deleting one `A` from a feature spanning exactly `AAAA` at its
first base would trim the feature's 5′ end and mark it partial. So, when changes are staged against the
record, each indel is applied as follows:
- The **canonical placement is kept unless it lands on a feature boundary**. In that case the **leftmost placement that
  lands on none** is used. If every placement lands on one, the canonical placement is kept.
- A placement **lands on a boundary** when the segment and site rules above, applied to one feature's location
  alone, would remove the feature, trim it, remove one of its parts, or change a site's flank. For an
  insertion, it also lands on one when the bases would sit at a feature edge where only an Extend choice could include them.
- The candidates are reached from the canonical placement one base at a time, **never passing another staged change**,
  so the combined DNA and the order of the edit script are unchanged.

So the `AAAA` feature loses an interior `A` and shrinks without a partial marker. An `A` inserted into it lands
strictly inside and grows it (decision 3). A dinucleotide repeat behaves the same way: an `AC` unit is
deleted instead of a `CA` unit at the edge. Substitutions and replacements have only one placement.

The operation record stores the applied placement, which is the script's, together with the canonical one
and the window. Validation requires both placements to lie in the window, and the canonical changes to give
exactly the same DNA. Edit DNA is not affected: its edits are placed by the user and never normalized, so the
engine applies them where they were typed.

## Versions, provenance and undo

- **One operation, one version.** Operations append exactly one version: `set_origin`, `reverse_complement`, `set_topology`, `dna_edit` (a whole committed Edit DNA session), `paste` and
  `accept_changes`. An exact no-op appends nothing.
- **Operation record.** Each such version has an immutable operation record (the edit script, user
  choices, removed or blocked feature IDs, paste sources and accept-change evidence). Validators replay its DNA
  primitives against the predecessor's DNA and require the stored DNA. [The architecture notes](../architecture.md) describe
  the operation records and this validation.
- **Feature identity:** transformed features keep their UUIDs, because they are the same logical feature.
- **Edit DNA is a draft.** Typing, deleting and pasting in Edit DNA mode change an in-memory draft that has its own
  native-style undo. The draft shows the live feature transform. **Commit** creates one `dna_edit` version, and Cancel
  discards the draft (with a confirmation when it is not empty).
- **⌘Z after a commit appends an `undo` version.** Its content equals the pre-operation snapshot exactly: DNA, topology, features
  with their UUIDs, raw spellings, ordinals and qualifiers, and notes. ⇧⌘Z appends `redo` with the post-operation snapshot. These versions record the version they undo or redo.
- **Undo is snapshot-based, never an inverse transform.** Transforms can be lossy (removals, trims); snapshots are exact.
- **The undo stack is shared.** It is per record and per repository session, and it now holds full content transitions, so DNA, topology,
  notes and annotation operations share one LIFO stack. Every window showing the record shares it.
- **Undo fails closed.** It is invalidated by external writes, any restore and Trash, and it refuses if the head moved.
  History → Restore remains the non-LIFO route (`restore` kind).

## Review before committing

A review sheet is **mandatory** when the operation would do any of the following:
- remove, trim or block a feature;
- change any `/translation` or CDS frame;
- move the origin as a side effect;
- change topology from circular;
- carry features (paste);
- apply accepted changes.

The engine reports whether an operation requires the review (`EditPlan.needsReview`). The app shows the review before
every DNA operation it commits (Edit DNA, Set Origin, Reverse Complement, Set Topology, paste with features and
accepted changes), even when none of the conditions above applies, as for a Set Origin that only splits features.

The sheet shows:
- **The operation**, in one-based terms. For example: "Replace 1,001–1,500 (500 bp) with 1,200 bp from contig7
  101–1,300, reverse complement". It also shows the length before → after, and the origin change if there is one.
- **Features by outcome**, each with its type, label and old → new location:
  - **Removed:** all bases deleted or replaced.
  - **Blocked:** Remove or Cancel is required.
  - **Trimmed:** now partial.
  - **Grown or contains new bases.**
  - **Split at the origin.**
  - **Flank changed:** sites.
  - **Shifted only:** a count, collapsed.
  - **Carried, and not carried with the reason** (paste).
- **CDS consequences** for each affected CDS: translation superseded or kept, frameshift, stops and protein length.
- **Choices:**
  - "Extend *feature* to include inserted bases", for features abutting an insertion. Off by default.
  - Include clipped features and `source`, for paste. Off by default.
  - Remove for blocked features.
  The sheet recomputes on every toggle with the same pure function that the repository runs at commit.

## Worked examples

**Plasmid insert replacement.** pVec is a circular 3,000 bp plasmid with these features:
- rep_origin `300..900`
- `complement(980..1000)` (M13 primer_bind)
- misc_feature "insert" `1001..1500`
- GFP CDS `1010..1480`
- misc_feature "cassette" `950..1550`
- AmpR CDS `2000..2800`

The source is contig7, a linear 2,000 bp record, copied at `101..1300` (1,200 bp). It contains:
- mCherry CDS `201..911`
- terminator `950..1000`
- primer_bind `1290..1320`, which lies partly outside the copy

The operation pastes that copy in place of pVec `1001..1500`. Here `a = 1000`, `k = 500` and `m = 1,200`, so the plasmid grows by 700 bp to 3,700 bp.

| Feature | Result | Why |
| --- | --- | --- |
| rep_origin `300..900` | unchanged, spelling kept | `e ≤ a` |
| `complement(980..1000)` | unchanged | ends exactly at `a`, so no extension |
| insert `1001..1500` | **removed** | all bases replaced (length-changing) |
| GFP `1010..1480` | **removed** | inside the replaced region |
| cassette `950..1550` | `950..2250` | region inside the segment; absorbs the new text |
| AmpR `2000..2800` | `2700..3500`, `/translation` kept | shift only |
| mCherry (carried) | `1101..1811`, new UUID, `/translation` kept | fully inside the copy, offset by 1000 |
| terminator (carried) | `1850..1900` | fully inside the copy |
| primer_bind `1290..1320` | not carried (listed); with the clipped opt-in it becomes `2190..>2200` | partly outside the copy |

With a reverse-complement paste, mCherry's fragment coordinates `101..811` mirror to `390..1100`, so it lands at `complement(1390..2100)`.

**Origin-crossing deletion.** A circular 100 bp record has features `join(91..100,1..10)` and `10..20`. The
operation deletes `96..5` (10 bp, crossing the origin), which is `Rotate(95)` then `Replace(0,10,"")`:
- The new base 1 is old base 6, and the length is 90.
- `10..20` becomes `5..15`.
- `join(91..100,1..10)` becomes `join(86..90,1..5)`. The deleted bases were at an interior junction, so no partial markers are added.

**5′ trim of a CDS.** CDS `41..60` with `/codon_start=1`; delete `41..50`. The result is `<41..50` with
`/codon_start=3`: the old codon boundary at offset 12 is now at offset 2. The CDS becomes `complement(41..60)` → `complement(<41..50)` when it is on the reverse strand. Its trimmed end is
then the 3′ end, so `/codon_start` stays the same.

**Accept change in a homopolymer.** The reference has CDS `11..40` and `AAAA` at `19..22`. A read lacks one `A`, wherever the
aligner placed the gap. The canonical deletion is base 19. The CDS becomes `11..39`, and the review reports a −1 frameshift
and the re-derived protein.

## Case table

The molecule is linear with 100 bp unless stated. Locations use one-based INSDC text; "bond 30" means after base 30.

| # | Location | Operation | Result |
| --- | --- | --- | --- |
| I1 | `10..20` | insert 5 at bond 30 | unchanged, spelling kept |
| I2 | `40..50` | insert 5 at bond 30 | `45..55` |
| I3 | `20..40` | insert 5 at bond 30 | `20..45` |
| I4 | `31..40` | insert 5 at bond 30 | `36..45`; with Extend `31..45` (CDS `/codon_start` +5 mod 3) |
| I5 | `21..30` | insert 5 at bond 30 | unchanged; with Extend `21..35` |
| I6 | `join(21..30,41..50)` | insert 5 at bond 30 | `join(21..30,46..55)` (intron +5) |
| I7 | `join(21..30,31..40)` | insert 5 at bond 30 | `join(21..35,36..45)` (contiguous junction) |
| I8 | `order(21..30,31..40)` | insert 5 at bond 30 | `order(21..30,36..45)` |
| I9 | `30^31` | insert 5 at bond 30 | `30^31` (left flank; flagged) |
| I10 | `40^41` | insert 5 at bond 30 | `45^46` |
| I11 | `complement(20..40)` | insert 5 at bond 30 | `complement(20..45)` |
| I12 | `<20..40` | insert 5 at bond 30 | `<20..45` |
| I13 | `(25.27)..40` | insert 5 at bond 30 | blocked |
| I14 | `join(10..20,J00194.1:100..202)` | insert 5 at bond 30 | unchanged, spelling kept |
| D1 | `60..70` | delete `41..50` | `50..60` |
| D2 | `30..60` | delete `41..50` | `30..50` (CDS: −1 frameshift reported) |
| D3 | `41..50` and `43..47` | delete `41..50` | removed |
| D4 | `35..45` | delete `41..50` | `35..>40` |
| D5 | `45..55` | delete `41..50` | `<41..45` |
| D6 | `41..60` | delete `41..50` | `<41..50` (CDS `/codon_start` 1 → 3) |
| D7 | `complement(41..60)` | delete `41..50` | `complement(<41..50)` (3′ trim; `/codon_start` same) |
| D8 | `join(30..45,48..60)` | delete `41..50` | `join(30..40,41..50)` (no merge, no markers) |
| D9 | `join(30..35,41..50,55..60)` | delete `41..50` | `join(30..35,45..50)` |
| D10 | `join(41..50,55..60)` | delete `41..50` | `<45..50` (N1; new outer end trimmed) |
| D11 | `order(30..35,41..50)` | delete `41..50` | `30..>35` |
| D12 | `45^46` / `40^41` / `50^51` | delete `41..50` | removed / `40^41` / `40^41` |
| R1 | `30..60` | replace `41..50` by 4 bp | `30..54` |
| R2 | `41..50` | replace `41..50` by 4 bp | removed |
| R3 | `41..60` | replace `41..50` by 4 bp | `41..54` (absorbing, no marker) |
| R4 | `30..50` | replace `41..50` by 4 bp | `30..44` |
| R5 | `35..45` | replace `41..50` by 4 bp | `35..>40` |
| R6 | `45..55` | replace `41..50` by 4 bp | `<45..49` |
| S1 | any, including `41..50` and `45^46` | substitute `41..50` (10 bp) | unchanged; overlapping CDS re-derived if its bases changed |
| O1 | `70..80` | circular, set origin at 61 | `10..20` |
| O2 | `50..70` | circular, set origin at 61 | `join(90..100,1..10)` |
| O3 | `complement(50..70)` | circular, set origin at 61 | `complement(join(90..100,1..10))` |
| O4 | `join(95..100,1..5)` | circular, set origin at 61 | `35..45` (N3 merge) |
| O5 | `60^61` | circular, set origin at 61 | `100^1` |
| O6 | `<50..70` | circular, set origin at 61 | `join(<90..100,1..10)` |
| O7 | `order(50..70,80..85)` | circular, set origin at 61 | blocked (would need a join inside order) |
| O8 | CDS `50..70` | circular, set origin at 61 | `/translation`, `/codon_start` kept |
| C1 | `10..20` | reverse complement | `complement(81..91)` |
| C2 | `complement(join(10..20,30..40))` | reverse complement | `join(61..71,81..91)` |
| C3 | `<10..20` | reverse complement | `complement(81..>91)` |
| C4 | `30^31` | reverse complement | `70^71` |
| C5 | circular `join(95..100,1..5)` | reverse complement | `complement(join(96..100,1..6))` |
| C6 | `join(10..20,J00194.1:100..202)` | reverse complement | `join(complement(81..91),J00194.1:100..202)` |
| C7 | `order(10..20,30..40)` | reverse complement | `order(complement(81..91),complement(61..71))` |
| X1 | circular `join(91..100,1..10)` | insert 5 at bond 0 | `join(96..105,1..15)` |
| X2 | circular `join(91..100,1..10)` | insert 5 at bond 100 | `join(91..105,1..10)` |
| X3 | circular `10..20` | delete `96..5` (crossing) | `5..15`; length 90, new base 1 = old 6 |
| X4 | circular `10..20` | replace `96..5` by 4 bp | `9..19`; new bases are `1..4` |
| X5 | circular, any | substitute `96..5` | unchanged; origin unchanged |
| T1 | circular `join(91..100,1..10)` | set linear | unchanged (warned) |
| T2 | circular `100^1` | set linear | blocked |

## Tests that establish this policy

The engine is a pure `SeqDeckCore` function (`FeatureTransform`), tested directly, without the UI or a database. Repository
tests then cover commits, undo and history validation.

1. **Case table:** a table-driven unit test containing every row above, checking the expression, the text and the partial flags.
2. **Per-base oracle (property):**
   - Represent the molecule as an array of tagged bases: an old index or an inserted ID, and a strand.
   - Apply primitives by naive array splice, rotation and reversal.
   - Restate the membership rules per base:
     - surviving bases stay in their segment;
     - inserted bases join a segment by the interior, junction and absorption rules;
     - substitution keeps the tags.
   - Regroup into segments and compare with the engine's `segments`, sites and partial flags.
   - Generators cover these shapes on linear and circular molecules of 1–64 bp:
     - spans, multi-part `join`/`order`, `complement`, mixed strand and origin artefacts;
     - sites, partial ends and remote parts.
   - The edits are random sequences of 1–12 operations, including origin-crossing ones. The RNG is seeded, and a
     failure reports the seed, the initial expression and the script up to the failing step.
   - A second, independently written per-base model repeats the comparison for every prefix of seeded scripts.
   - CDS `/codon_start` and coordinate-bearing qualifiers are covered by the case table and the translation tests
     below rather than by these generators.
3. **Invariants after every step:**
   - `validate(length:)` passes.
   - `parse(canonicalText) == expression`.
   - Untouched features are byte-identical, including `rawLocation`.
   - Normalization never changes the traversal or sites.
   - No transform introduces join/order mixing.
4. **Algebra:**
   - Within one operation, `Rotate(k)·Rotate(n − k)` is the identity and `Rotate(a)·Rotate(b)` equals
     `Rotate(a + b mod n)`, subject to the normalization identity limit above.
   - Reverse complement applied twice is the identity subject to the normalization identity limit above.
   - A substitution changes no location.
   - Insert then delete the same bases is the identity (default choices).
   - Non-overlapping edits commute (accept-change batches).
5. **Translation:**
   - Relocation-only operations keep the traversed DNA string and `/translation` identical.
   - Changed traversals supersede once and derive like `Translation.evaluate`.
   - `/codon_start` trims keep the downstream codon positions identical (checked codon by codon).
   - Exception features are blocked exactly when their bases or extents change.
6. **Paste:**
   - Only contained features are carried, with new UUIDs and the provenance map.
   - A reverse-complement paste equals reverse complement then paste.
   - Carried locations match an independent per-base map for seeded source regions, including origin-crossing
     regions and reverse-complement pastes.
7. **Accept change:**
   - Left-normalization is idempotent and agrees across reads with shifted gaps.
   - Indel placement on a record matches a brute-force oracle over every equivalent placement and never changes the DNA (implementation clarification, 2026-11-17).
   - Ambiguous query bases, non-unique placements, overlaps and origin crossings are refused.
   - Support, coverage and contradiction counts are tested on synthetic read sets.
   - A rerun after apply shows no remaining accepted discrepancies.
8. **Repository:**
   - Each operation appends exactly one version of the right kind with its operation record. A no-op appends none.
   - ⌘Z and ⇧⌘Z produce byte-identical snapshots, restoring UUIDs and spellings.
   - Stale baselines are refused, and failed publishes roll back (as in `RecordVersioningTests`).
   - Validators reject a tampered operation record or replay mismatch.
9. **Export:** a GenBank export after a DNA edit reimports with the edited DNA, its name and locus, and blank
   ACCESSION and VERSION; after Undo restores the imported DNA, the original identity returns.

## Alternatives considered

- **Diff-based projection** (align the old and new DNA, then map features): rejected. It is ambiguous in repeats,
  non-deterministic, costly, and discards the exact operation the user performed.
- **Always extending at boundaries, or a global preference:** rejected. Always extending claims bases for a feature without
  evidence, and moves CDS starts and stops. A global preference silently changes the results of identical edits. The per-insertion review choice is
  explicit and is recorded.
- **Splitting a feature around an interior insertion** (excluding the new bases): rejected as the default. It
  would invent introns the user never intended. The user can still exclude the bases afterwards with the segment editor.
- **Keeping vanished features as orphans,** or refusing such edits: rejected (see "Features that would vanish").
- **Exact boundaries after trims:** rejected. A 5′-trimmed CDS would then claim an initiation codon it no longer has,
  and `Translation.evaluate` would infer a false Met. The INSDC partial semantics fit a truncation.
- **Refusing origin-crossing length changes:** viable but stricter. The proposed rotation rule is exact and
  previewed, and Set Origin can restore any preferred numbering.
- **Undo by inverse transform:** rejected. It is lossy after removals and trims. Snapshots are exact.
- **SnapGene and Benchling.** The following is believed from documentation and general use, *not* verified:
  - Both shift features on insertion and deletion.
  - Both extend a feature when bases are inserted inside it.
  - Both remove features whose bases are fully deleted.
  - Both keep features intact across a new origin and flip them on reverse complement.
  - SnapGene's insert-fragment workflow carries the fragment's features.
  - **Unsure:** their exact boundary-insertion convention, whether either marks trimmed features as INSDC-partial, and how either
    adjusts `/codon_start`. Benchling's editor is believed not to model `<`/`>` partial ends.
  - This ADR therefore follows INSDC semantics rather than imitating either product.
- **Biopython** (reliable): `SeqRecord` slicing keeps only fully contained features with shifted locations. That is
  the default rule for paste carrying here.

## Consequences

- SeqDeckCore gains a pure location-transform engine, a canonical INSDC formatter, and a small grammar for
  coordinate-bearing qualifiers. `reconcile` needs a "traversal changed" notion for DNA operations.
- Schema v4 adds the new version kinds, the immutable operation records and replay validation. See
  [the architecture notes](../architecture.md).
- For a version made by a DNA operation, its operation record gives the exact coordinate map between it and its predecessor.
  Any nucleotide change still breaks DNA equivalence; no verification status is created.
- `RecordMetadata` (locus, definition, accession, version) and `original_header` are unchanged by DNA operations.
  A GenBank export of a record whose current DNA differs from the DNA it was imported with leaves ACCESSION and
  VERSION blank and names the original identity in a `Derived from` field of SeqDeck's structured comment, so an
  edited sequence never claims a public accession; once the DNA matches the import again, the original identity
  returns (`GenBankIdentity`).
- References:
  - [INSDC Feature Table Definition](https://www.insdc.org/submitting-standards/feature-table/): §3.4 location operators (`join`, `order`, `complement`, `^`, `<`/`>`, remote entries), plus
    the qualifiers `/codon_start`, `/transl_except`, `/anticodon`, `/rpt_unit_range` and `/tag_peptide`. These are paraphrased here; consult the original text.
  - [Biopython SeqRecord](https://biopython.org/docs/latest/api/Bio.SeqRecord.html).
