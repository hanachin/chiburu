---- MODULE NativePrivateTemps ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* wasm_temporaries and local_globals. A writer owns an activation,
\* an intermediate call transports the value to a private reader.
\* A bypass or a recursive writer invalidates that scope.
VARIABLES bypass,reentry,forward,width,done
vars == <<bypass,reentry,forward,width,done>>
Init == /\ bypass \in BOOLEAN /\ reentry \in BOOLEAN /\ forward \in 0..2
        /\ width \in 1..2 /\ done=FALSE
Next == \/ /\ ~done /\ done'=TRUE /\ UNCHANGED <<bypass,reentry,forward,width>>
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Move == (~bypass \/ Fault="bypass") /\ (~reentry \/ Fault="reentry")
Original == IF reentry THEN 2 ELSE IF bypass THEN 0 ELSE 1
Transport == IF forward>0 /\ Fault="lost" THEN 0 ELSE 1
Parity == done => (IF Move THEN Transport ELSE Original) = Original
\* Write and read replace indexed global ops. Include parameter types,
\* omit their type-section sharing and declaration runs.
Report == done /\ Move =>
    Pair("temporary-local",4,2*(1+width)+forward*(2+width),2,2+forward,<<forward,width>>)
====
