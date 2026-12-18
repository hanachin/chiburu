---- MODULE NativeTripleSnapshot ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* wasm/array_tuples::lower. A private dup, shift, pop, and zero
\* subscript. The immutable list is in reverse insertion order.
VARIABLES array, change, escapes, pops, done
vars == <<array,change,escapes,pops,done>>
Init == /\ array \in [1..3 -> 0..2] /\ change \in BOOLEAN
        /\ escapes \in BOOLEAN /\ pops \in 1..2 /\ done=FALSE
Next == \/ /\ ~done /\ done'=TRUE /\ UNCHANGED <<array,change,escapes,pops>>
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Use == (~escapes \/ Fault="escape") /\ (pops=1 \/ Fault="second-pop")
\* The result includes the remaining header if another use observes it.
Ref == <<Head(array),array[3],IF pops=1 THEN array[2] ELSE 9,
         IF escapes THEN SubSeq(Tail(array),1,2-pops) ELSE <<>>>>
Snap == <<array[3],array[2],array[1]>>
Source == IF change THEN <<7>> \o Snap ELSE Snap
List == IF Fault="late" THEN Source ELSE Snap
Lowered == IF Use THEN <<List[3],List[1],List[2],<<>>>> ELSE Ref
Parity == done => Ref=Lowered
Report == done => Measure("private-triple","copy-headers",1,Bit(~Use),
                             <<Bit(change),Bit(escapes),pops>>)
====
