---- MODULE NativeStructuredCfg ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES choice, hostOK, limit, at, index, trace
Vars == <<choice,hostOK,limit,at,index,trace>>
Init == /\ choice \in BOOLEAN /\ hostOK \in BOOLEAN /\ limit \in 0..3
        /\ at = "test" /\ index = 0 /\ trace = <<>>
Prefix == IF choice THEN <<"test","host">> ELSE <<"test","write">>
Repeats == [i \in 1..limit |-> "item"]
Reference == IF choice /\ ~hostOK THEN Append(Prefix,"error")
             ELSE Append(Prefix \o Repeats,"response")
Test == /\ at = "test" /\ at' = IF choice THEN "host" ELSE "write"
        /\ trace' = IF Fault = "drop-test" THEN trace ELSE Append(trace,"test")
        /\ UNCHANGED <<choice,hostOK,limit,index>>
Host == /\ at = "host"
        /\ at' = IF hostOK # (Fault = "swap-status") THEN "head" ELSE "error"
        /\ trace' = IF Fault = "repeat-host" THEN trace \o <<"host","host">> ELSE Append(trace,"host")
        /\ UNCHANGED <<choice,hostOK,limit,index>>
Write == /\ at = "write" /\ at' = "head" /\ trace' = Append(trace,"write")
         /\ UNCHANGED <<choice,hostOK,limit,index>>
LoopHead == /\ at = "head" /\ at' = IF index = limit THEN "response" ELSE "item"
        /\ UNCHANGED <<choice,hostOK,limit,index,trace>>
Item == /\ at = "item" /\ at' = IF Fault = "wrong-backedge" THEN "response" ELSE "head"
        /\ index' = index + 1 /\ trace' = Append(trace,"item")
        /\ UNCHANGED <<choice,hostOK,limit>>
End == /\ at \in {"response","error"} /\ at' = "done" /\ trace' = Append(trace,at)
       /\ UNCHANGED <<choice,hostOK,limit,index>>
Next == Test \/ Host \/ Write \/ LoopHead \/ Item \/ End \/ (at = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == at = "done" => trace = Reference
EventuallyDone == <>(at = "done")
====
