# mda_pyasm: minimal MDA assembler (Python)

Stopgap assembler so firmware, verification and RTL work can use real binaries while SkalaV2 (C++) is being built.

## Files
| file | role |
|---|---|
| `mda_pyasm.py` | this assembler: encodes with `isa_gen.Isa.encode` (bit layouts come from `isa.yaml` only) and decodes every word again as a self-check |
| `test_mda_pyasm.py` | tests: the 27 yaml examples, pseudoinstructions, image shape, error cases, CLI |
| `mda_asm.py` (yours, unchanged) | parser, pseudoinstruction expansion, label resolution, range checks |
| `isa.yaml`, `isa_gen.py` (yours, unchanged) | the ISA |

Keep all five in one folder (or pass `--isa path/to/isa.yaml`; `isa_gen.py` must sit next to it). Needs PyYAML.

## Use
```
python3 mda_pyasm.py prog.s -o prog.json [--hex prog.hex] [--bin prog.bin] [--dmem prog.dmem] [--list prog.lst] [--isa isa.yaml]
python3 test_mda_pyasm.py [-v] [--isa isa.yaml]
```
Exit codes: 0 ok, 1 program error (nothing is written), 2 usage or internal failure.

## Output
- `prog.json`: `imem` (hex words), `dmem` (byte values), `entries` (halfword addresses), `labels` (code, halfword addresses),
  `data_labels` (byte addresses), `listing`, `isa_sha256`.
- `--bin`: instruction words low byte first (isa.yaml `byte_order: little`).
- The loader stream (WRITE_I / WRITE_D / ENTRY / GO, CRC-16) is not produced. That belongs to the host packer.

## Known limits (inherited from the checker, left as is on purpose)
- `.text` is code; `.data`, `.rodata` and `.bss` all share one data space starting at byte 0.
- `$jof` / `$joc` (far versions) are not implemented; use `jof` / `joc`.
- `waitev` ignores unknown `@` words; `flg` and `rpin` reject them.
- No relaxation. `$li` picks its size from the value, and a forward label always gets `lli`.
- A malformed line (missing operand) is reported with its line number, but the message is Python's, not a friendly one.
- Operand of `lw`/`sw` is the raw field value (address = rs1 + 4 * operand), as in the yaml example `lw r3, 3(r2)`.
