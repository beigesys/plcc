// SPDX-License-Identifier: MPL-2.0

//! The bundled PLCopen motion blocks (`plcc-stdlib/st/motion.st`), run for real
//! against the test clock: one scan every `dt` milliseconds, the first at t = 0.
//! Positions are checked against the closed-form trapezoid, not against what the
//! implementation happens to print.

mod common;

use common::State;

/// Run `body` (the statements of `PROGRAM p`) for `scans` scans of `dt` ms.
fn run(vars: &str, body: &str, scans: usize, dt: i64) -> State {
    let src = format!(
        "{}\nPROGRAM p\nVAR\n  ax : AXIS_REF;\n  pw : MC_Power;\n{vars}\nEND_VAR\n  pw(Axis := ax, Enable := TRUE);\n{body}\nEND_PROGRAM\n",
        plcc_stdlib::MOTION.source
    );
    common::run_with(&src, scans, dt, false)
}

const MOVE: &str = "  mv : MC_MoveAbsolute;\n  pos : LREAL;\n  vel : LREAL;\n  done : BOOL;\n  busy : BOOL;\n  err : UDINT;\n  st : INT;";

fn approx(a: f64, b: f64) {
    assert!((a - b).abs() < 1e-6, "{a} != {b}");
}

/// Position 0 -> 10 at V=2, A=D=1: 2 s up (2 units), 3 s at speed (6), 2 s down
/// (2): 7 s in all.
fn mv_to_10(scans: usize) -> State {
    run(
        MOVE,
        "  mv(Axis := ax, Execute := TRUE, Position := 10.0, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);\n  pos := ax.SetPosition; vel := ax.SetVelocity; done := mv.Done; busy := mv.Busy; err := mv.ErrorID; st := ax.State;",
        scans,
        10,
    )
}

#[test]
fn trapezoid_follows_the_closed_form() {
    // The last scan of n runs at (n - 1) * 10 ms.
    let s = mv_to_10(101); // t = 1.00: accelerating, x = t^2 / 2
    approx(s.f64("pos"), 0.5);
    approx(s.f64("vel"), 1.0);
    assert!(s.bool("busy") && !s.bool("done"));
    assert_eq!(s.i64("st"), 3);

    let s = mv_to_10(351); // t = 3.50: cruising, 2 + 2 * 1.5
    approx(s.f64("pos"), 5.0);
    approx(s.f64("vel"), 2.0);

    let s = mv_to_10(601); // t = 6.00: decelerating, 10 - 1^2 / 2
    approx(s.f64("pos"), 9.5);
    approx(s.f64("vel"), 1.0);
}

#[test]
fn move_ends_exactly_on_target_and_reports_done() {
    let s = mv_to_10(800);
    assert_eq!(s.f64("pos"), 10.0);
    assert_eq!(s.f64("vel"), 0.0);
    assert!(s.bool("done") && !s.bool("busy"));
    assert_eq!(s.i64("st"), 1, "back to Standstill");
}

#[test]
fn short_move_is_a_triangle() {
    // d = 1, A = D = 1: peak v = 1 at t = 1 (x = 0.5), 2 s in all.
    let body = "  mv(Axis := ax, Execute := TRUE, Position := 1.0, Velocity := 5.0, Acceleration := 1.0, Deceleration := 1.0);\n  pos := ax.SetPosition; vel := ax.SetVelocity; done := mv.Done;";
    let s = run(MOVE, body, 101, 10);
    approx(s.f64("pos"), 0.5);
    approx(s.f64("vel"), 1.0);
    let s = run(MOVE, body, 300, 10);
    assert_eq!(s.f64("pos"), 1.0);
    assert!(s.bool("done"));
}

#[test]
fn reverse_move_runs_backwards() {
    let body = "  mv(Axis := ax, Execute := TRUE, Position := -10.0, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);\n  pos := ax.SetPosition; vel := ax.SetVelocity;";
    let s = run(MOVE, body, 351, 10);
    approx(s.f64("pos"), -5.0);
    approx(s.f64("vel"), -2.0);
}

#[test]
fn unpowered_axis_refuses_a_move() {
    let src = format!(
        "{}\nPROGRAM p\nVAR\n  ax : AXIS_REF;\n  mv : MC_MoveAbsolute;\n  err : BOOL;\n  id : UDINT;\nEND_VAR\n  mv(Axis := ax, Execute := TRUE, Position := 1.0, Velocity := 1.0, Acceleration := 1.0, Deceleration := 1.0);\n  err := mv.Error; id := mv.ErrorID;\nEND_PROGRAM\n",
        plcc_stdlib::MOTION.source
    );
    let s = common::run_with(&src, 3, 10, false);
    assert!(s.bool("err"));
    assert_eq!(s.u64("id"), 1);
}

#[test]
fn bad_dynamics_are_error_5() {
    let body = "  mv(Axis := ax, Execute := TRUE, Position := 1.0, Velocity := 1.0, Acceleration := 0.0, Deceleration := 1.0);\n  err := mv.ErrorID;";
    let s = run(MOVE, body, 3, 10);
    assert_eq!(s.u64("err"), 5);
}

#[test]
fn a_new_move_aborts_the_old_one_from_where_it_is() {
    let vars = "  a : MC_MoveAbsolute;\n  b : MC_MoveAbsolute;\n  n : INT;\n  pos : LREAL;\n  aab : BOOL;\n  adone : BOOL;\n  bdone : BOOL;";
    // After 1 s (x = 0.5, v = 1) the second move takes the axis to 0.
    let body = "  n := n + 1;\n  a(Axis := ax, Execute := TRUE, Position := 10.0, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);\n  b(Axis := ax, Execute := n > 100, Position := 0.0, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);\n  pos := ax.SetPosition; aab := a.CommandAborted; adone := a.Done; bdone := b.Done;";
    let s = run(vars, body, 3000, 10);
    assert!(s.bool("aab"), "the first move reads CommandAborted");
    assert!(!s.bool("adone"));
    assert!(s.bool("bdone"));
    assert_eq!(s.f64("pos"), 0.0, "the axis ends on the second target");
}

#[test]
fn a_move_never_overshoots_when_reversed_at_speed() {
    // Reverse while cruising at 2: the axis must brake, turn, and still land on 0.
    let vars = "  a : MC_MoveAbsolute;\n  b : MC_MoveAbsolute;\n  n : INT;\n  pos : LREAL;\n  hi : LREAL;";
    let body = "  n := n + 1;\n  a(Axis := ax, Execute := TRUE, Position := 100.0, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);\n  b(Axis := ax, Execute := n > 400, Position := 0.0, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);\n  pos := ax.SetPosition;\n  IF pos > hi THEN hi := pos; END_IF;";
    let s = run(vars, body, 4000, 10);
    assert_eq!(s.f64("pos"), 0.0);
    assert!(s.f64("hi") < 100.0);
}

#[test]
fn relative_move_is_from_where_the_axis_is() {
    let vars = "  r : MC_MoveRelative;\n  pos : LREAL;\n  done : BOOL;";
    let s = run(vars, "  r(Axis := ax, Execute := TRUE, Distance := 3.0, Velocity := 1.0, Acceleration := 1.0, Deceleration := 1.0);\n  pos := ax.SetPosition; done := r.Done;", 800, 10);
    assert_eq!(s.f64("pos"), 3.0);
    assert!(s.bool("done"));
}

#[test]
fn velocity_move_reaches_speed_and_holds_it() {
    let vars = "  v : MC_MoveVelocity;\n  inv : BOOL;\n  vel : LREAL;\n  st : INT;";
    let body = "  v(Axis := ax, Execute := TRUE, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);\n  inv := v.InVelocity; vel := ax.SetVelocity; st := ax.State;";
    let s = run(vars, body, 101, 10);
    approx(s.f64("vel"), 1.0);
    assert!(!s.bool("inv"));
    let s = run(vars, body, 500, 10);
    approx(s.f64("vel"), 2.0);
    assert!(s.bool("inv"));
    assert_eq!(s.i64("st"), 4, "ContinuousMotion");
}

#[test]
fn negative_velocity_runs_backwards() {
    let vars = "  v : MC_MoveVelocity;\n  vel : LREAL;";
    let body = "  v(Axis := ax, Execute := TRUE, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0, Direction := MC_Negative_Direction);\n  vel := ax.SetVelocity;";
    let s = run(vars, body, 500, 10);
    approx(s.f64("vel"), -2.0);
}

#[test]
fn halt_brakes_to_a_standstill() {
    let vars = "  v : MC_MoveVelocity;\n  h : MC_Halt;\n  n : INT;\n  vel : LREAL;\n  pos : LREAL;\n  hd : BOOL;\n  st : INT;";
    // Speed 2 is reached at 2 s (x = 2); at 3 s x = 4. Halting from v = 2 at D = 2 takes 1 s and 1 unit.
    let body = "  n := n + 1;\n  v(Axis := ax, Execute := n <= 300, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);\n  h(Axis := ax, Execute := n > 300, Deceleration := 2.0);\n  vel := ax.SetVelocity; pos := ax.SetPosition; hd := h.Done; st := ax.State;";
    let s = run(vars, body, 1000, 10);
    approx(s.f64("vel"), 0.0);
    approx(s.f64("pos"), 5.0);
    assert!(s.bool("hd"));
    assert_eq!(s.i64("st"), 1);
}

#[test]
fn stop_holds_the_axis_and_refuses_motion_until_execute_falls() {
    let vars = "  s : MC_Stop;\n  m : MC_MoveAbsolute;\n  n : INT;\n  st : INT;\n  merr : UDINT;";
    let body = "  n := n + 1;\n  s(Axis := ax, Execute := n < 100, Deceleration := 1.0);\n  m(Axis := ax, Execute := n = 50, Position := 5.0, Velocity := 1.0, Acceleration := 1.0, Deceleration := 1.0);\n  st := ax.State;\n  IF m.Error THEN merr := m.ErrorID; END_IF;";
    let s = run(vars, body, 60, 10);
    assert_eq!(s.i64("st"), 6, "Stopping while Execute is held");
    assert_eq!(s.u64("merr"), 3, "a move is refused by a held stop");
    let s = run(vars, body, 200, 10);
    assert_eq!(s.i64("st"), 1, "Standstill once Execute falls");
}

#[test]
fn software_limit_stops_the_axis_in_errorstop_and_reset_clears_it() {
    let vars = "  mv : MC_MoveAbsolute;\n  rs : MC_Reset;\n  n : INT;\n  pos : LREAL;\n  st : INT;\n  e : BOOL;\n  eid : UDINT;";
    let body = "  n := n + 1;\n  ax.LimitsEnabled := TRUE;\n  ax.LimitPositive := 3.0;\n  ax.LimitNegative := -3.0;\n  mv(Axis := ax, Execute := n < 500, Position := 10.0, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);\n  rs(Axis := ax, Execute := n > 600);\n  pos := ax.SetPosition; st := ax.State; e := mv.Error; eid := mv.ErrorID;";
    let s = run(vars, body, 400, 10);
    assert_eq!(s.i64("st"), 7);
    assert_eq!(s.f64("pos"), 3.0, "stopped at the limit, not past it");
    assert!(s.bool("e"));
    assert_eq!(s.u64("eid"), 6);
    let s = run(vars, body, 800, 10);
    assert_eq!(s.i64("st"), 1, "MC_Reset returns it to Standstill");
}

#[test]
fn home_sets_the_position_in_one_scan_of_homing() {
    let vars = "  h : MC_Home;\n  pos : LREAL;\n  done : BOOL;\n  st : INT;";
    let body = "  h(Axis := ax, Execute := TRUE, Position := 42.0);\n  pos := ax.SetPosition; done := h.Done; st := ax.State;";
    let s = run(vars, body, 1, 10);
    assert_eq!(s.i64("st"), 2, "Homing in the scan it starts");
    let s = run(vars, body, 3, 10);
    assert_eq!(s.f64("pos"), 42.0);
    assert!(s.bool("done"));
    assert_eq!(s.i64("st"), 1);
}

#[test]
fn power_off_aborts_a_move_and_freezes_the_axis() {
    let src = format!(
        "{}\nPROGRAM p\nVAR\n  ax : AXIS_REF;\n  pw : MC_Power;\n  mv : MC_MoveAbsolute;\n  n : INT;\n  pos : LREAL;\n  vel : LREAL;\n  ab : BOOL;\n  st : INT;\nEND_VAR\n  n := n + 1;\n  pw(Axis := ax, Enable := n < 100);\n  mv(Axis := ax, Execute := TRUE, Position := 10.0, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);\n  pos := ax.SetPosition; vel := ax.SetVelocity; ab := mv.CommandAborted; st := ax.State;\nEND_PROGRAM\n",
        plcc_stdlib::MOTION.source
    );
    let s = common::run_with(&src, 300, 10, false);
    assert_eq!(s.i64("st"), 0, "Disabled");
    assert_eq!(s.f64("vel"), 0.0);
    assert!(s.bool("ab"));
    assert!(s.f64("pos") < 10.0);
}

#[test]
fn read_blocks_report_the_axis() {
    let vars = "  mv : MC_MoveAbsolute;\n  rp : MC_ReadActualPosition;\n  rv : MC_ReadActualVelocity;\n  rs : MC_ReadStatus;\n  pos : LREAL;\n  vel : LREAL;\n  disc : BOOL;";
    let body = "  mv(Axis := ax, Execute := TRUE, Position := 10.0, Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);\n  rp(Axis := ax, Enable := TRUE); rv(Axis := ax, Enable := TRUE); rs(Axis := ax, Enable := TRUE);\n  pos := rp.Position; vel := rv.Velocity; disc := rs.DiscreteMotion;";
    let s = run(vars, body, 101, 10);
    approx(s.f64("pos"), 0.5);
    approx(s.f64("vel"), 1.0);
    assert!(s.bool("disc"));
}
