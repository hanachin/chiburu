---- MODULE NativeArrayMap ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES input, inPlace, pos, output, phase
Vars == <<input,inPlace,pos,output,phase>>
Values == {-9, -8, -1, 0, 7, 8}
Fits(n) == -8 <= n /\ n <= 7
Mapped(n) == <<"integer", n>>
Old(n) == <<"string", n>>
Before == [i \in 1..Len(input) |-> Old(input[i])]
Init == /\ input \in {<<>>} \cup {<<n>> : n \in Values}
                       \cup {<<a,b,c>> : a,b,c \in Values}
        /\ inPlace \in BOOLEAN /\ pos = 1 /\ phase = "run"
        /\ output = IF inPlace THEN Before ELSE <<>>
Step == /\ phase = "run" /\ pos <= Len(input)
        /\ IF Fits(input[pos]) \/ Fault = "accept-overflow"
              THEN /\ output' = IF inPlace
                                THEN [output EXCEPT ![pos] = Mapped(input[pos])]
                                ELSE Append(output, Mapped(input[pos]))
                   /\ pos' = pos+1 /\ phase' = "run"
              ELSE /\ phase' = "range" /\ UNCHANGED pos
                   /\ output' = IF Fault = "discard-prefix" /\ inPlace
                                THEN Before
                                ELSE IF Fault = "overwrite-failed" /\ inPlace
                                     THEN [output EXCEPT ![pos] = Mapped(input[pos])]
                                     ELSE output
        /\ UNCHANGED <<input,inPlace>>
Finish == /\ phase = "run" /\ pos > Len(input)
          /\ phase' = "done" /\ UNCHANGED <<input,inPlace,pos,output>>
Next == Step \/ Finish \/ (phase # "run" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == /\ \A i \in 1..(pos-1) : Fits(input[i]) /\ output[i] = Mapped(input[i])
          /\ IF inPlace THEN /\ Len(output) = Len(input)
                             /\ \A i \in pos..Len(input) : output[i] = Old(input[i])
                        ELSE Len(output) = pos-1
          /\ phase = "range" => ~Fits(input[pos])
          /\ phase = "done" => pos = Len(input)+1
EventuallyDone == <>(phase # "run")
====
