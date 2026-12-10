---- MODULE NativeParamsCopy ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES seed, arrays, reference, originalKey, copyKey, savedSize, popped, step
Vars == <<seed,arrays,reference,originalKey,copyKey,savedSize,popped,step>>
Init == /\ seed \in {<<>>, <<1>>, <<1,2>>, <<2,1,2>>}
        /\ arrays = [i \in 1..2 |-> seed]
        /\ reference = 0 /\ originalKey = 0 /\ copyKey = 0
        /\ savedSize = 0 /\ popped = 0 /\ step = 0
Convert == /\ step = 0
           /\ reference' = IF Fault = "deep-copy" THEN 2 ELSE 1
           /\ savedSize' = Len(arrays[reference'])
           /\ step' = 1 /\ UNCHANGED <<seed,arrays,originalKey,copyKey,popped>>
Push == /\ step = 1 /\ copyKey' = 1
        /\ originalKey' = IF Fault = "alias-outer" THEN 1 ELSE originalKey
        /\ arrays' = [arrays EXCEPT ![reference] = Append(@,3)]
        /\ savedSize' = IF Fault = "reread-count" THEN Len(arrays'[reference]) ELSE savedSize
        /\ step' = 2 /\ UNCHANGED <<seed,reference,popped>>
Pop == /\ step = 2 /\ Len(arrays[1]) > 0
       /\ popped' = arrays[1][Len(arrays[1])]
       /\ arrays' = [arrays EXCEPT ![1] = IF Fault = "no-pop" THEN @ ELSE SubSeq(@,1,Len(@)-1)]
       /\ step' = 3 /\ UNCHANGED <<seed,reference,originalKey,copyKey,savedSize>>
Next == Convert \/ Push \/ Pop \/ (step = 3 /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ originalKey = 0
          /\ step >= 1 => savedSize = Len(seed)
          /\ step >= 2 => copyKey = 1
          /\ step = 2 => arrays[1] = Append(seed,3)
          /\ step = 3 => popped = 3 /\ arrays[reference] = seed
EventuallyDone == <>(step = 3)
====
