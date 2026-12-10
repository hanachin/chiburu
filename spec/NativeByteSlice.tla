---- MODULE NativeByteSlice ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES text, offset, candidates, phase, output
Vars == <<text,offset,candidates,phase,output>>
Texts == {<<>>, <<1>>, <<1,2>>, <<3,4,1>>}
Position == IF offset < 0 THEN offset + Len(text) ELSE offset
Slice == IF Position < 0 \/ Position >= Len(text) THEN -1 ELSE text[Position+1]
Prefix(word) == Len(word) <= Len(text) /\ SubSeq(text,1,Len(word)) = word
Match == \E i \in 1..Len(candidates) : Prefix(candidates[i])
Candidates == {<<>>, <<<<1>>>>, <<<<2>>, <<1,2>>>>, <<<<2>>, <<>>>>}
Init == /\ text \in Texts /\ offset \in -5..5 /\ candidates \in Candidates
        /\ phase = "check" /\ output = <<-1,FALSE>>
Check == /\ phase = "check" /\ phase' = "done"
         /\ output' = <<IF Position = Len(text) /\ Fault = "allow-end" THEN 0 ELSE Slice,
                         IF Fault = "first-only" THEN Len(candidates)>0 /\ Prefix(candidates[1]) ELSE Match>>
         /\ UNCHANGED <<text,offset,candidates>>
Next == Check \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = "done" => output = <<Slice,Match>>
EventuallyDone == <>(phase = "done")
====
