---- MODULE NativeArrayCompact ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES input, inPlace, output, source, changed, done
Vars == <<input,inPlace,output,source,changed,done>>
Elements == {"nil","false","value"}
Init == /\ input \in {<<>>} \cup {<<a>> : a \in Elements}
                            \cup {<<a,b,c>> : a,b,c \in Elements}
        /\ inPlace \in BOOLEAN /\ source = input /\ output = <<>>
        /\ changed = FALSE /\ done = FALSE
Expected == SelectSeq(input, LAMBDA x: x # "nil")
Compact == /\ ~done /\ done' = TRUE
           /\ output' = SelectSeq(input, LAMBDA x: x # "nil" /\ (Fault # "drop-false" \/ x # "false"))
           /\ source' = IF inPlace \/ Fault = "edit-copy" THEN output' ELSE input
           /\ changed' = (Len(output') # Len(input) \/ Fault = "always-changed")
           /\ UNCHANGED <<input,inPlace>>
Next == Compact \/ (done /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == done => /\ output = Expected
                  /\ source = IF inPlace THEN Expected ELSE input
                  /\ changed = (Len(input) # Len(Expected))
EventuallyDone == <>done
====
