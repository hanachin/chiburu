---- MODULE NativeHashEdits ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES seed, key, table, order, copy, removed, step
Vars == <<seed, key, table, order, copy, removed, step>>
Keys == {1, 2, 3}
Seeds == {<<>>, <<1>>, <<1,2>>, <<2,1>>, <<1,2,3>>}
Present(xs,k) == \E i \in 1..Len(xs): xs[i] = k
SeedTable == [k \in Keys |-> IF Present(seed,k) THEN k ELSE 0]
Without(xs,k) == SelectSeq(xs, LAMBDA item: item # k)
Empty == [k \in Keys |-> 0]
Init == /\ seed \in Seeds /\ key \in Keys
        /\ table = SeedTable /\ order = seed /\ copy = <<Empty, <<>>>>
        /\ removed = 0 /\ step = 0
Copy == /\ step = 0 /\ copy' = <<table,order>> /\ step' = 1
        /\ UNCHANGED <<seed,key,table,order,removed>>
Delete == /\ step = 1 /\ removed' = table[key]
          /\ table' = IF Fault = "stale-bucket" THEN table ELSE [table EXCEPT ![key] = 0]
          /\ order' = IF Fault = "stale-order" THEN order ELSE Without(order,key)
          /\ copy' = IF Fault = "alias-copy" THEN <<table',order'>> ELSE copy
          /\ step' = 2 /\ UNCHANGED <<seed,key>>
Insert == /\ step = 2 /\ table' = [table EXCEPT ![key] = 9]
          /\ order' = Append(order,key) /\ step' = 3
          /\ UNCHANGED <<seed,key,copy,removed>>
Clear == /\ step = 3 /\ table' = Empty
         /\ order' = IF Fault = "clear-order" THEN order ELSE <<>>
         /\ step' = 4 /\ UNCHANGED <<seed,key,copy,removed>>
Next == Copy \/ Delete \/ Insert \/ Clear \/ (step = 4 /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ \A k \in Keys: (table[k] # 0) = Present(order,k)
          /\ step >= 1 => copy = <<SeedTable,seed>>
          /\ step >= 2 => removed = SeedTable[key]
          /\ step = 2 => order = Without(seed,key)
          /\ step = 3 => order = Append(Without(seed,key),key) /\ table[key] = 9
          /\ step = 4 => table = Empty /\ order = <<>>
EventuallyDone == <>(step = 4)
====
