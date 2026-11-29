(* SPDX-License-Identifier: MPL-2.0 *)
(*
 * PLCopen motion control, single axis, on a virtual axis.
 *
 * The blocks keep the whole axis in AXIS_REF: its state, the plan of the move in
 * progress, and which command owns it. Position is planned analytically at the
 * moment a command starts (trapezoid: brake / accelerate / cruise / decelerate)
 * and sampled from the platform clock, MONOTONIC_NS(), on every block call. It
 * is never integrated, so it does not drift with scan period and calling more
 * than one block per scan is harmless.
 *
 * Scope: a subset of PLCopen Function Blocks for Motion Control v2.0.
 *   MC_Power, MC_Reset, MC_Home, MC_Stop, MC_Halt, MC_MoveAbsolute,
 *   MC_MoveRelative, MC_MoveVelocity, MC_ReadActualPosition,
 *   MC_ReadActualVelocity, MC_ReadStatus.
 * BufferMode Aborting only (anything else is error 8). Trapezoid profile only:
 * a block's Jerk input is accepted and ignored. No gearing, cams or groups.
 *
 * The axis is virtual: it follows its set point exactly. Hardware drives are a
 * platform's own concern; this is the software axis for simulation and for
 * machines that move through a position output.
 *
 * AXIS_REF.State:  0 Disabled, 1 Standstill, 2 Homing, 3 DiscreteMotion,
 *                  4 ContinuousMotion, 5 SynchronizedMotion (never entered),
 *                  6 Stopping, 7 ErrorStop.
 * Error ids (plcc's own): 1 not powered, 2 ErrorStop (MC_Reset first),
 *   3 held by MC_Stop, 4 target not a number, 5 velocity / acceleration /
 *   deceleration not positive, 6 software limit, 7 axis is moving (MC_Home),
 *   8 BufferMode not Aborting, 9 MC_Power with EnablePositive / EnableNegative
 *   FALSE (not modelled).
 *)

TYPE MC_BUFFER_MODE : (
    MC_Aborting := 0,
    MC_Buffered := 1,
    MC_BlendingLow := 2,
    MC_BlendingPrevious := 3,
    MC_BlendingNext := 4,
    MC_BlendingHigh := 5
);
END_TYPE

TYPE MC_DIRECTION : (
    MC_Undefined_Direction := 0,
    MC_Positive_Direction := 1,
    MC_Shortest_Way := 2,
    MC_Negative_Direction := 3,
    MC_Current_Direction := 4
);
END_TYPE

TYPE AXIS_REF : STRUCT
    State : INT := 0;
    PowerEnabled : BOOL := FALSE;
    SetPosition : LREAL := 0.0;
    SetVelocity : LREAL := 0.0;
    ActualPosition : LREAL := 0.0;
    ActualVelocity : LREAL := 0.0;
    Error : BOOL := FALSE;
    ErrorID : UDINT := 0;
    ErrorCmd : DINT := 0;
    LimitsEnabled : BOOL := FALSE;
    LimitPositive : LREAL := 0.0;
    LimitNegative : LREAL := 0.0;
    CmdId : DINT := 0;
    DoneId : DINT := 0;
    VelId : DINT := 0;
    StopHeld : BOOL := FALSE;
    HomePos : LREAL := 0.0;
    Now : TIME := T#0s;
    PlanKind : INT := 0;
    PlanT0 : TIME := T#0s;
    PlanX0 : LREAL := 0.0;
    PlanV0 : LREAL := 0.0;
    PlanFinalX : LREAL := 0.0;
    PlanEnd : LREAL := 0.0;
    VelAt : LREAL := 0.0;
    SegT : ARRAY[0..3] OF LREAL;
    SegA : ARRAY[0..3] OF LREAL;
    EvalX : LREAL := 0.0;
    EvalV : LREAL := 0.0;
    EvalA : LREAL := 0.0;
END_STRUCT;
END_TYPE

(* The sign of X: -1, 0 or 1. *)
FUNCTION MC_SGN : LREAL
VAR_INPUT
    X : LREAL;
END_VAR
    IF X > 0.0 THEN
        MC_SGN := 1.0;
    ELSIF X < 0.0 THEN
        MC_SGN := -1.0;
    ELSE
        MC_SGN := 0.0;
    END_IF;
END_FUNCTION

(* Position and velocity of the plan at T seconds after it started, into
 * EvalX / EvalV / EvalA. TRUE once the plan has ended (kinds 1 and 3). *)
FUNCTION MC_PlanEval : BOOL
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    T : LREAL;
END_VAR
VAR
    K : INT;
    Rest : LREAL;
    D : LREAL;
    X : LREAL;
    V : LREAL;
    A : LREAL;
    Inside : BOOL;
END_VAR
    X := Axis.PlanX0;
    V := Axis.PlanV0;
    A := 0.0;
    Rest := T;
    IF Rest < 0.0 THEN
        Rest := 0.0;
    END_IF;
    Inside := FALSE;
    FOR K := 0 TO 3 DO
        D := Axis.SegT[K];
        IF NOT Inside AND D > 0.0 THEN
            IF Rest >= D THEN
                X := X + V * D + 0.5 * Axis.SegA[K] * D * D;
                V := V + Axis.SegA[K] * D;
                Rest := Rest - D;
            ELSE
                X := X + V * Rest + 0.5 * Axis.SegA[K] * Rest * Rest;
                V := V + Axis.SegA[K] * Rest;
                A := Axis.SegA[K];
                Inside := TRUE;
            END_IF;
        END_IF;
    END_FOR;
    MC_PlanEval := FALSE;
    IF Axis.PlanKind <> 2 AND T >= Axis.PlanEnd THEN
        MC_PlanEval := TRUE;
        IF Axis.PlanKind = 1 THEN
            X := Axis.PlanFinalX;
        END_IF;
        V := 0.0;
        A := 0.0;
    END_IF;
    Axis.EvalX := X;
    Axis.EvalV := V;
    Axis.EvalA := A;
END_FUNCTION

(* Bring the axis up to the clock. Safe to call any number of times a scan. *)
FUNCTION MC_AxisUpdate : BOOL
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR
    T : LREAL;
    Fin : BOOL;
END_VAR
    MC_AxisUpdate := TRUE;
    Axis.Now := MONOTONIC_NS();
    IF Axis.State = 2 THEN
        (* Homing lasts one scan, then the position is the home position. *)
        Axis.SetPosition := Axis.HomePos;
        Axis.SetVelocity := 0.0;
        Axis.PlanKind := 0;
        Axis.State := 1;
        Axis.DoneId := Axis.CmdId;
    ELSIF Axis.PlanKind <> 0 AND (Axis.State = 3 OR Axis.State = 4 OR Axis.State = 6) THEN
        T := TIME_TO_LREAL(Axis.Now - Axis.PlanT0) * 1.0E-3;
        Fin := MC_PlanEval(Axis := Axis, T := T);
        Axis.SetPosition := Axis.EvalX;
        Axis.SetVelocity := Axis.EvalV;
        IF Axis.LimitsEnabled AND (Axis.SetPosition > Axis.LimitPositive OR Axis.SetPosition < Axis.LimitNegative) THEN
            IF Axis.SetPosition > Axis.LimitPositive THEN
                Axis.SetPosition := Axis.LimitPositive;
            ELSE
                Axis.SetPosition := Axis.LimitNegative;
            END_IF;
            Axis.SetVelocity := 0.0;
            Axis.PlanKind := 0;
            Axis.Error := TRUE;
            Axis.ErrorID := 6;
            Axis.ErrorCmd := Axis.CmdId;
            Axis.CmdId := Axis.CmdId + 1;
            Axis.State := 7;
            Axis.StopHeld := FALSE;
        ELSIF Fin THEN
            Axis.PlanKind := 0;
            Axis.DoneId := Axis.CmdId;
            IF NOT (Axis.State = 6 AND Axis.StopHeld) THEN
                Axis.State := 1;
            END_IF;
        ELSIF Axis.PlanKind = 2 THEN
            IF T >= Axis.VelAt THEN
                Axis.State := 4;
                Axis.VelId := Axis.CmdId;
            END_IF;
        END_IF;
    ELSIF Axis.State = 6 AND NOT Axis.StopHeld AND Axis.PlanKind = 0 THEN
        Axis.State := 1;
    END_IF;
    Axis.ActualPosition := Axis.SetPosition;
    Axis.ActualVelocity := Axis.SetVelocity;
END_FUNCTION

(* Why a motion command cannot start: an error id, or 0. *)
FUNCTION MC_CheckCmd : UDINT
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    V : LREAL;
    A : LREAL;
    D : LREAL;
    CheckDynamics : BOOL;
END_VAR
    MC_CheckCmd := 0;
    IF Axis.State = 0 THEN
        MC_CheckCmd := 1;
    ELSIF Axis.State = 7 THEN
        MC_CheckCmd := 2;
    ELSIF Axis.State = 6 THEN
        MC_CheckCmd := 3;
    ELSIF CheckDynamics AND (NOT (V > 0.0) OR NOT (A > 0.0) OR NOT (D > 0.0)) THEN
        MC_CheckCmd := 5;
    END_IF;
END_FUNCTION

(* Plan a move to Target, starting now from the axis's position and velocity.
 * A velocity too high to stop before the target brakes to rest first. *)
FUNCTION MC_PlanMove : BOOL
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Target : LREAL;
    V : LREAL;
    A : LREAL;
    D : LREAL;
END_VAR
VAR
    X0 : LREAL;
    V0 : LREAL;
    U : LREAL;
    Dist : LREAL;
    Dir : LREAL;
    Vp : LREAL;
    D1 : LREAL;
    D3 : LREAL;
    Cruise : LREAL;
    I : INT;
    Sv : LREAL;
    Total : LREAL;
END_VAR
    MC_PlanMove := TRUE;
    X0 := Axis.SetPosition;
    V0 := Axis.SetVelocity;
    Axis.PlanT0 := Axis.Now;
    Axis.PlanX0 := X0;
    Axis.PlanV0 := V0;
    Axis.PlanKind := 1;
    Axis.PlanFinalX := Target;
    FOR I := 0 TO 3 DO
        Axis.SegT[I] := 0.0;
        Axis.SegA[I] := 0.0;
    END_FOR;
    Dist := Target - X0;
    Sv := MC_SGN(V0);
    (* Moving away from the target, or too fast to stop on it: brake first. *)
    IF V0 <> 0.0 AND (V0 * Dist < 0.0 OR V0 * V0 / (2.0 * D) > ABS(Dist)) THEN
        Axis.SegT[0] := ABS(V0) / D;
        Axis.SegA[0] := -Sv * D;
        X0 := X0 + Sv * V0 * V0 / (2.0 * D);
        V0 := 0.0;
        Dist := Target - X0;
    END_IF;
    Dir := MC_SGN(Dist);
    U := ABS(V0);
    IF Dir <> 0.0 THEN
        IF V >= U THEN
            D1 := (V * V - U * U) / (2.0 * A);
        ELSE
            D1 := (U * U - V * V) / (2.0 * D);
        END_IF;
        D3 := V * V / (2.0 * D);
        IF D1 + D3 <= ABS(Dist) THEN
            Vp := V;
            Cruise := (ABS(Dist) - D1 - D3) / V;
        ELSE
            Vp := SQRT((2.0 * ABS(Dist) * A * D + U * U * D) / (A + D));
            Cruise := 0.0;
        END_IF;
        IF Vp >= U THEN
            Axis.SegT[1] := (Vp - U) / A;
            Axis.SegA[1] := Dir * A;
        ELSE
            Axis.SegT[1] := (U - Vp) / D;
            Axis.SegA[1] := -Dir * D;
        END_IF;
        Axis.SegT[2] := Cruise;
        Axis.SegT[3] := Vp / D;
        Axis.SegA[3] := -Dir * D;
    END_IF;
    Total := Axis.SegT[0] + Axis.SegT[1] + Axis.SegT[2] + Axis.SegT[3];
    Axis.PlanEnd := Total;
END_FUNCTION

(* Plan a velocity move to TargetV (signed). It never ends by itself; VelAt is
 * when the velocity is reached. *)
FUNCTION MC_PlanVelocity : BOOL
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    TargetV : LREAL;
    A : LREAL;
    D : LREAL;
END_VAR
VAR
    V0 : LREAL;
    Dv : LREAL;
    R : LREAL;
    I : INT;
END_VAR
    MC_PlanVelocity := TRUE;
    V0 := Axis.SetVelocity;
    Axis.PlanT0 := Axis.Now;
    Axis.PlanX0 := Axis.SetPosition;
    Axis.PlanV0 := V0;
    Axis.PlanKind := 2;
    FOR I := 0 TO 3 DO
        Axis.SegT[I] := 0.0;
        Axis.SegA[I] := 0.0;
    END_FOR;
    Dv := TargetV - V0;
    (* Speeding up in the direction of travel uses the acceleration, anything
       else (slowing, reversing) the deceleration. *)
    IF V0 * TargetV >= 0.0 AND ABS(TargetV) >= ABS(V0) THEN
        R := A;
    ELSE
        R := D;
    END_IF;
    Axis.SegT[1] := ABS(Dv) / R;
    Axis.SegA[1] := MC_SGN(Dv) * R;
    Axis.SegT[2] := 1.0E30;
    Axis.VelAt := Axis.SegT[1];
    Axis.PlanEnd := 1.0E30;
END_FUNCTION

(* Plan a brake to rest at D (MC_Halt, MC_Stop). *)
FUNCTION MC_PlanStop : BOOL
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    D : LREAL;
END_VAR
VAR
    V0 : LREAL;
    I : INT;
END_VAR
    MC_PlanStop := TRUE;
    V0 := Axis.SetVelocity;
    Axis.PlanT0 := Axis.Now;
    Axis.PlanX0 := Axis.SetPosition;
    Axis.PlanV0 := V0;
    Axis.PlanKind := 3;
    FOR I := 0 TO 3 DO
        Axis.SegT[I] := 0.0;
        Axis.SegA[I] := 0.0;
    END_FOR;
    IF V0 <> 0.0 THEN
        Axis.SegT[0] := ABS(V0) / D;
        Axis.SegA[0] := -MC_SGN(V0) * D;
    END_IF;
    Axis.PlanEnd := Axis.SegT[0];
END_FUNCTION


(* Move to Position. Done when it is there; a later command on the axis reads CommandAborted. *)
FUNCTION_BLOCK MC_MoveAbsolute
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Execute : BOOL;
    Position : LREAL;
    Velocity : LREAL;
    Acceleration : LREAL;
    Deceleration : LREAL;
    Jerk : LREAL;
    BufferMode : MC_BUFFER_MODE := MC_Aborting;
END_VAR
VAR_OUTPUT
    Done : BOOL;
    Busy : BOOL;
    Active : BOOL;
    CommandAborted : BOOL;
    Error : BOOL;
    ErrorID : UDINT;
END_VAR
VAR
    Prev : BOOL;
    Pend : BOOL;
    Shown : BOOL;
    MyId : DINT;
    Err : UDINT;
END_VAR
    MC_AxisUpdate(Axis := Axis);
    IF Execute AND NOT Prev THEN
        Done := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Busy := FALSE;
        Active := FALSE;
        Pend := FALSE;
        Shown := FALSE;
        Err := 0;
        Err := MC_CheckCmd(Axis := Axis, V := Velocity, A := Acceleration, D := Deceleration, CheckDynamics := TRUE);
        IF Err = 0 AND Position <> Position THEN
            Err := 4;
        END_IF;
        IF Err = 0 AND BufferMode <> MC_Aborting THEN
            Err := 8;
        END_IF;
        IF Err = 0 THEN
            Axis.CmdId := Axis.CmdId + 1;
            MyId := Axis.CmdId;
            MC_PlanMove(Axis := Axis, Target := Position, V := Velocity, A := Acceleration, D := Deceleration);
            Axis.State := 3;
        END_IF;
        IF Err <> 0 THEN
            Error := TRUE;
            ErrorID := Err;
        ELSE
            Pend := TRUE;
            Busy := TRUE;
            Active := TRUE;
            MC_AxisUpdate(Axis := Axis);
        END_IF;
    ELSIF NOT Execute AND Shown THEN
        Done := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Shown := FALSE;
    END_IF;
    IF Pend THEN
        IF Axis.DoneId = MyId THEN
            Done := TRUE;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        ELSIF Axis.Error AND Axis.ErrorCmd = MyId THEN
            Error := TRUE;
            ErrorID := Axis.ErrorID;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        ELSIF Axis.CmdId <> MyId THEN
            CommandAborted := TRUE;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        END_IF;
    END_IF;
    Shown := Done OR CommandAborted OR Error;
    Prev := Execute;
END_FUNCTION_BLOCK

(* Move Distance from where the axis is when Execute rises. *)
FUNCTION_BLOCK MC_MoveRelative
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Execute : BOOL;
    Distance : LREAL;
    Velocity : LREAL;
    Acceleration : LREAL;
    Deceleration : LREAL;
    Jerk : LREAL;
    BufferMode : MC_BUFFER_MODE := MC_Aborting;
END_VAR
VAR_OUTPUT
    Done : BOOL;
    Busy : BOOL;
    Active : BOOL;
    CommandAborted : BOOL;
    Error : BOOL;
    ErrorID : UDINT;
END_VAR
VAR
    Prev : BOOL;
    Pend : BOOL;
    Shown : BOOL;
    MyId : DINT;
    Err : UDINT;
END_VAR
    MC_AxisUpdate(Axis := Axis);
    IF Execute AND NOT Prev THEN
        Done := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Busy := FALSE;
        Active := FALSE;
        Pend := FALSE;
        Shown := FALSE;
        Err := 0;
        Err := MC_CheckCmd(Axis := Axis, V := Velocity, A := Acceleration, D := Deceleration, CheckDynamics := TRUE);
        IF Err = 0 AND Distance <> Distance THEN
            Err := 4;
        END_IF;
        IF Err = 0 AND BufferMode <> MC_Aborting THEN
            Err := 8;
        END_IF;
        IF Err = 0 THEN
            Axis.CmdId := Axis.CmdId + 1;
            MyId := Axis.CmdId;
            MC_PlanMove(Axis := Axis, Target := Axis.SetPosition + Distance, V := Velocity, A := Acceleration, D := Deceleration);
            Axis.State := 3;
        END_IF;
        IF Err <> 0 THEN
            Error := TRUE;
            ErrorID := Err;
        ELSE
            Pend := TRUE;
            Busy := TRUE;
            Active := TRUE;
            MC_AxisUpdate(Axis := Axis);
        END_IF;
    ELSIF NOT Execute AND Shown THEN
        Done := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Shown := FALSE;
    END_IF;
    IF Pend THEN
        IF Axis.DoneId = MyId THEN
            Done := TRUE;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        ELSIF Axis.Error AND Axis.ErrorCmd = MyId THEN
            Error := TRUE;
            ErrorID := Axis.ErrorID;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        ELSIF Axis.CmdId <> MyId THEN
            CommandAborted := TRUE;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        END_IF;
    END_IF;
    Shown := Done OR CommandAborted OR Error;
    Prev := Execute;
END_FUNCTION_BLOCK

(* Move at a constant velocity until another command takes the axis. A negative Velocity, or Direction, runs backwards. *)
FUNCTION_BLOCK MC_MoveVelocity
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Execute : BOOL;
    Velocity : LREAL;
    Acceleration : LREAL;
    Deceleration : LREAL;
    Jerk : LREAL;
    Direction : MC_DIRECTION := MC_Undefined_Direction;
    BufferMode : MC_BUFFER_MODE := MC_Aborting;
END_VAR
VAR_OUTPUT
    InVelocity : BOOL;
    Busy : BOOL;
    Active : BOOL;
    CommandAborted : BOOL;
    Error : BOOL;
    ErrorID : UDINT;
END_VAR
VAR
    Prev : BOOL;
    Pend : BOOL;
    Shown : BOOL;
    MyId : DINT;
    Err : UDINT;
    TargetV : LREAL;
END_VAR
    MC_AxisUpdate(Axis := Axis);
    IF Execute AND NOT Prev THEN
        InVelocity := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Busy := FALSE;
        Active := FALSE;
        Pend := FALSE;
        Shown := FALSE;
        Err := 0;
        Err := MC_CheckCmd(Axis := Axis, V := Velocity, A := Acceleration, D := Deceleration, CheckDynamics := TRUE);
        IF Err = 0 AND BufferMode <> MC_Aborting THEN
            Err := 8;
        END_IF;
        IF Err = 0 THEN
            Axis.CmdId := Axis.CmdId + 1;
            MyId := Axis.CmdId;
            IF Direction = MC_Negative_Direction THEN
                TargetV := -ABS(Velocity);
            ELSIF Direction = MC_Positive_Direction THEN
                TargetV := ABS(Velocity);
            ELSE
                TargetV := Velocity;
            END_IF;
            MC_PlanVelocity(Axis := Axis, TargetV := TargetV, A := Acceleration, D := Deceleration);
            Axis.State := 3;
        END_IF;
        IF Err <> 0 THEN
            Error := TRUE;
            ErrorID := Err;
        ELSE
            Pend := TRUE;
            Busy := TRUE;
            Active := TRUE;
            MC_AxisUpdate(Axis := Axis);
        END_IF;
    ELSIF NOT Execute AND Shown THEN
        InVelocity := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Shown := FALSE;
    END_IF;
    IF Pend THEN
        IF Axis.DoneId = MyId THEN
            InVelocity := TRUE;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        ELSIF Axis.Error AND Axis.ErrorCmd = MyId THEN
            Error := TRUE;
            ErrorID := Axis.ErrorID;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        ELSIF Axis.CmdId <> MyId THEN
            CommandAborted := TRUE;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        END_IF;
    END_IF;
    InVelocity := Pend AND Axis.VelId = MyId;
    Shown := InVelocity OR CommandAborted OR Error;
    Prev := Execute;
END_FUNCTION_BLOCK

(* Brake to a standstill; the axis stays commandable. *)
FUNCTION_BLOCK MC_Halt
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Execute : BOOL;
    Deceleration : LREAL;
    Jerk : LREAL;
    BufferMode : MC_BUFFER_MODE := MC_Aborting;
END_VAR
VAR_OUTPUT
    Done : BOOL;
    Busy : BOOL;
    Active : BOOL;
    CommandAborted : BOOL;
    Error : BOOL;
    ErrorID : UDINT;
END_VAR
VAR
    Prev : BOOL;
    Pend : BOOL;
    Shown : BOOL;
    MyId : DINT;
    Err : UDINT;
END_VAR
    MC_AxisUpdate(Axis := Axis);
    IF Execute AND NOT Prev THEN
        Done := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Busy := FALSE;
        Active := FALSE;
        Pend := FALSE;
        Shown := FALSE;
        Err := 0;
        IF Axis.State = 0 THEN
            Err := 1;
        ELSIF Axis.State = 7 THEN
            Err := 2;
        ELSIF Axis.State = 6 THEN
            Err := 3;
        ELSIF NOT (Deceleration > 0.0) THEN
            Err := 5;
        END_IF;
        IF Err = 0 THEN
            Axis.CmdId := Axis.CmdId + 1;
            MyId := Axis.CmdId;
            MC_PlanStop(Axis := Axis, D := Deceleration);
            Axis.State := 3;
        END_IF;
        IF Err <> 0 THEN
            Error := TRUE;
            ErrorID := Err;
        ELSE
            Pend := TRUE;
            Busy := TRUE;
            Active := TRUE;
            MC_AxisUpdate(Axis := Axis);
        END_IF;
    ELSIF NOT Execute AND Shown THEN
        Done := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Shown := FALSE;
    END_IF;
    IF Pend THEN
        IF Axis.DoneId = MyId THEN
            Done := TRUE;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        ELSIF Axis.Error AND Axis.ErrorCmd = MyId THEN
            Error := TRUE;
            ErrorID := Axis.ErrorID;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        ELSIF Axis.CmdId <> MyId THEN
            CommandAborted := TRUE;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        END_IF;
    END_IF;
    Shown := Done OR CommandAborted OR Error;
    Prev := Execute;
END_FUNCTION_BLOCK

(* Brake to rest and hold the axis in Stopping, refusing motion, until Execute falls. *)
FUNCTION_BLOCK MC_Stop
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Execute : BOOL;
    Deceleration : LREAL;
    Jerk : LREAL;
END_VAR
VAR_OUTPUT
    Done : BOOL;
    Busy : BOOL;
    CommandAborted : BOOL;
    Error : BOOL;
    ErrorID : UDINT;
END_VAR
VAR
    Prev : BOOL;
    Pend : BOOL;
    Shown : BOOL;
    MyId : DINT;
    Err : UDINT;
    Holding : BOOL;
END_VAR
    MC_AxisUpdate(Axis := Axis);
    IF Execute AND NOT Prev THEN
        Done := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Busy := FALSE;
        Pend := FALSE;
        Shown := FALSE;
        Err := 0;
        IF Axis.State = 0 THEN
            Err := 1;
        ELSIF Axis.State = 7 THEN
            Err := 2;
        ELSIF NOT (Deceleration > 0.0) THEN
            Err := 5;
        END_IF;
        IF Err = 0 THEN
            Axis.CmdId := Axis.CmdId + 1;
            MyId := Axis.CmdId;
            MC_PlanStop(Axis := Axis, D := Deceleration);
            Axis.State := 6;
            Axis.StopHeld := TRUE;
            Holding := TRUE;
        END_IF;
        IF Err <> 0 THEN
            Error := TRUE;
            ErrorID := Err;
        ELSE
            Pend := TRUE;
            Busy := TRUE;
            MC_AxisUpdate(Axis := Axis);
        END_IF;
    ELSIF NOT Execute AND Shown THEN
        Done := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Shown := FALSE;
    END_IF;
    IF Pend THEN
        IF Axis.DoneId = MyId THEN
            Done := TRUE;
            Pend := FALSE;
            Busy := FALSE;
        ELSIF Axis.Error AND Axis.ErrorCmd = MyId THEN
            Error := TRUE;
            ErrorID := Axis.ErrorID;
            Pend := FALSE;
            Busy := FALSE;
        ELSIF Axis.CmdId <> MyId THEN
            CommandAborted := TRUE;
            Pend := FALSE;
            Busy := FALSE;
        END_IF;
    END_IF;
    IF Holding AND NOT Execute THEN
        Axis.StopHeld := FALSE;
        Holding := FALSE;
    END_IF;
    Shown := Done OR CommandAborted OR Error;
    Prev := Execute;
END_FUNCTION_BLOCK

(* Set the axis position to Position. The axis is virtual, so there is no switch to seek: it spends one scan in Homing. *)
FUNCTION_BLOCK MC_Home
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Execute : BOOL;
    Position : LREAL;
END_VAR
VAR_OUTPUT
    Done : BOOL;
    Busy : BOOL;
    Active : BOOL;
    CommandAborted : BOOL;
    Error : BOOL;
    ErrorID : UDINT;
END_VAR
VAR
    Prev : BOOL;
    Pend : BOOL;
    Shown : BOOL;
    MyId : DINT;
    Err : UDINT;
END_VAR
    MC_AxisUpdate(Axis := Axis);
    IF Execute AND NOT Prev THEN
        Done := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Busy := FALSE;
        Active := FALSE;
        Pend := FALSE;
        Shown := FALSE;
        Err := 0;
        IF Axis.State = 0 THEN
            Err := 1;
        ELSIF Axis.State = 7 THEN
            Err := 2;
        ELSIF Axis.State = 6 THEN
            Err := 3;
        ELSIF Axis.State <> 1 THEN
            Err := 7;
        END_IF;
        IF Err = 0 THEN
            Axis.CmdId := Axis.CmdId + 1;
            MyId := Axis.CmdId;
            Axis.HomePos := Position;
            Axis.State := 2;
        END_IF;
        IF Err <> 0 THEN
            Error := TRUE;
            ErrorID := Err;
        ELSE
            Pend := TRUE;
            Busy := TRUE;
            Active := TRUE;
        END_IF;
    ELSIF NOT Execute AND Shown THEN
        Done := FALSE;
        CommandAborted := FALSE;
        Error := FALSE;
        ErrorID := 0;
        Shown := FALSE;
    END_IF;
    IF Pend THEN
        IF Axis.DoneId = MyId THEN
            Done := TRUE;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        ELSIF Axis.Error AND Axis.ErrorCmd = MyId THEN
            Error := TRUE;
            ErrorID := Axis.ErrorID;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        ELSIF Axis.CmdId <> MyId THEN
            CommandAborted := TRUE;
            Pend := FALSE;
            Busy := FALSE;
            Active := FALSE;
        END_IF;
    END_IF;
    Shown := Done OR CommandAborted OR Error;
    Prev := Execute;
END_FUNCTION_BLOCK

(* Power the axis. Status is TRUE while it is powered; Valid while Enable is
 * held and the axis has no fault. EnablePositive / EnableNegative must stay
 * TRUE (error 9): direction-restricted power is not modelled. *)
FUNCTION_BLOCK MC_Power
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Enable : BOOL;
    EnablePositive : BOOL := TRUE;
    EnableNegative : BOOL := TRUE;
    Override : LREAL := 100.0;
END_VAR
VAR_OUTPUT
    Status : BOOL;
    Valid : BOOL;
    Error : BOOL;
    ErrorID : UDINT;
END_VAR
    MC_AxisUpdate(Axis := Axis);
    Error := FALSE;
    ErrorID := 0;
    IF Enable AND (NOT EnablePositive OR NOT EnableNegative) THEN
        Error := TRUE;
        ErrorID := 9;
    ELSIF Enable THEN
        IF NOT Axis.PowerEnabled THEN
            Axis.PowerEnabled := TRUE;
            IF Axis.State = 0 THEN
                Axis.State := 1;
            END_IF;
        END_IF;
    ELSIF Axis.PowerEnabled THEN
        (* Power off aborts whatever the axis was doing and freezes it. *)
        Axis.PowerEnabled := FALSE;
        Axis.CmdId := Axis.CmdId + 1;
        Axis.PlanKind := 0;
        Axis.SetVelocity := 0.0;
        Axis.ActualVelocity := 0.0;
        Axis.StopHeld := FALSE;
        Axis.State := 0;
    END_IF;
    Status := Axis.PowerEnabled;
    Valid := Enable AND NOT Axis.Error AND NOT Error;
END_FUNCTION_BLOCK

(* Clear an axis fault (ErrorStop back to Standstill, or Disabled if unpowered). *)
FUNCTION_BLOCK MC_Reset
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Execute : BOOL;
END_VAR
VAR_OUTPUT
    Done : BOOL;
    Busy : BOOL;
    Error : BOOL;
    ErrorID : UDINT;
END_VAR
VAR
    Prev : BOOL;
END_VAR
    MC_AxisUpdate(Axis := Axis);
    IF Execute AND NOT Prev THEN
        Axis.Error := FALSE;
        Axis.ErrorID := 0;
        IF Axis.State = 7 THEN
            IF Axis.PowerEnabled THEN
                Axis.State := 1;
            ELSE
                Axis.State := 0;
            END_IF;
        END_IF;
        Done := TRUE;
    ELSIF NOT Execute THEN
        Done := FALSE;
    END_IF;
    Busy := FALSE;
    Error := FALSE;
    ErrorID := 0;
    Prev := Execute;
END_FUNCTION_BLOCK

(* The axis's position, in Position, while Enable is TRUE. *)
FUNCTION_BLOCK MC_ReadActualPosition
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Enable : BOOL;
END_VAR
VAR_OUTPUT
    Valid : BOOL;
    Busy : BOOL;
    Error : BOOL;
    ErrorID : UDINT;
    Position : LREAL;
END_VAR
    MC_AxisUpdate(Axis := Axis);
    Valid := Enable;
    Busy := FALSE;
    Error := FALSE;
    ErrorID := 0;
    IF Enable THEN
        Position := Axis.ActualPosition;
    END_IF;
END_FUNCTION_BLOCK

(* The axis's velocity, in Velocity, while Enable is TRUE. *)
FUNCTION_BLOCK MC_ReadActualVelocity
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Enable : BOOL;
END_VAR
VAR_OUTPUT
    Valid : BOOL;
    Busy : BOOL;
    Error : BOOL;
    ErrorID : UDINT;
    Velocity : LREAL;
END_VAR
    MC_AxisUpdate(Axis := Axis);
    Valid := Enable;
    Busy := FALSE;
    Error := FALSE;
    ErrorID := 0;
    IF Enable THEN
        Velocity := Axis.ActualVelocity;
    END_IF;
END_FUNCTION_BLOCK

(* The axis's PLCopen state, one output TRUE at a time, while Enable is TRUE. *)
FUNCTION_BLOCK MC_ReadStatus
VAR_IN_OUT
    Axis : AXIS_REF;
END_VAR
VAR_INPUT
    Enable : BOOL;
END_VAR
VAR_OUTPUT
    Valid : BOOL;
    Busy : BOOL;
    Error : BOOL;
    ErrorID : UDINT;
    ErrorStop : BOOL;
    Disabled : BOOL;
    Stopping : BOOL;
    StandStill : BOOL;
    DiscreteMotion : BOOL;
    ContinuousMotion : BOOL;
    SynchronizedMotion : BOOL;
    Homing : BOOL;
    ConstantVelocity : BOOL;
    Accelerating : BOOL;
    Decelerating : BOOL;
END_VAR
    MC_AxisUpdate(Axis := Axis);
    Valid := Enable;
    Busy := FALSE;
    Error := FALSE;
    ErrorID := 0;
    ErrorStop := Enable AND Axis.State = 7;
    Disabled := Enable AND Axis.State = 0;
    Stopping := Enable AND Axis.State = 6;
    StandStill := Enable AND Axis.State = 1;
    DiscreteMotion := Enable AND Axis.State = 3;
    ContinuousMotion := Enable AND Axis.State = 4;
    SynchronizedMotion := FALSE;
    Homing := Enable AND Axis.State = 2;
    ConstantVelocity := Enable AND (Axis.State = 3 OR Axis.State = 4) AND Axis.SetVelocity <> 0.0 AND Axis.EvalA = 0.0;
    Accelerating := Enable AND Axis.EvalA * Axis.SetVelocity > 0.0;
    Decelerating := Enable AND Axis.EvalA * Axis.SetVelocity < 0.0;
END_FUNCTION_BLOCK
