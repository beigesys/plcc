# CODESYS Compatibility Plan

Status: proposal. What is implemented is recorded in "Decided behaviours" below.

## Goal

Compile real-world PLC source. In practice that means CODESYS-flavoured ST, because
CODESYS is not one vendor's product — it is an OEM kernel rebranded by roughly 400
device manufacturers (WAGO, Festo, Lenze, Eaton, ifm, Bosch Rexroth, Schneider
SoMachine, ABB, Delta, …). Beckhoff TwinCAT rides broadly along with it. Supporting one
dialect reaches most of the ST anyone actually writes.

Siemens SCL is explicitly **not** a dialect of this — see Non-Goals. Rockwell Logix
5000 is supported, but as its own front end (`plcc-l5x`), not as a dialect flag of
this grammar — see "Rockwell Logix 5000" below and [l5x.md](l5x.md).

## The core design decision

**Parse the union. Diagnose the difference.**

One grammar accepts IEC 61131-3 *and* CODESYS extensions, always. Each extension
production carries a feature tag. Strict mode is a diagnostic pass *after* parsing, not
a second grammar.

```
error: PROPERTY is a CODESYS extension, not IEC 61131-3
  --> pump.st:14:5
   |
14 |     PROPERTY Level : REAL
   |     ^^^^^^^^
help: allowed by default; --std=iec61131-3 rejects it
```

This is what clang does with GNU extensions. The payoff:

- One parser, one test matrix. No dual-grammar maintenance.
- Strict mode becomes a **product feature** — "will this run on a non-CODESYS PLC?" is a
  question integrators genuinely have, and nothing else answers it well.
- Cheap now (one tag per production), genuinely painful to retrofit after forty
  productions exist and each has to be audited for standards provenance.

CODESYS is *not* a strict superset, so the flag cannot simply be deleted:

- IEC's `CONFIGURATION` / `RESOURCE` / `VAR_ACCESS` live in source; CODESYS keeps that in
  its device tree and largely rejects the source forms. The superset relation breaks in
  that direction.
- Overload resolution and implicit conversion rules do not match the standard's tables.
- Some constructs share syntax and differ in meaning (see Semantic Divergences).

### Two independent axes

Do not collapse these into one `--flavor`:

| Flag | Controls | Values |
|---|---|---|
| `--std` | what the front-end accepts / diagnoses | `codesys` (default), `iec61131-3` |
| `--profile` | what the back-end emits and links against | `freestanding`, `hosted`, `jit` |
| `--stdlib` | where standard FBs come from | `bundled-st`, `none`, `vendor` |

They are genuinely orthogonal: CODESYS syntax on bare-metal thumbv7em is a real
combination, as is strict IEC on a hosted sim. Welding them together forces a redesign
the first time a vendor wants one without the other.

Granular overrides (`-F fb-init`, `-F no-properties`) let a project adopt one extension
without buying the whole dialect.

## Blockers — these land first

Two confirmed defects make CODESYS work premature. Both were verified by execution, not
by reading.

### B1. FB member initializers are silently dropped (critical)

`compile_function_block` (`crates/plcc-codegen/src/compiler.rs:2943`) never reads
`decl.initializer` and never emits an `<fb>_init`. The program init path explicitly
skips FB instance fields:

```rust
// compiler.rs:2787
// Skip FB instance fields in init — they are zeroed which is fine
// (FB internal vars with initializers would need their own _init, but
// zero-init is correct default for IEC FBs)
```

The parenthetical is the bug describing itself. Zero-init is correct for *undeclared*
initial values; IEC requires declared ones to be applied. Measured: `VAR`, `VAR_INPUT`
and `VAR_OUTPUT` members all read back `0` regardless of source. `compile_class`
(`:3029`) has the same hole.

Impact is not theoretical — it breaks the repo's own demos. `pid_simple.st` has
`dt : REAL := 0.01`, which becomes `0.0`, so `(err - prev_err) / dt` yields infinity and
then NaN on the first scan; the output clamp cannot recover it because NaN comparisons
are false. `motor_control.st` has `overload_limit : REAL := 15.0` → `0.0`, latching a
spurious fault.

**`FB_Init` is meaningless until this works.** Two broken initialization paths is worse
than one.

### B2. Standard function blocks are unreachable (critical)

`plcc-runtime` implements and unit-tests all 11 standard FBs (TON, TOF, TP, CTU, CTD,
CTUD, R_TRIG, F_TRIG, SR, RS, RTC) in Rust. Nothing depends on it — not `plcc-codegen`,
not `plcc-cli`. The codegen declares exactly two families of external symbols: libm trig
(`compiler.rs:689`) and `plcc_print` (`compiler.rs:1207`). Nothing timer-related.

The failure mode is silent. A program declaring `t : TON;` compiles, links, and produces
`main_scan` as a **single `ret` instruction** — the entire body discarded, no undefined
symbols, no diagnostic.

**Resolution: `--stdlib bundled-st`.** Ship the standard FBs as ST source compiled
alongside the user program. One FB implementation model, LLVM sees through all of it, no
Rust ABI bridge on bare metal. `plcc-runtime` then narrows to what CLAUDE.md already says
it should be — the *interface* (time, I/O hooks, memory conventions), not the
implementation. It also makes vendor flavours fall out for free: swap the prelude.

Until then, an unresolved FB instance type must be a hard error, never silent deletion.

## Current state

Already present, reusable:

| | Lexer | Parser | Codegen |
|---|---|---|---|
| `CLASS` | ✓ | ✓ | `compile_class` :3029 |
| `METHOD` | ✓ | ✓ | `compile_method` :3095, `compile_method_call` :3482 |
| `INTERFACE` | ✓ | ✓ | **none** (0 refs to `InterfaceDecl`) |
| `EXTENDS` / `IMPLEMENTS` | ✓ | ✓ | partial |
| `ABSTRACT` / `FINAL` | ✓ | — | — |
| `PUBLIC` / `PRIVATE` | ✓ | — | — |
| `POINTER TO` | ✓ | ✓ `TypeSpecKind::Pointer` | `IecType::Pointer` exists |
| `REFERENCE TO` | ✓ | ✓ | — |

Absent entirely: `PROPERTY`, `THIS`, `SUPER`, `VAR_INST`.

The program-level `_init` machinery (`compile_program`, `:2776`–`:2806`) already does
exactly what FBs need. B1 is largely a matter of applying existing logic in a second
place and making it recursive, not inventing a mechanism.

## Phasing

### Phase 0 — unblock (prerequisite)

1. B1: emit `<fb>_init` / `<cls>_init`; recurse into nested FB fields from the parent's
   init; handle `VAR_GLOBAL` FB instances.
2. B2: decide `--stdlib bundled-st`; make unresolved FB types a hard error immediately,
   even before the prelude exists.
3. Regression tests with **non-zero** initializers. Every FB member initializer in
   `fb_execution.rs` is currently `:= 0`, which is indistinguishable from zeroing — the
   suite cannot catch B1 and did not.

### Phase 1 — lexical extensions (cheap, high value)

Both remaining OSCAT failures are one-line lexer fixes, each verified by execution:

- `FUNCTIONBLOCK` (no underscore) as an alias on the `FunctionBlock` token,
  `token.rs:38`. CODESYS 2.3 spelling; the same files still close with the standard
  `END_FUNCTION_BLOCK`. Clears 7 of 8 OSCAT failures — measured 8 → 1 on a patched crate
  across all 559 files.
- Widen `TodLiteral`, `token.rs:345`: make the seconds field optional (`TOD#12:00`) and
  add the long-form prefixes. Clears the 8th.

The `TodLiteral` fix also closes a genuine **conformance** gap, not just an extension:
plcc currently rejects the fully standard `TIME_OF_DAY#12:00:00` and `LTOD#`, because
only `TOD#` is in the regex. The sibling regexes have the same hole — `TimeLiteral`
accepts only `T#` (not `TIME#`/`LTIME#`), `DateLiteral` only `D#`, `DtLiteral` only
`DT#`. Fix them together.

### Phase 2 — FB lifecycle

`FB_Init` first, and note it is a *parser* change before it is a codegen one:
declaration-site argument lists (`inst : MyFB(depth := 5);`) do not exist in the grammar.

```
METHOD FB_Init : BOOL
VAR_INPUT
    bInitRetains : BOOL;   (* cold start vs retained state preserved *)
    bInCopyCode  : BOOL;   (* online change, not a genuine startup *)
END_VAR
```

Those two implicit parameters carry the real semantics and are easy to overlook. You
branch on `bInitRetains` to avoid clobbering retained state, and on `bInCopyCode` to know
you must *not* re-open that socket.

Defer `FB_Exit` and `FB_Reinit`. Both only earn their weight alongside `__NEW`/`__DELETE`
or online change, and `FB_Reinit` is unimplementable without a state-layout manifest.

### Phase 3 — OOP surface

`PROPERTY` with GET/SET, `THIS^`, `SUPER^`, access specifiers wired through to
name resolution, `VAR_INST`. Interface codegen (currently absent) belongs here.

### Phase 4 — memory and lifetime

`REFERENCE TO` semantics, `__NEW` / `__DELETE`, `__QUERYINTERFACE` / `__QUERYPOINTER` /
`__ISVALIDREF`, `PERSISTENT` as distinct from `RETAIN`, and the attribute pragmas
(`{attribute 'call_after_init'}`, `{attribute 'no_copy'}`).

`{attribute 'call_after_init'}` exists because `FB_Init` runs before declaration-site
initializers are applied — it is the hook for setup that needs to see the instance's own
initial values.

## Semantic divergences

These share syntax with the standard and differ in meaning, so no amount of parser
permissiveness resolves them. Each needs an explicit decision, and the decision needs to
be written down:

- `MOD` on negative operands
- integer overflow behaviour
- string index base
- division by zero
- overload resolution and implicit conversion tables
- direct-address units (`%IW1`) and task defaults — decided: CODESYS size-indexed
  addressing and a T#20ms `MainTask`; the full table is in
  [process-image.md](process-image.md#implementation-defined-choices)

**Default to CODESYS behaviour** — that is what real code expects — and maintain a table
in this document of each divergence, which way we went, and why. Strict mode should warn
where the two differ, since that is exactly the portability question strict mode exists
to answer.

## Decided behaviours

Each row is a place where behaviour was a choice. The rule: do what CODESYS (and
TwinCAT, which is CODESYS-based; Siemens SCL where relevant) does, provided it agrees
with IEC 61131-3 3rd edition. Every row has a regression test.

| Behaviour | Decision | Source | Test |
|---|---|---|---|
| Output binding `fb(Q => x)` | `x` receives the output **after** the call, with ordinary assignment conversion. Works on FB, FUNCTION and METHOD calls; targets may be any assignable location (`arr[i]`, `s.f`). FUNCTION/METHOD VAR_OUTPUTs are passed as a pointer to a caller temporary and start each call at their initial value. | IEC 61131-3 §6.6.1.4 (`=>` connects an output to a variable); CODESYS help, "Function" object: `fun(in1 := 1, in2 := 2, out1 => loc1, out2 => loc2);`. | `crates/plcc-codegen/tests/output_bindings.rs` |
| `NOT Q => x` | Accepted; `x := NOT Q`. | IEC 61131-3 3rd ed. Annex A, `param_assign ::= ['NOT'] variable_name '=>' variable`. | same |
| `=>` on a VAR_INPUT / VAR_IN_OUT / local, `:=` on a VAR_OUTPUT | Compile error. | CODESYS rejects assigning an output in a call; IEC defines `=>` only for outputs. | same |
| `F(a, o => x)` | Compile error: a call names all its arguments or none. A positional call (`F(a)`) leaves outputs unconnected. | CODESYS help, "Function" object: "You cannot mix explicit and implicit parameter assignments in function calls in CODESYS 3" ([link](https://content.helpme-codesys.com/en/CODESYS%20Development%20System/_cds_obj_function.html)). | same |
| Positional FB call `fb(1, 2)` | Binds the VAR_INPUT and VAR_IN_OUT parameters in declaration order (outputs are never bound positionally), exactly like a FUNCTION call. Fewer arguments than inputs is allowed — the rest keep their values, as in a formal call that omits them. More than there are inputs, or a mix of named and positional, is a compile error. | IEC 61131-3 3rd ed. Annex A: `param_assign ::= [variable_name ':='] expression \| ...` — the name is optional in any call. CODESYS accepts it: its compiler-error page [C0044](https://content.helpme-codesys.com/en/CODESYS%20Development%20System/_cds_error_c0044.html) ("Assignment to input missing for parameter … in call of …") shows `inst(1);` failing only because `FB` declares no input, and the correction is to declare `VAR_INPUT in : INT; END_VAR` — after which the positional call compiles. It rejects the mix (same rule as the row above). Previously the unnamed arguments were silently skipped. | `crates/plcc-codegen/tests/fb_positional_args.rs` |
| REAL/LREAL → integer (`REAL_TO_INT`, `LREAL_TO_UDINT`, … every integer and bit-string target, and implicit REAL → integer stores and arguments) | Round to nearest, **halves away from zero**: 2.5 → 3, -1.5 → -2, -2.5 → -3. `TRUNC` still truncates. One helper (`float_to_int`) lowers all of them. | CODESYS help, REAL_TO_<type>: "For 1 to 4 after the decimal point, the number is rounded down. For 5 to 9, the number is rounded up", example `REAL_TO_INT(-1.5)` = -2 ([link](https://content.helpme-codesys.com/en/CODESYS%20Development%20System/_cds_operator_real_to.html)). **Divergence:** IEC 61131-3 Table 22 requires round-to-nearest by reference to IEC 60559, which breaks ties to even (2.5 → 2; Siemens S7 does this too). We follow CODESYS/TwinCAT because that is what the code we compile was tested on; `llvm.roundeven` is the one-line switch for a strict mode. | `crates/plcc-codegen/tests/float_to_int.rs` |
| REAL/LREAL → integer out of range, NaN | **Saturate** to the target's range; NaN → 0 (`llvm.fptosi.sat` / `llvm.fptoui.sat`). `REAL_TO_INT(1.0E6)` = 32767, `REAL_TO_UDINT(-5.0)` = 0. Applies to every path through `float_to_int`, including TRUNC and REAL_TO_TIME. | **Deliberate choice, not CODESYS-derived.** CODESYS: "If the rounded value is outside of the integer value range, then an undefined, target system-dependent value is returned. An exception error is also possible then." (same page as above). IEC 61131-3 leaves it implementation-dependent. Saturation is defined on every LLVM target; the previous `fptosi` was poison, i.e. undefined behaviour under optimization. | `float_to_int.rs` (incl. an `-O3` JIT test) |
| TIME / date ⇄ number units | TIME and TIME_OF_DAY convert to and from numbers in **milliseconds** (TOD: since midnight); DATE and DATE_AND_TIME in **seconds since 1970-01-01**; LTIME, LTOD, LDATE, LDT in **nanoseconds**. Storage is i64 ns for all of them. `DT_TO_DATE` / `DT_TO_TOD` split at midnight (also for dates before 1970). Integer results truncate toward zero. `TIME()` is the time since start, whole milliseconds. | CODESYS: DATE/DT are "seconds since 1970-01-01" as a DWORD and TOD "milliseconds since 00:00" (help, "Data type: DATE_AND_TIME", "TIME_OF_DAY"); LTIME has ns resolution. IEC 61131-3 leaves the numeric representation implementation-dependent. OSCAT depends on exactly these units (`DT_TO_DWORD`, `TOD_TO_DWORD`, `DWORD_TO_DATE`). | `crates/plcc-codegen/tests/datetime_conversions.rs` |
| `X_TO_Y(v)` where `v` is not an X | `v` is first implicitly converted to X (so `DINT_TO_INT(r)` of a REAL rounds r to DINT), then X to Y. | IEC: a typed conversion function's input is typed X; CODESYS converts implicitly with a warning, as for any lossy conversion (row below). | same |
| Enumerators | `Idle`, `Mode#Idle` (IEC) and `Mode.Idle` (CODESYS) all work. A bare name must be unambiguous (or mean the same value in every enumeration that has it), otherwise it is an error asking for qualification; a variable of the same name wins over a bare enumerator. Unvalued enumerators are previous + 1, the first 0. The base type is the declared one (`TYPE C : DINT (..)`), INT by default. `{attribute 'qualified_only'}` is not enforced. | IEC 61131-3 §6.4.4.3 (typed enumerated values, `Type#Value`); CODESYS help "Enumerations": INT base by default, `E.Value` access, `qualified_only` attribute. | `crates/plcc-codegen/tests/enums_and_case.rs` |
| CASE labels | Any constant expression of the selector's type: literals (also negative and typed), enumerators, named constants, ranges of any size. Branches are tested in order; the first match wins. The selector must be an integer or enumeration. | IEC 61131-3 Annex A `case_list_elem ::= subrange \| constant_expr`; CODESYS accepts constants and enumerators. | same |
| Integer division / MOD by zero | **Runtime fault**: every integer and bit-string width, `/`, `MOD`, `DIV()`, `DIV_TIME` and TIME / integer call `plcc_fault(PLCC_FAULT_DIV_BY_ZERO, "file:line:col: POU")`, which must not return (a trap follows if it does). The runtime stops the PLC: clears `%Q`, stops the tasks, reports (`plcc_hal::ScanCycle` does, `plcc sim` exits with status 3). A weak default `plcc_fault` in the object traps, so runtimes that do not define it still link. A constant non-zero divisor has no check. | CODESYS runtimes raise an exception (`DivideByZero`) and the application stops (PLC in error/STOP) unless the project adds the `CheckDivDInt`/`CheckDivLInt`/… implicit-check POUs, which substitute a divisor of 1. CODESYS help, [Operator: DIV](https://content.helpme-codesys.com/en/CODESYS%20Development%20System/_cds_operator_div.html): "Division by zero may have different results depending on the target system … it is possible to monitor division by zero at runtime"; [POUs for implicit checks](https://content.helpme-codesys.com/en/CODESYS%20Development%20System/_cds_f_obj_pous_implicit_check.html). IEC 61131-3 calls it an error with implementation-dependent handling. plcc used to yield 0 silently, which hides the bug from the engineer. Contract: [runtime-symbols.md](runtime-symbols.md#plcc_fault), [process-image.md](process-image.md#runtime-faults). | `crates/plcc-codegen/tests/div_by_zero_fault.rs`, `crates/plcc-hal/tests/scan_cycle.rs` |
| `MIN / -1`, `MOD` sign, REAL division by zero | `MIN / -1` = MIN (wraps, like all integer overflow), `MIN MOD -1` = 0 — no fault. `MOD` takes the dividend's sign (`-7 MOD 3` = -1). REAL/LREAL division by zero is IEEE 754 (±INF, NaN), no fault. | As CODESYS on ARM targets (the integer divide instruction wraps `MIN / -1`; floating point follows IEEE 754). On x86 `idiv` raises #DE for `MIN / -1`; plcc gives the same answer on every target instead. The lowering (`sdiv` with a guarded divisor) has no undefined behaviour left. | `crates/plcc-codegen/tests/int_ub_edges.rs`, `div_by_zero_fault.rs` |
| `SHL` / `SHR` by N ≥ width of IN (or negative N) | 0 — every bit has been shifted out. SHR is logical (zero-fill) for every IN type. ROL/ROR counts are modulo the width. | IEC 61131-3 Table 26: SHL/SHR shift left/right N bits, zero-filled. CODESYS leaves N ≥ width unspecified; LLVM makes it poison, and x86 masked the count (`SHL(dint, 32)` returned its input). | same |
| Bit access `x.3`, `x.%X3` | Reads bit n (0 = least significant) of any integer or bit-string variable as a BOOL; `x.3 := b` is a read-modify-write of x. Works on struct fields, array elements and output bindings (`f(q => w.4)`). A bit number ≥ the width is a compile error. | CODESYS help, "Bit access in variables" (`<variable>.<bit number>`); IEC 61131-3 3rd ed. Table 16 partial access `%X`. | `crates/plcc-codegen/tests/bit_access.rs` |
| STRING functions and comparisons | `MID(STR, LEN, POS)`, `LEFT(STR, SIZE)`, `RIGHT(STR, SIZE)`, `INSERT(STR1, STR2, POS)` (after position POS), `DELETE(STR, LEN, POS)`, `REPLACE(STR1, STR2, LEN, POS)`, `FIND(STR1, STR2)` (1-based, 0 if absent), n-ary `CONCAT`. Positions are 1-based; out-of-range positions and lengths are clamped (never read or write outside a buffer). Results are computed in a temporary and truncated to the destination. STRING comparison is byte-wise, unsigned, lexicographic (a prefix sorts first). | CODESYS help, string functions (argument order `MID(STR, LEN, POS)`; examples `INSERT('SUXY','TUXY',2)` = 'SUTUXYXY', `DELETE('SUXY',2,2)` = 'SY'). CODESYS leaves out-of-range positions target-dependent. | `crates/plcc-codegen/tests/strings_in_expressions.rs` |
| FOR loop whose increment passes the control variable's type limit (`FOR b := 250 TO 255` on a BYTE, `FOR i := 32760 TO 32767` on an INT) | Each iteration ends with `i := i + BY` **in the control variable's own type** (it wraps), then the bound test. So these loops never end: 255 + 1 is 0, still <= 255 — as in CODESYS; the task watchdog is what stops them. A step that jumps past the end and wraps ends when a wrapped value first exceeds TO (`FOR b := 250 TO 254 BY 3`: 87 iterations, b = 255 after). TO and BY are evaluated once, before the first iteration; a constant `BY 0` is a compile error. | CODESYS help, [ST statement FOR](https://content.helpme-codesys.com/en/CODESYS%20Development%20System/_cds_st_instruction_for.html), caution: "If the end value of the counter is equal to the upper limit of the data type of the counter, then an infinite loop results", e.g. a SINT counter with end value 127. IEC 61131-3 does not define the overflow. plcc used to end such loops, which differs from what the same code does on a CODESYS PLC. | `crates/plcc-codegen/tests/for_loop_limits.rs` (counts iterations and EXITs at 300) |
| EXTENDS / methods | A derived FB/CLASS has its base's variables (laid out first) and every base method it does not override. Methods are late-bound (virtual) for calls through a variable of a known FB type: an inherited method is compiled once per derived POU, so its `THIS^.M()` / `M()` calls reach the override. Calling a derived FB runs only its own body; `SUPER^()` runs the base body; `SUPER^.M()` calls the base implementation (whose own inner calls are then bound to the base). Redeclaring an inherited variable is an error. | CODESYS help, "Extension of a function block" and "SUPER"/"THIS" pointers; CODESYS methods are virtual. | `crates/plcc-codegen/tests/oop_inheritance.rs` |
| Standard FB parameter names | Both the IEC names (`SR.S1/R`, `RS.S/R1`, `CTU.R`, `CTD.LD`, `CTUD.R/LD`) and the CODESYS names (`SET1/RESET`, `SET/RESET1`, `RESET`, `LOAD`) bind in a call. Outputs and all other inputs have the same names in both. | IEC 61131-3 Table 43/45; CODESYS Standard library (SR: SET1, RESET; RS: SET, RESET1; CTU: CU, RESET, PV; CTD: CD, LOAD, PV; CTUD: CU, CD, RESET, LOAD, PV). | `crates/plcc-codegen/tests/codesys_std_fb_names.rs` |
| Array subscript out of range | **Clamped** into the dimension's bounds (`a[99]` on `ARRAY[1..4]` is `a[4]`, `a[-5]` is `a[1]`); never addresses memory outside the array. Unsigned subscripts are not sign-extended. | CODESYS does not check subscripts unless the project adds the `CheckBounds` implicit-check POU, whose standard implementation clamps exactly like this; without it an out-of-range write corrupts neighbouring memory. IEC 61131-3 calls it an error. | `crates/plcc-codegen/tests/array_index_safety.rs` |
| REFERENCE TO | Stored as an address; every use means the referenced value. `r REF= x` binds, `__ISVALIDREF(r)` tests for NULL, an FB's REFERENCE input is bound by address in a call. `REF_TO` (IEC) stays an explicitly dereferenced pointer. Reading an FB's reference member from outside (`fb.r`) yields the address (known gap). | CODESYS help, "REFERENCE TO" / "Reference assignment REF="; IEC 61131-3 3rd ed. REF_TO/REF(). | `crates/plcc-codegen/tests/references.rs` |
| Width of integer temporaries | `+ - * / MOD` on integers narrower than 32 bits are computed in 32 bits (signed, or unsigned when both operands are); the result is truncated only when stored. `dw := w + 1` with `w : WORD := 65535` is 65536; `i := i + 1` on INT 32767 still wraps to -32768. 64-bit operands stay 64-bit. Bitwise operators and comparisons are unaffected. | CODESYS help, "Operators": "The CODESYS compiler ... computes temporary results always with the native size that is defined by the target device" — at least 32 bits (x86, ARM), 64 on x64; plcc uses 32 on every target so results do not depend on the target. IEC 61131-3 types the result as the operand type (it would give 0). | `crates/plcc-codegen/tests/native_width_temporaries.rs` |
| `REAL_TO_STRING` / `LREAL_TO_STRING` format | 7 (REAL) or 15 (LREAL) significant digits, rounded; trailing zeros and a bare `.` dropped (`2.0` → `'2'`, `1.234` → `'1.234'`); fixed notation for exponents −5…6 (REAL) / −5…14 (LREAL), otherwise `d.ddddddE±XX`; `'NaN'`, `'INF'`, `'-INF'`. `STRING_TO_REAL` reads blanks, sign, digits, fraction and exponent, stopping at the first other character. | CODESYS help, [Conversion: REAL, LREAL](https://content.helpme-codesys.com/en/CODESYS%20Development%20System/_cds_operator_real_to.html), "Converting to a string": "the number of decimal places of the mantissa is limited to 6 … If the mantissa has more digits after the comma, then it is rounded to the 6th digit" (i.e. 7 significant digits in `d.ddddddE±XX` form, which plcc matches for REAL), and the one example `REAL_TO_STRING(1.234)` = `'1.234'` (matches). Not documented, so plcc's choice: the fixed/exponent switch-over, the exponent spelling, the `NaN`/`INF` spellings and LREAL's 15 digits (the help applies the 6-decimal limit to "a floating-point number" without distinguishing LREAL). Its sentence "If the number is < 1, then the mantissa is 1 <= m < 10" may mean CODESYS switches to exponent form below 1 (plcc prints `0.5`, not `5.0E-01`); unverified without a CODESYS runtime. | `crates/plcc-codegen/tests/real_string_conversions.rs` |
| INTERFACE references | An interface variable is an (instance pointer, method table) pair; `itf := inst` binds it (an error if the instance's type does not implement the interface, directly, through EXTENDS of interfaces, or through a base's IMPLEMENTS), `itf := 0` unbinds, `itf.M()` is late-bound, `itf = 0` / `<> 0` / `= other` compare the instances. Calling through an unbound reference faults. | IEC 61131-3 3rd ed. §6.6.4; CODESYS help, "Interface" (an unassigned interface reference is 0; calling it raises an exception). | `crates/plcc-codegen/tests/interfaces.rs` |
| TIME / date → STRING format | Literal syntax: `'T#1d2h3m4s5ms'` with zero units left out and `'T#0ms'` for zero, a leading `-` for negative; `'LTIME#1ms2us3ns'`; `'D#2024-3-5'`, `'TOD#9:5:7.250'` (milliseconds, always 3 digits, only when non-zero), `'DT#2024-12-31-23:59:59'` — date and time fields **not** zero-padded. | CODESYS help, [Time Conversion](https://content.helpme-codesys.com/en/CODESYS%20Development%20System/_cds_operator_time_to.html): `TIME_TO_WSTRING(T#1d2h3m4s5ms)` = `"T#1d2h3m4s5ms"` (the page drops the `#` there), `TIME_TO_STRING(T#0MS)` = `'T#0MS'` (plcc prints unit letters in lower case, as TwinCAT's `'T#12ms'`), `TIME_TO_TOD(T#1d2h3m4s5ms)` = `TOD#2:3:4.005`. [Conversion: DATE, DT, TOD](https://content.helpme-codesys.com/en/CODESYS%20Development%20System/_cds_operator_date_to.html): "converted to their constant syntax", `DATE_TO_STRING(D#1970-1-1)` = `'D#1970-1-1'`, `TOD_TO_STRING(12:0:1)` = `'TOD#12:0:1'`, DT likewise (`…-1970-1-1-0:0:1`). plcc zero-padded before (ISO 8601; TwinCAT does, `'DT#1998-02-13-14:20:00'`). The `LTIME#` prefix is plcc's choice: the help's LTIME example (`LTIME_TO_WSTRING(T#0US)` = `"T#0US"`) passes a TIME literal and is inconclusive. | `crates/plcc-codegen/tests/time_string_conversions.rs` |
| `VAR_INST` | A METHOD's VAR_INST variables live in the instance (hidden members `__INST_<METHOD>_<NAME>`), so they keep their values between calls, per instance; initial values apply once, at instance initialization. | CODESYS help, "VAR_INST". | `crates/plcc-codegen/tests/var_inst.rs` |
| Default STRING length | `STRING` / `WSTRING` without a length hold **80** characters (81 / 162 bytes). Longer values are truncated on assignment. | CODESYS help, "Data type: STRING": "if no size is specified, 80 characters" (TwinCAT likewise). IEC leaves it implementation-defined. plcc used 256. | `crates/plcc-codegen/tests/default_string_length.rs` |
| Integer literal where a TIME / date is expected | `t := 5000;`, `ton(PT := 20)`, `t + 500`, `t > 1000`, `gt : TIME := 250;`: the number is read in the type's numeric unit — milliseconds for TIME and TOD, seconds for DATE and DT, nanoseconds for the L-types (the units of the conversions above). The type checker still warns. | CODESYS: TIME is a millisecond count, so an integer assigned to it is milliseconds. plcc stores nanoseconds and used to take the literal as nanoseconds (`PT := 20` was a 20 ns timer). | `crates/plcc-codegen/tests/integer_literal_as_time.rs` |
| Calling a PROGRAM | Without a CONFIGURATION, a POU may call a program (`Sub();`, `Sub(k := 1, o => x);`) and read its variables (`Sub.o`); there is one instance per program. A program that some POU calls runs only when called: it is left out of the implicit task. With a CONFIGURATION, a program with at most one instance, named like the program (`PROGRAM Main WITH t : Main;`, which is what a TwinCAT `.TcTTO` becomes), is callable the same way: the task and every caller share that instance. Calling a program type with several instances by name is not supported. | CODESYS: programs are called from other POUs (e.g. `PLC_PRG`) and run only when called or assigned to a task. | `crates/plcc-codegen/tests/program_calls.rs` |
| Type checking in `compile` | `plcc compile` (and `sim`) run the HIR type checker first and refuse to build on an error; warnings do not stop the build. `plcc check` runs exactly the same check over the same merged unit (all input files plus the `--stdlib` prelude), so the two always agree. `--no-typecheck` skips it. | CODESYS does not download/build a project whose compile reports errors; warnings are listed and the build proceeds. | `crates/plcc-cli/tests/typecheck_gate.rs` |
| Undefined identifier | Type-check **error** at the identifier: not a variable in scope (including members inherited through EXTENDS), a VAR_GLOBAL (top level, CONFIGURATION or RESOURCE), an enumerator, a POU or a type. A bare callee (`nosuch(x := 1);`) is left to codegen's "unknown function". | CODESYS: "Identifier '<name>' not defined" is an error. Previously `plcc check` passed and codegen failed without a location. | `crates/plcc-hir/tests/undefined_identifiers.rs` |
| Untyped literals | Take the type their context needs (IEC 61131-3 §6.3.3: a literal without a type prefix has no fixed type): `x := 2.0 * x` is REAL arithmetic, `b := 5` stores a BYTE, `b AND 16#0F` is BYTE. An integer literal that does not fit the target (`b := 300`) warns. `q := 0` / `q := 1` into BOOL is accepted (OSCAT `TOGGLE`). | IEC; CODESYS accepts all of these. | `crates/plcc-hir/tests/codesys_acceptance.rs` |
| Lossy implicit numeric conversions | **Warning**, not error: DINT→INT, REAL→INT, LREAL→REAL, INT→UINT, DINT→REAL (24-bit mantissa), integer literal → TIME. Lossless ones (Table 11: SINT→INT, INT→REAL, DINT→LREAL, UINT→DINT, BYTE→WORD, BYTE→INT, BOOL→BYTE) are silent. | IEC allows only the lossless ones implicitly. CODESYS reports the others as "Implicit conversion from '<type 1>' to '<type 2>': possible loss of information" ([C0197](https://content.helpme-codesys.com/en/CODESYS%20Development%20System/_cds_error_c0197.html)) / "possible change of sign" (C0195) and still builds — the help page does not state the severity; that it builds is from CODESYS practice. A strict mode would make these errors. | same |
| Arithmetic on bit strings and pointers | `+ - * /` accept BYTE/WORD/DWORD/LWORD (unsigned of their width) and mix with integers and reals; unary minus on a bit string; `AND/OR/XOR/NOT` accept integers; `ptr ± int`, `int + ptr`, `ptr - ptr`; FOR over a BYTE. BOOL stays out of arithmetic, and BOOL does not mix with non-BOOL in `AND/OR/XOR`. | CODESYS extensions (IEC restricts arithmetic to ANY_NUM and logic to ANY_BIT); OSCAT relies on them (`DEC_TO_INT`, `COUNT_BR`, `BIN_TO_BYTE`, `_ARRAY_*`). | same |
| PROPERTY | `PROPERTY P : T` with GET / SET is a pair of methods; `obj.P` reads call GET, `obj.P := v` calls SET, late-bound through interfaces. A variable and a property of the same name in one POU (names are not case-sensitive) is an error; so is reading a SET-only or writing a GET-only property. A `REFERENCE TO` property means the referenced value. | CODESYS help, "Object: Property" ([link](https://content.helpme-codesys.com/en/CODESYS%20Development%20System/_cds_obj_property.html)). | `crates/plcc-codegen/tests/properties_actions.rs` |
| ACTION | A parameterless method of its POU (FB or PROGRAM): `inst.A()`, `A()`. | CODESYS help, "Object: Action". | same |
| VAR_STAT | One variable shared by every instance of the POU (or method). | CODESYS help, "Static Variables - VAR_STAT". | same |
| FB_init | Runs once per instance at initialization, after the declared initial values and the members' FB_init, with `bInitRetains := TRUE`, `bInCopyCode := FALSE` and the arguments written at the declaration (`fb : FB_X(1, THIS^)`). | CODESYS help, "Method: FB_init, FB_reinit, FB_exit". | `crates/plcc-codegen/tests/fb_init_method.rs` |
| `POU.constant` | A `VAR CONSTANT` of a POU is readable from outside it as `FB_Type.cName`, in expressions and as an array bound or string length. | TwinCAT projects rely on it (TcOpen: `STRING(TcoMessengerEnv.MAX_MESSAGE_TEXT_LENGHT)`). | `crates/plcc-codegen/tests/pou_constants.rs` |
| FOR control variable | May be any integer location, not only a name: `FOR idx[2] := 0 TO 3 DO`. Its address is taken once, before the loop. **Divergence from IEC**, which requires a variable name. | TwinCAT compiles it (TcUnit's `FB_TestSuite` iterates `FOR Offset[2] := ...`). | `crates/plcc-codegen/tests/for_location_counter.rs` |
| LTIME beyond the signed range | CODESYS/TwinCAT LTIME is an unsigned 64-bit count of nanoseconds, up to `LTIME#213503d23h34m33s709ms551us615ns`. plcc holds every duration as a signed 64-bit count, so a literal between 2^63 and 2^64 - 1 ns keeps its bit pattern: it is stored, transferred and compared for (in)equality exactly, but ordering against it is signed (it is less than `LTIME#1ns`). Beyond 2^64 - 1 ns, and TIME beyond 2^63 - 1 ns, is an error. | Beckhoff Infosys, "LTIME": "64-bit … Resolution 1 ns". | `crates/plcc-codegen/tests/duration_literals.rs` |
| `<ExcludeFromBuild>` in a `.plcproj` | Honoured on `<Compile>` items and on `<Folder>`s (everything below; the deepest setting wins, the file's own first). | TwinCAT's "Exclude from build". TcOpen's TcoCore excludes an unfinished POU. | `crates/plcc-twincat/src/project.rs` (unit test), `crates/plcc-twincat/tests/execution.rs` |
| TwinCAT tasks | Each `.TcTTO` is a TASK (`INTERVAL` = cycle time, `PRIORITY`), each `<PouCall>` an instance named like the program. A program in no task runs only when called. | TwinCAT task configuration. | `crates/plcc-twincat/tests/execution.rs` |
| Beckhoff libraries | Not implemented, except a PLCopen motion subset standing in for Tc2_MC2 (docs/motion.md); any other use is an error naming the library (Tc2_System, Tc2_Utilities, Tc2_EtherCAT, Tc3_*, and the Tc2_MC2 blocks plcc lacks). Tc2_Standard is plcc's IEC library. | Policy: they wrap TwinCAT runtime services. | `crates/plcc-hir/tests/missing_libraries.rs` |

## Testing

- `parse_oscat` runs in default (permissive) mode and should approach 100%.
- **Add the inverse test**: strict mode must *flag* the extensions. There is no
  conformance signal today in that direction at all.
- Every FB lifecycle feature needs an execution test, not an IR-text test. The PRINT
  path shipped untested for exactly this reason, and B1 survived 356 tests because the
  fixtures used `:= 0`.
- One regression test per semantic divergence, asserting the documented choice.

## Rockwell Logix 5000

Rockwell was a non-goal of this plan ("structurally different — Add-On Instructions
instead of IEC function blocks, no pointers, a proprietary project format"). That
decision was reversed: Logix projects are now a goal, as the second dialect next to
CODESYS. The structural differences are exactly why it is a separate front end rather
than a flag on this grammar: `plcc-l5x` reads `.L5X` exports (ladder rungs, Logix ST,
UDTs, Add-On Instructions, tasks) and lowers them to the same AST, with Logix
semantics — rung-condition flow, prescan, TIMER/COUNTER behaviour, Logix integer and
REAL conversion rules — reproduced in the lowering and a bundled ST prelude. The
Logix manuals (1756-RM003 / 1756-RM018, 1756-RM084 / 1756-RM014, 1756-PM007) are the
reference for that dialect, the way CODESYS behaviour is the reference here.
[l5x.md](l5x.md) records every decision.

## Non-goals

**Siemens SCL** diverges lexically — `#` sigils on locals, `"` on symbolic globals,
`REGION` blocks, `S5TIME`, an OOP model that does not line up with 3rd-edition
`CLASS`/`METHOD`. That is a sibling front-end over the shared HIR (`plcc-scl`), not a
dialect flag. Conveniently the same architecture ladder needs.

**Cap it at two dialects.** Every dialect × extension pair is test matrix. If a third
vendor needs something it becomes an extension flag, never a new dialect.
