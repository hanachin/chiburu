---- MODULE NativeArrayEdits ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES original, value, alias, snapshot, frozen, step, result
Vars == <<original,value,alias,snapshot,frozen,step,result>>
Inputs == {<<>>, <<1>>, <<1,2>>}
Init == /\ original \in Inputs /\ value = original /\ alias = original
        /\ snapshot = original /\ frozen \in BOOLEAN /\ step = "write" /\ result = 0
WithGap(xs) ==
    IF Len(xs) < 2 THEN
       xs \o [i \in 1..(2-Len(xs)) |-> 0] \o <<3>>
    ELSE xs \o <<3>>
Set == /\ step = "write"
       /\ value' = IF frozen /\ Fault # "frozen-write" THEN value ELSE WithGap(value)
       /\ alias' = IF Fault = "stale-alias" THEN alias ELSE value'
       /\ snapshot' = IF Fault = "stale-read" THEN value' ELSE snapshot
       /\ result' = IF frozen THEN -1 ELSE 3
       /\ step' = "pop"
       /\ UNCHANGED <<original,frozen>>
Pop == /\ step = "pop"
       /\ result' = IF frozen THEN -1 ELSE value[Len(value)]
       /\ value' = IF frozen THEN value ELSE SubSeq(value,1,Len(value)-1)
       /\ alias' = IF Fault = "stale-alias" THEN alias ELSE value'
       /\ step' = "done"
       /\ UNCHANGED <<original,snapshot,frozen>>
Next == Set \/ Pop \/ (step = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ alias = value /\ snapshot = original
          /\ frozen => value = original
          /\ ~frozen /\ step = "pop" => value = WithGap(original) /\ result = 3
          /\ ~frozen /\ step = "done" => value = SubSeq(WithGap(original),1,2) /\ result = 3
EventuallyDone == <>(step = "done")
====
