// SPDX-License-Identifier: MPL-2.0

//! `VAR_EXTERNAL` names a `VAR_GLOBAL`; it is not storage. It used to get a slot in
//! the POU's state struct, so each POU that declared one read and wrote a private
//! copy (zero, not the global's initial value) and the global never changed.

mod common;
use common::run;

#[test]
fn programs_function_blocks_and_functions_share_the_global() {
    let src = r#"
VAR_GLOBAL g : INT := 5; END_VAR
FUNCTION_BLOCK fb
VAR_EXTERNAL g : INT; END_VAR
g := g + 1;
END_FUNCTION_BLOCK
FUNCTION f : INT
VAR_EXTERNAL g : INT; END_VAR
g := g + 10;
f := g;
END_FUNCTION
PROGRAM p
VAR x : fb; r : INT; seen : INT; END_VAR
VAR_EXTERNAL g : INT; END_VAR
x();
r := f();
seen := g;
END_PROGRAM
"#;
    for s in [run(src), common::run_o3(src)] {
        assert_eq!(s.i64("seen"), 16, "5 (initial) + 1 (fb) + 10 (function)");
        assert_eq!(s.i64("r"), 16);
    }
}

#[test]
fn the_global_persists_across_scans_and_between_instances() {
    let src = r#"
VAR_GLOBAL count : DINT; END_VAR
FUNCTION_BLOCK bump
VAR_EXTERNAL count : DINT; END_VAR
count := count + 1;
END_FUNCTION_BLOCK
PROGRAM p
VAR a : bump; b : bump; seen : DINT; END_VAR
VAR_EXTERNAL count : DINT; END_VAR
a(); b();
seen := count;
END_PROGRAM
"#;
    let s = common::run_with(src, 3, 10, false);
    assert_eq!(s.i64("seen"), 6, "two instances, three scans, one counter");
}

#[test]
fn methods_see_the_global_too() {
    let src = r#"
VAR_GLOBAL g : INT := 7; END_VAR
FUNCTION_BLOCK fb
METHOD Add : INT
VAR_EXTERNAL g : INT; END_VAR
g := g + 3;
Add := g;
END_METHOD
END_FUNCTION_BLOCK
PROGRAM p
VAR x : fb; r : INT; seen : INT; END_VAR
VAR_EXTERNAL g : INT; END_VAR
r := x.Add();
seen := g;
END_PROGRAM
"#;
    let s = run(src);
    assert_eq!(s.i64("r"), 10);
    assert_eq!(s.i64("seen"), 10);
}
