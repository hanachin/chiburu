---- MODULE NativeArraySplice ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES old, value, alias, read, start, count, items, done
Vars == <<old,value,alias,read,start,count,items,done>>
Inputs == {<<>>, <<1>>, <<1,2>>}
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Valid == start >= 0 /\ count >= 0
ExpectedRead ==
    IF ~Valid \/ start > Len(old) THEN <<"nil",<<>>>>
    ELSE <<"array",SubSeq(old,start+1,Min(Len(old),start+count))>>
ExpectedValue ==
    IF ~Valid THEN old
    ELSE SubSeq(old,1,Min(start,Len(old))) \o
         [i \in 1..Max(start-Len(old),0) |-> 0] \o
         items \o SubSeq(old,Min(start+count,Len(old))+1,Len(old))
Init == /\ old \in Inputs /\ value = old /\ alias = old
        /\ start \in -1..3 /\ count \in -1..3 /\ items \in Inputs
        /\ read = <<"pending",<<>>>> /\ done = FALSE
Splice ==
    LET prefix == Min(start,Len(value))
        tail == Max(Len(value)-prefix-count,0)
        extra == Max(start-prefix,0)
        gap == IF Fault = "skip-gap" THEN <<>> ELSE [i \in 1..extra |-> 0]
        window == IF ~Valid \/ start > Len(value)
                  THEN <<IF Fault = "nil-as-empty" THEN "array" ELSE "nil",<<>>>>
                  ELSE <<"array",SubSeq(value,start+1,start+Min(count,Len(value)-start))>>
    IN /\ ~done
       /\ read' = window
       /\ value' = IF Valid
                   THEN SubSeq(value,1,prefix) \o gap \o items \o
                        SubSeq(value,Len(value)-tail+1,Len(value))
                   ELSE value
       /\ alias' = IF Fault = "stale-alias" THEN alias ELSE value'
       /\ done' = TRUE
       /\ UNCHANGED <<old,start,count,items>>
Next == Splice \/ (done /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == done => /\ read = ExpectedRead /\ value = ExpectedValue /\ alias = value
EventuallyDone == <>done
====
