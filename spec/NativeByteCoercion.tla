---- MODULE NativeByteCoercion ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES source, replace, phase, live, result
Vars == <<source,replace,phase,live,result>>
Last(s) == IF Len(s) = 0 THEN -1 ELSE s[Len(s)]
Init == /\ source \in {<<>>, <<97>>, <<255,0>>}
        /\ replace \in BOOLEAN /\ phase = "coerce"
        /\ live = source /\ result = -1
Coerce == /\ phase = "coerce" /\ phase' = "read"
          /\ live' = IF replace THEN <<65,90>> ELSE live
          /\ UNCHANGED <<source,replace,result>>
Read == /\ phase = "read" /\ phase' = "done"
        /\ result' = Last(IF Fault = "stale-receiver" THEN source ELSE live)
        /\ UNCHANGED <<source,replace,live>>
Next == Coerce \/ Read \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" => result = Last(IF replace THEN <<65,90>> ELSE source)
EventuallyDone == <>(phase = "done")
====
