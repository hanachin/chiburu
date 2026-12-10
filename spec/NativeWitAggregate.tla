---- MODULE NativeWitAggregate ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES values, index, phase, size, wire, calls
Vars == <<values,index,phase,size,wire,calls>>
Records == {<<1,1>>, <<2,2>>, <<3,0>>, <<256,1>>, <<4,3>>}
Width(r) == 5 + (CASE r[2] = 0 -> 0 [] r[2] = 1 -> 1 [] OTHER -> 3)
Valid(r) == r[1] <= 255 /\ r[2] # 3
RECURSIVE Bytes(_, _)
Bytes(xs, n) == IF n = 0 THEN 0 ELSE Bytes(xs,n-1) + Width(xs[n])
Limit == 18
Admitted == Len(values) <= 2 /\ (\A i \in 1..Len(values): Valid(values[i]))
            /\ 4 + Bytes(values, Len(values)) <= Limit
Init == /\ values \in UNION {[1..n -> Records]: n \in 0..3}
        /\ index = 0 /\ phase = "measure" /\ size = 4 /\ wire = <<>> /\ calls = 0
Measure == /\ phase = "measure" /\ index < Len(values)
           /\ LET r == values[index+1] IN
              /\ phase' = IF (~Valid(r) /\ Fault # "ignore-field")
                             \/ (size + Width(r) > Limit /\ Fault # "ignore-limit")
                             \/ Len(values) > 2 THEN "done" ELSE "measure"
              /\ size' = size + Width(r)
           /\ index' = index+1 /\ UNCHANGED <<values,wire,calls>>
Start == /\ phase = "measure" /\ index = Len(values)
         /\ phase' = "write" /\ index' = 0
         /\ wire' = <<Len(values)>> /\ UNCHANGED <<values,size,calls>>
Copy == /\ phase = "write" /\ index < Len(values)
        /\ LET r == values[index+1] IN
           wire' = wire \o (IF Fault = "swap-fields" THEN <<r[2],r[1]>> ELSE r)
        /\ index' = index+1 /\ UNCHANGED <<values,phase,size,calls>>
Send == /\ phase = "write" /\ index = Len(values)
        /\ phase' = "done" /\ calls' = 1
        /\ UNCHANGED <<values,index,size,wire>>
Next == Measure \/ Start \/ Copy \/ Send \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
RECURSIVE Flatten(_, _)
Flatten(xs,n) == IF n=0 THEN <<>> ELSE Flatten(xs,n-1) \o xs[n]
Parity == phase = "done" => ((calls = 1) = Admitted)
          /\ (calls = 1 => (wire = <<Len(values)>> \o Flatten(values,Len(values))
                           /\ size = 4 + Bytes(values,Len(values))))
EventuallyDone == <>(phase = "done")
====
