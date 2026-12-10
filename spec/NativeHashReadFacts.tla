---- MODULE NativeHashReadFacts ----
EXTENDS Integers
CONSTANT Fault
VARIABLES heap, cache, phase, key, other, same, operation, alias, stored
Vars == <<heap,cache,phase,key,other,same,operation,alias,stored>>
Keys == {"a","b","nil"}
Value == {"nil","text","array"}
Cell == [present : BOOLEAN, value : Value]
Missing == [present |-> FALSE, value |-> "nil"]
Cached == [known : BOOLEAN, cell : Cell]
Fresh(v) == [known |-> TRUE, cell |-> v]
Unknown == [known |-> FALSE, cell |-> Missing]
Init == /\ key \in Keys /\ other \in Keys
        /\ \E a,b \in {Missing} \cup [present : {TRUE}, value : Value] :
               heap = [h \in 1..2 |-> [k \in Keys |-> IF h=1 /\ k=key THEN a
                                       ELSE IF h=2 /\ k=other THEN b ELSE Missing]]
        /\ cache = [h \in 1..2 |-> [k \in Keys |-> Unknown]]
        /\ phase = "read"
        /\ same \in BOOLEAN /\ alias \in BOOLEAN /\ stored \in Value
        /\ operation \in {"write","delete","clear","read"}
Target == IF alias THEN 1 ELSE 2
Read == /\ phase = "read" /\ phase' = "act"
        /\ cache' = [cache EXCEPT ![1][key] = Fresh(heap[1][key])]
        /\ UNCHANGED <<heap,key,other,same,operation,alias,stored>>
Changed == CASE operation = "write" -> [present |-> TRUE, value |-> stored]
             [] OTHER -> Missing
Keep(k) == operation = "read"
           \/ (operation \in {"write","delete"} /\ same /\ k # other)
           \/ (operation = "write" /\ Fault = "keep-dynamic")
           \/ (operation = "clear" /\ Fault = "keep-after-clear")
Act == /\ phase = "act" /\ phase' = "done"
       /\ heap' = CASE operation = "clear" -> [heap EXCEPT ![Target] = [k \in Keys |-> Missing]]
                     [] operation = "read" -> heap
                     [] OTHER -> [heap EXCEPT ![Target][other] = Changed]
       /\ cache' = [h \in 1..2 |-> [k \in Keys |->
            IF operation \in {"write","delete"} /\ h = 2 /\ k = other
            THEN Fresh(IF Fault = "nil-absent" /\ stored = "nil" THEN Missing ELSE Changed)
            ELSE IF Keep(k) THEN cache[h][k] ELSE Unknown]]
       /\ UNCHANGED <<key,other,same,operation,alias,stored>>
Next == Read \/ Act \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == \A h \in 1..2 : \A k \in Keys : cache[h][k].known => cache[h][k].cell = heap[IF h=1 THEN 1 ELSE Target][k]
EventuallyDone == <>(phase = "done")
====
