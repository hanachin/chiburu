---- MODULE NativeExceptionForwarding ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES input, tag, phase, shared, result
Vars == <<input, tag, phase, shared, result>>

Tags == 1..2
Modes == {"forward", "wrap"}
Inputs == [mode: Modes, possible: (SUBSET Tags) \ {{}}, refs: [Tags -> 1..2],
           represented: BOOLEAN, fresh: BOOLEAN, trace: 3..4]
AllSame == \A a, b \in input.possible : input.refs[a] = input.refs[b]
Safe == input.represented /\ AllSame
        /\ (input.mode = "forward" \/ (input.fresh /\ input.possible = Tags))
Mapped(t) == IF t = 1 THEN 5 ELSE 7

\* The reference evaluator keeps the actual exception when forwarding.
\* A newly wrapped error owns a separate object and retains its cause.
Outer == IF input.mode = "forward" THEN input.refs[tag]
         ELSE IF input.fresh THEN 10 ELSE 9
Cause == IF input.mode = "wrap" THEN input.refs[tag] ELSE 0
Source == <<Outer, Cause, Mapped(tag), input.trace>>

Init == /\ input \in Inputs /\ tag \in input.possible
        /\ phase = "select" /\ shared = FALSE /\ result = <<>>

Choose ==
    /\ phase = "select" /\ phase' = "exit"
    /\ shared' = /\ input.represented
                 /\ (AllSame \/ Fault = "ignore-reference")
                 /\ (input.mode = "forward"
                     \/ ((input.fresh \/ Fault = "reuse-outer") /\ input.possible = Tags))
    /\ UNCHANGED <<input, tag, result>>

Exit ==
    /\ phase = "exit" /\ phase' = "done"
    /\ result' = IF ~shared THEN Source
         ELSE LET representative == IF 1 \in input.possible THEN 1 ELSE 2
                  ref == input.refs[representative]
              IN <<IF input.mode = "wrap" THEN 10
                   ELSE IF Fault = "rebox-forwarded" THEN 11 ELSE ref,
                   IF input.mode = "wrap" THEN ref ELSE 0,
                   IF Fault = "skip-status-map" THEN tag ELSE Mapped(tag),
                   IF Fault = "drop-trace" THEN 0 ELSE input.trace>>
    /\ UNCHANGED <<input, tag, shared>>

Next == Choose \/ Exit \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ (shared => Safe)
          /\ (phase = "done" => result = Source)
EventuallyDone == <>(phase = "done")
====
