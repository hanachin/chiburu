---- MODULE NativeByteExclusion ----
EXTENDS Integers, Sequences, FiniteSets
CONSTANT Fault
VARIABLES words, input, dotall, at, actual, expected, admitted, done
Vars == <<words,input,dotall,at,actual,expected,admitted,done>>
Words == {<<>>,<<97>>,<<98>>,<<10>>,<<97,98>>,<<98,97>>,<<255>>}
Blocked == {w[1] : w \in {v \in words : Len(v)=1}}
Redundant == \A w \in words : Len(w)>0 /\ w[1] \in Blocked
Fits(w) == Len(w)<=Len(input)-at /\ w=SubSeq(input,at+1,at+Len(w))
Dot == dotall \/ input[at+1]#10
Init ==
 /\ words \in {s \in SUBSET Words : Cardinality(s)<=3}
 /\ input \in UNION {[1..n -> {10,97,98,255}] : n \in 0..3}
 /\ dotall \in BOOLEAN
 /\ admitted = (Redundant \/ Fault="allow-tail")
 /\ at = 0 /\ actual = <<>> /\ expected = <<>> /\ done = ~admitted
Advance ==
 /\ ~done
 /\ UNCHANGED <<words,input,dotall,admitted>>
 /\ IF at=Len(input)
    THEN /\ done'=TRUE /\ UNCHANGED <<at,actual,expected>>
    ELSE /\ UNCHANGED done /\ at'=at+1
         /\ actual'=Append(actual,
              (Fault="ignore-newline" \/ Dot) /\
              (Fault="retain-blocked" \/ input[at+1] \notin Blocked))
         /\ expected'=Append(expected,Dot /\ ~\E w \in words : Fits(w))
Spec == Init /\ [][Advance \/ (done /\ UNCHANGED Vars)]_Vars /\ WF_Vars(Advance)
Parity == admitted=Redundant /\ (done /\ admitted => actual=expected)
EventuallyDone == <>done
====
