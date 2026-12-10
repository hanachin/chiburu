---- MODULE NativeLiveMap ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES input, watch, pos, result, expected, outcome, observedLength
Vars == <<input,watch,pos,result,expected,outcome,observedLength>>
Samples == {<<>>, <<1>>, <<1,2>>, <<2,3,4>>, <<3,2,1>>, <<5,0,1>>}
Init == /\ input \in Samples /\ watch \in 1..(Len(input)+1)
        /\ pos = 1 /\ result = input /\ expected = input
        /\ outcome = "running" /\ observedLength = Len(input)
Read(xs) == IF watch > Len(xs) THEN 0 ELSE xs[watch]
Run == /\ outcome = "running" /\ pos <= Len(input)
       /\ LET read == Read(IF Fault = "stale-alias" THEN input ELSE result)
              value == result[pos]+read
              oracle == expected[pos]+Read(expected)
          IN /\ expected' = IF oracle <= 8 THEN [expected EXCEPT ![pos] = oracle] ELSE expected
             /\ result' = IF value <= 8 \/ Fault = "write-on-error"
                           THEN [result EXCEPT ![pos] = value] ELSE result
             /\ outcome' = IF value > 8 THEN "range" ELSE "running"
             /\ pos' = IF value > 8 THEN pos ELSE pos+1
       /\ observedLength' = IF Fault = "short-view" THEN pos-1 ELSE Len(input)
       /\ UNCHANGED <<input,watch>>
Finish == /\ outcome = "running" /\ pos > Len(input)
          /\ outcome' = "done"
          /\ UNCHANGED <<input,watch,pos,result,expected,observedLength>>
Next == Run \/ Finish \/ (outcome # "running" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == result = expected /\ observedLength = Len(input)
EventuallyDone == <>(outcome # "running")
====
