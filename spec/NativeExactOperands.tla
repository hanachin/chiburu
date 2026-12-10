---- MODULE NativeExactOperands ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES raw, index, inputs, phase, byte, array, outcome
Vars == <<raw,index,inputs,phase,byte,array,outcome>>
\* Small signed interval models the runtime boundary without TLC integer overflow.
Low == -8
High == 7
Samples == {Low-1, Low, -3, -2, -1, 0, 1, 2, High, High+1, 32, -32}
Fits(n) == Low <= n /\ n <= High
Position == IF index < 0 THEN Len(raw)+index ELSE index
ByteAt == IF 0 <= Position /\ Position < Len(raw) THEN raw[Position+1] ELSE -1
Init == /\ raw \in {<<>>, <<0>>, <<255,128>>}
        /\ index \in Samples
        /\ inputs \in {<<a,b>> : a \in Samples, b \in Samples}
        /\ phase = "index" /\ byte = -1 /\ array = <<>> /\ outcome = "pending"
Index == /\ phase = "index" /\ phase' = "array"
         /\ byte' = IF Fault = "unsigned-index" /\ index < 0 THEN -1 ELSE ByteAt
         /\ UNCHANGED <<raw,index,inputs,array,outcome>>
Valid == \A i \in DOMAIN inputs : Fits(inputs[i])
Allocate == /\ phase = "array" /\ phase' = "done"
            /\ outcome' = IF Valid \/ Fault = "unchecked" THEN "ok" ELSE "range"
            /\ array' = IF outcome' = "ok" THEN inputs
                        ELSE IF Fault = "partial-array" THEN <<inputs[1]>> ELSE <<>>
            /\ UNCHANGED <<raw,index,inputs,byte>>
Next == Index \/ Allocate \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ phase # "index" => byte = ByteAt
          /\ phase = "done" => (IF Valid THEN outcome = "ok" /\ array = inputs
                                            ELSE outcome = "range" /\ array = <<>>)
EventuallyDone == <>(phase = "done")
====
