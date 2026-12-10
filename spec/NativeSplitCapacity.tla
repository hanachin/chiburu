---- MODULE NativeSplitCapacity ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES text, sep, limit, offset, parts, done
Vars == <<text,sep,limit,offset,parts,done>>
Samples == {<<>>, <<1>>, <<1,1>>, <<1,1,1>>, <<1,2,1,2>>, <<2,2,2,2,2>>}
Init == /\ text \in Samples /\ sep \in Samples \ {<<>>}
        /\ limit \in {-1,0,1,2,5} /\ offset = 1 /\ parts = <<>> /\ done = FALSE
Bound == Len(text) \div Len(sep) + IF Fault = "underallocate" THEN 0 ELSE 1
Capacity == IF limit > 0 /\ limit < Bound THEN limit ELSE Bound
Hits == {i \in offset..(Len(text)-Len(sep)+1) : SubSeq(text,i,i+Len(sep)-1) = sep}
Find == CHOOSE i \in Hits : \A j \in Hits : i <= j
Split == /\ ~done
         /\ IF Len(text) = 0 THEN /\ done' = TRUE /\ UNCHANGED <<offset,parts>>
             ELSE IF Hits = {} \/ Len(parts)+1 = limit
                  THEN /\ parts' = Append(parts,SubSeq(text,offset,Len(text)))
                       /\ done' = TRUE /\ UNCHANGED offset
                  ELSE /\ parts' = Append(parts,SubSeq(text,offset,Find-1))
                       /\ offset' = Find + IF Fault = "overlap" THEN 1 ELSE Len(sep)
                       /\ done' = FALSE
         /\ UNCHANGED <<text,sep,limit>>
Next == Split \/ (done /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == Len(parts) <= Capacity
EventuallyDone == <>done
====
