---- MODULE NativeSymbolArray ----
EXTENDS Integers, Sequences, FiniteSets
CONSTANT Fault
VARIABLES chunks, changed, dispatch, result
Vars == <<chunks, changed, dispatch, result>>
Lengths == {0, 1, 3}
Arrays == UNION { [1..n -> Lengths] : n \in 0..3 }

RECURSIVE Sum(_)
Sum(seq) == IF Len(seq) = 0 THEN 0 ELSE Head(seq) + Sum(Tail(seq))
Source == IF dispatch = "canonical" THEN Sum(chunks) ELSE Len(chunks)
Scalarized ==
    CASE dispatch = "custom" /\ Fault # "ignore-dispatch" -> Source
      [] Fault = "read-after-replacement" /\ Len(chunks) > 0 ->
             Sum(<<changed>> \o Tail(chunks))
      [] Fault = "drop-final-item" /\ Len(chunks) > 0 ->
             Sum(SubSeq(chunks, 1, Len(chunks) - 1))
      [] OTHER -> Sum(chunks)
Init ==
    /\ chunks \in Arrays /\ changed \in Lengths
    /\ dispatch \in {"canonical", "custom"} /\ result = -1
Evaluate ==
    /\ result = -1 /\ result' = Scalarized
    /\ UNCHANGED <<chunks, changed, dispatch>>
Done == /\ result # -1 /\ UNCHANGED Vars
Spec == Init /\ [][Evaluate \/ Done]_Vars /\ WF_Vars(Evaluate)
Parity == result = -1 \/ result = Source
EventuallyDone == <>(result # -1)
====
