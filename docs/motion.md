<!-- SPDX-License-Identifier: MPL-2.0 -->

# Motion control: PLCopen blocks on a virtual axis

plcc bundles a subset of the PLCopen Function Blocks for Motion Control
(version 2.0, single axis), written in Structured Text
(`crates/plcc-stdlib/st/motion.st`). A program that names `AXIS_REF` or an `MC_`
block gets the library compiled in with it; any other program does not carry it.
A user declaration of the same name replaces the bundled one.

```
PROGRAM p
VAR
  ax : AXIS_REF;
  power : MC_Power;
  move : MC_MoveAbsolute;
END_VAR
power(Axis := ax, Enable := TRUE);
move(Axis := ax, Execute := TRUE, Position := 10.0,
     Velocity := 2.0, Acceleration := 1.0, Deceleration := 1.0);
END_PROGRAM
```

## What there is

`MC_Power`, `MC_Reset`, `MC_Home`, `MC_Stop`, `MC_Halt`, `MC_MoveAbsolute`,
`MC_MoveRelative`, `MC_MoveVelocity`, `MC_ReadActualPosition`,
`MC_ReadActualVelocity`, `MC_ReadStatus`, on an `AXIS_REF` passed as `VAR_IN_OUT`,
with PLCopen's inputs and outputs and its Execute / Done / Busy / Active /
CommandAborted / Error rules (Done, CommandAborted and Error are held while
Execute is held and shown for one scan otherwise).

Not here: jerk-limited moves (a `Jerk` input is accepted and ignored), the
blending buffer modes (`BufferMode` other than `MC_Aborting` is error 8),
direction-restricted power, gearing, cams, groups, CNC, kinematics.

## The axis is virtual

The axis follows its set point exactly; there is no drive. That makes it the
software axis for simulation, and for machines that move through a position
output (`ax.SetPosition` is the position to write). A hardware drive's motion
library is the platform's own concern.

Each command plans its move analytically when it starts, from the axis's
position and velocity then: brake (if moving away from the target or too fast to
stop on it), accelerate, cruise, decelerate, as plain constant-acceleration
kinematics. The position is sampled from `MONOTONIC_NS()` on every block call
and never integrated, so it does not drift with the scan period and calling
several blocks a scan is harmless. A move too short to reach `Velocity` is a
triangle; a move ends exactly on its target.

A later command on the axis aborts the one in progress (it reads
`CommandAborted`) and plans from where the axis is.

## AXIS_REF

| Field | |
|---|---|
| `State` | 0 Disabled, 1 Standstill, 2 Homing, 3 DiscreteMotion, 4 ContinuousMotion, 5 SynchronizedMotion (never entered), 6 Stopping, 7 ErrorStop |
| `SetPosition`, `SetVelocity`, `ActualPosition`, `ActualVelocity` | `LREAL`; the actual values equal the set values |
| `Error`, `ErrorID` | the axis fault while in ErrorStop |
| `LimitsEnabled`, `LimitPositive`, `LimitNegative` | software limits, read on every block call |

The remaining fields are the plan and the command bookkeeping; programs should
not write them. A program that reads `AXIS_REF` fields needs the target's
equivalents when it moves to another motion library.

Software limits guard the motion, not the command: a target past a limit is
accepted, and the axis stops *on* the limit in ErrorStop (error 6) the sample it
would cross it. This is a hard stop, not a braking ramp.

## Error ids

plcc's own numbering (`ErrorID`, `UDINT`):

| ErrorID | Meaning |
|---|---|
| 1 | a motion command on an axis that is not powered |
| 2 | a motion command while the axis is in ErrorStop (`MC_Reset` first) |
| 3 | a motion command while an `MC_Stop` holds the axis |
| 4 | a target that is not a number |
| 5 | velocity, acceleration or deceleration not positive |
| 6 | software limit |
| 7 | `MC_Home` while the axis is moving |
| 8 | a `BufferMode` other than `MC_Aborting` |
| 9 | `MC_Power` with `EnablePositive` or `EnableNegative` FALSE |

## Tests

`crates/plcc-codegen/tests/motion.rs` runs the blocks against the test clock and
checks positions against the closed-form trapezoid (acceleration, cruise,
deceleration, the triangle, reversal, abort, halt, stop, limits, home, power off).

## Provenance

Written from the PLCopen block interface and plain kinematics. The design of
the virtual axis was informed by reading the Open Industry Project's motion
documentation (MIT, https://github.com/Open-Industry-Project/Open-Industry-Project);
no code was copied.
