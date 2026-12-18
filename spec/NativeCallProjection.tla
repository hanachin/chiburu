---- MODULE NativeCallProjection ----
EXTENDS OptimizationCosts
CONSTANT Fault

\* arguments::analyze/project, equal_arguments::compact, calls::results.
\* Two call sites, a forwarded atom, and one return position. A constant
\* operand can replace multiple reads. The signature loses one value type.
VARIABLES a,b,reads,mutates,effect,pinned,exits,discard,phase
vars == <<a,b,reads,mutates,effect,pinned,exits,discard,phase>>
Init ==
    /\ a \in {1,128,65536} /\ b \in {1,128,65536} /\ reads \in {0,1,6}
    /\ mutates \in BOOLEAN /\ effect \in BOOLEAN /\ pinned \in BOOLEAN
    /\ exits \in BOOLEAN /\ discard \in BOOLEAN /\ phase = "inspect"
Private == ~pinned \/ Fault = "pinned"
Atomic == ~effect \/ Fault = "effect"
Unused == Private /\ Atomic /\ reads = 0 /\ ~mutates
Constant == Private /\ Atomic /\ reads > 0 /\ (~mutates \/ Fault = "write")
            /\ (a = b \/ Fault = "one-caller")
            /\ 2 * Lit(a) + 1 > reads * (Lit(a)-2)
\* The two operands agree at the first site. At the second they only
\* agree if a=b. A write would invalidate equality even with equal inputs.
Equal == Private /\ Atomic /\ reads > 0 /\ ~mutates /\ (a=b \/ Fault = "one-pair")
RemoveResult == Private /\ discard /\ (~exits \/ Fault = "early-return")
Next == \/ /\ phase = "inspect" /\ phase' = "done"
           /\ UNCHANGED <<a,b,reads,mutates,effect,pinned,exits,discard>>
        \/ (phase = "done" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(phase = "done")
Read(v) == IF mutates THEN 7 ELSE v
Parity ==
    phase = "done" =>
        /\ (pinned => ~(Unused \/ Constant \/ Equal \/ RemoveResult))
        /\ (effect => ~(Unused \/ Constant \/ Equal))
        /\ (Constant => \A v \in {a,b} : Read(v) = a)
        /\ (Equal => Read(b) = a)
        /\ (RemoveResult => ~exits /\ discard)
Report ==
    phase = "done" =>
        LET f == <<a,b,reads>>
        IN /\ (Unused => Pair("drop-argument",1+Lit(a)+Lit(b),0,1,0,f))
           /\ (Constant => Pair("uniform-argument",1+2*Lit(a)+2*reads,reads*Lit(a),1+reads,reads,f))
           /\ (Equal => Pair("equal-arguments",1+2*Local(0),0,1,0,f))
           /\ (RemoveResult => Pair("unused-results",1+Local(0)+2,0,2,0,f))
====
