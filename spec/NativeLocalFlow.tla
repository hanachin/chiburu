---- MODULE NativeLocalFlow ----
EXTENDS OptimizationCosts
CONSTANT Fault

\* One store, a conditional store, then a read. An exceptional edge
\* bypasses the destination write. Live-in sets propagate around a loop.
Nodes == 1..5
Edges(loop,raises) ==
    <<{2},{3,4},IF raises THEN {4,5} ELSE {5}, {5}, IF loop THEN {2} ELSE {}>>
Reads == <<{}, {}, {}, {1}, {2}>>
Writes == <<{1}, {}, {1}, {}, {}>>
LiveOut(l,e,i) == UNION {l[j] : j \in e[i]}
Transfer(l,e,i) ==
    LET normal == LiveOut(l,e,i) \ Writes[i]
        rescue == IF i=3 /\ 4 \in e[i] /\ Fault # "kill-old" THEN l[4] ELSE {}
    IN Reads[i] \cup normal \cup rescue

VARIABLES loop, raises, live, phase
vars == <<loop,raises,live,phase>>
E == Edges(loop,raises)
Init == /\ loop \in BOOLEAN /\ raises \in BOOLEAN
        /\ live = [i \in Nodes |-> {}] /\ phase = "propagate"
Update ==
    /\ phase = "propagate"
    /\ live' = [i \in Nodes |-> Transfer(live,E,i)]
    /\ phase' = IF live' = live THEN "emit" ELSE "propagate"
    /\ UNCHANGED <<loop,raises>>
Next == Update \/ (phase = "emit" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(phase = "emit")
\* Check against the actual paths, independently of the transfer function.
Live == phase = "emit" =>
    /\ live[1] = {2} /\ live[2] = {1,2} /\ live[4] = {1,2}
    /\ live[3] = (IF raises THEN {1,2} ELSE {2})
    /\ live[5] = (IF loop THEN {1,2} ELSE {2})

\* Same-type slot reuse. Local 2 is zero-initialized and observed on
\* every exit. Even if a write to 1 is dead it must not clobber 2.
Conflict == \E i \in Nodes : 1 \in Writes[i] /\ 2 \in LiveOut(live,E,i)
Slot == IF Conflict /\ Fault # "clobber" THEN 1 ELSE 2
OldRead == IF Slot = 2 THEN 7 ELSE 0
Parity == phase = "emit" => OldRead = 0
Report ==
    phase = "emit" =>
       LET keep == 1 \in LiveOut(live,E,3)
           f == <<Bit(loop),Bit(raises)>>
       IN /\ Pair("dead-set",2,IF keep THEN 2 ELSE 1,1,1,f)
          /\ Pair("dead-tee",2,IF keep THEN 2 ELSE 0,1,Bit(keep),f)
====
