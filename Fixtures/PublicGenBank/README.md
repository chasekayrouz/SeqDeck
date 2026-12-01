# Public GenBank interoperability corpus

Retrieved **2026-09-27**. These 14 small public plasmid-style records are interoperability test data. The 12 NCBI flat files came from EFetch (`db=nuccore&rettype=gb&retmode=text`); EFetch supplies no original filename, so each local filename is its accession/version with `.` changed to `_`. The two `cara/plasmid` files retain their upstream filenames. All files are committed byte-for-byte as retrieved.

| Local file | Source and record | Features |
| --- | --- | ---: |
| `CP174338_1.gb` | [NCBI CP174338.1](https://www.ncbi.nlm.nih.gov/nuccore/CP174338.1), circular origin-spanning joined CDS | 9 |
| `CP199606_1.gb` | [NCBI CP199606.1](https://www.ncbi.nlm.nih.gov/nuccore/CP199606.1), linear joined CDS | 27 |
| `FJ517647_1.gb` | [NCBI FJ517647.1](https://www.ncbi.nlm.nih.gov/nuccore/FJ517647.1), pBR322 expression vector | 6 |
| `J01749_1.gb` | [NCBI J01749.1](https://www.ncbi.nlm.nih.gov/nuccore/J01749.1), annotated pBR322 | 50 |
| `L09137_2.gb` | [NCBI L09137.2](https://www.ncbi.nlm.nih.gov/nuccore/L09137.2), pUC19c | 1 |
| `M77789_2.gb` | [NCBI M77789.2](https://www.ncbi.nlm.nih.gov/nuccore/M77789.2), pUC19 | 8 |
| `MN996867_1.gb` | [NCBI MN996867.1](https://www.ncbi.nlm.nih.gov/nuccore/MN996867.1), pcDNA3.1 | 2 |
| `OQ630424_1.gb` | [NCBI OQ630424.1](https://www.ncbi.nlm.nih.gov/nuccore/OQ630424.1), annotated pBluescript derivative | 19 |
| `X06403_1.gb` | [NCBI X06403.1](https://www.ncbi.nlm.nih.gov/nuccore/X06403.1), pACYC184 | 8 |
| `X52328_1.gb` | [NCBI X52328.1](https://www.ncbi.nlm.nih.gov/nuccore/X52328.1), pBluescript II SK(+) | 2 |
| `X67019_1.gb` | [NCBI X67019.1](https://www.ncbi.nlm.nih.gov/nuccore/X67019.1), linear pBR322-derived vector | 8 |
| `X81837_1.gb` | [NCBI X81837.1](https://www.ncbi.nlm.nih.gov/nuccore/X81837.1), pBAD24 | 20 |
| `pCMV-CAT-T7-SB100X.gb` | [cara/plasmid sample](https://github.com/cara/plasmid/blob/23a7f355742705912983d364523bac7f9b280f35/docs/samples/pCMV-CAT-T7-SB100X.gb) | 11 |
| `pT2-BN-SVPuro-CAG-EGFP.gb` | [cara/plasmid sample](https://github.com/cara/plasmid/blob/23a7f355742705912983d364523bac7f9b280f35/docs/samples/pT2-BN-SVPuro-CAG-EGFP.gb) | 28 |

NCBI [places no restriction](https://www.ncbi.nlm.nih.gov/genbank/about/) on GenBank data distribution but notes that submitters may claim rights in submitted content. The two GitHub samples are distributed in an [MIT-licensed repository](https://github.com/cara/plasmid/blob/23a7f355742705912983d364523bac7f9b280f35/LICENSE); its notice is retained in `cara-LICENSE`. No Addgene file is included.

`biopython-reference.json` is an offline oracle generated with Biopython 1.85 from these exact bytes. Run `python3 scripts/genbank-interop.py --check` in an isolated Python environment with Biopython 1.85, then `./scripts/swift.sh test --filter publicGenBank` to compare SeqDeck against it. `--refresh` rewrites the oracle only after fixture/version review. No normal Swift test requires Python or network access.

`.gitattributes` preserves these downloaded GenBank bytes without line-ending conversion
and exempts their upstream trailing whitespace from Git whitespace checks.
