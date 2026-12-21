---- MODULE NativeResidualJoin ----
EXTENDS Naturals, FiniteSets
CONSTANT Fault

\* Three forward diamonds with one live register and one observable field.
\* A frame denotes the value of the residual expressions for one input.
\* Either arm may be explored first. A missing field forces a cut.
Depth == 3
Arms == {TRUE, FALSE}
Frame == [reg |-> 1, field |-> 0, present |-> FALSE]
VARIABLES input, missing, pc, saved, done, arms, visits, stopped
vars == <<input, missing, pc, saved, done, arms, visits, stopped>>

Arm(s, i, b, absent) ==
    [reg |-> IF b THEN s.reg + i ELSE s.reg + 2 * i,
     field |-> IF b THEN s.reg ELSE 2 * s.reg,
     present |-> b \/ i # absent]
Tail(s) == [s EXCEPT !.reg = @ + s.field]

RECURSIVE Direct(_)
Direct(i) == IF i = 0 THEN Frame
             ELSE Tail(Arm(Direct(i - 1), i, input[i], missing))

Init ==
    /\ input \in [1..Depth -> BOOLEAN]
    /\ missing \in 0..Depth
    /\ pc = 1 /\ saved = Frame /\ visits = 0
    /\ done = {} /\ arms = [b \in Arms |-> Frame] /\ stopped = FALSE

Explore(b) ==
    /\ ~stopped /\ pc <= Depth /\ b \notin done
    /\ arms' = [arms EXCEPT ![b] = Arm(saved, pc, b, missing)]
    /\ done' = done \cup {b}
    /\ UNCHANGED <<input, missing, pc, saved, visits, stopped>>

Join ==
    /\ ~stopped /\ pc <= Depth /\ done = Arms
    /\ LET compatible == arms[TRUE].present = arms[FALSE].present
           selected == arms[input[pc]]
           merged == [selected EXCEPT
                       !.reg = IF Fault = "stale-register" THEN saved.reg ELSE @,
                       !.field = IF Fault = "wrong-field" THEN arms[~input[pc]].field ELSE @]
       IN IF compatible \/ Fault = "ignore-shape"
          THEN /\ saved' = Tail(merged) /\ pc' = pc + 1
               /\ visits' = visits + (IF Fault = "duplicate-suffix" THEN 2 ELSE 1)
               /\ stopped' = FALSE
          ELSE /\ stopped' = TRUE
               /\ saved' = IF Fault = "publish-arm" THEN selected ELSE saved
               /\ UNCHANGED <<pc, visits>>
    /\ done' = {}
    /\ UNCHANGED <<input, missing, arms>>

Finished == stopped \/ pc > Depth
Next == (\E b \in Arms : Explore(b)) \/ Join \/ (Finished /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == saved = Direct(pc - 1)
Boundary == /\ (missing # 0 => pc <= missing)
            /\ (stopped => pc = missing)
SingleVisit == visits = pc - 1
EventuallyDone == <>Finished
====
