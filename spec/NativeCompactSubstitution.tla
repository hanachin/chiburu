---- MODULE NativeCompactSubstitution ----
EXTENDS Integers, Sequences, FiniteSets
CONSTANT Fault
VARIABLES keys, input, erase, eligible, at, output, lo, hi, done
Vars == <<keys, input, erase, eligible, at, output, lo, hi, done>>
Words == {<<97>>, <<97,98>>, <<98>>, <<98,97>>, <<0>>, <<255>>}
Prefix(a,b) == Len(a) <= Len(b) /\ a = SubSeq(b,1,Len(a))
PrefixFree == \A a,b \in keys : a # b => ~Prefix(a,b)
Replacement(w) == IF erase THEN <<>> ELSE IF w[1] = 97 THEN <<88>> ELSE <<89,90>>
Fits(w,i) == Len(w) <= Len(input)-i /\ w = SubSeq(input,i+1,i+Len(w))
Matches(i) == {w \in keys : Fits(w,i)}
RECURSIVE Reference(_)
Reference(i) ==
  IF i = Len(input) THEN [bytes |-> <<>>, lo |-> -1, hi |-> -1]
  ELSE IF Matches(i) = {}
       THEN LET tail == Reference(i+1)
            IN [bytes |-> <<input[i+1]>> \o tail.bytes, lo |-> tail.lo, hi |-> tail.hi]
       ELSE LET word == CHOOSE w \in Matches(i) : TRUE
                tail == Reference(i+Len(word))
            IN [bytes |-> Replacement(word) \o tail.bytes,
                lo |-> IF tail.lo = -1 THEN i ELSE tail.lo,
                hi |-> IF tail.lo = -1 THEN i+Len(word) ELSE tail.hi]
Init ==
  /\ keys \in {s \in SUBSET Words : Cardinality(s) <= 3}
  /\ input \in UNION {[1..n -> {0,97,98,255}] : n \in 0..3}
  /\ erase \in BOOLEAN
  /\ eligible = (PrefixFree \/ Fault = "allow-prefix")
  /\ at = 0 /\ output = <<>> /\ lo = -1 /\ hi = -1
  /\ done = ~eligible
Candidates ==
  {w \in Matches(at) :
    (Fault # "drop-high" \/ w[1] < 128)
    /\ (Fault # "delete-is-miss" \/ Replacement(w) # <<>>)}
Advance ==
  /\ ~done
  /\ UNCHANGED <<keys,input,erase,eligible>>
  /\ IF at = Len(input)
     THEN /\ done' = TRUE /\ UNCHANGED <<at,output,lo,hi>>
     ELSE /\ UNCHANGED done
          /\ IF Candidates = {}
             THEN /\ at' = at+1 /\ output' = Append(output,input[at+1])
                  /\ UNCHANGED <<lo,hi>>
             ELSE LET word == CHOOSE w \in Candidates : TRUE
                  IN /\ at' = at+Len(word)
                     /\ output' = output \o Replacement(word)
                     /\ lo' = at
                     /\ hi' = IF Fault = "wrong-last-end" THEN at ELSE at'
Spec == Init /\ [][Advance \/ (done /\ UNCHANGED Vars)]_Vars /\ WF_Vars(Advance)
Parity ==
  /\ eligible = PrefixFree
  /\ (done /\ eligible =>
      /\ output = Reference(0).bytes /\ lo = Reference(0).lo /\ hi = Reference(0).hi)
EventuallyDone == <>done
====
