---- MODULE NativePackedRuns ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* packing::compress. One short literal prefix, an overlapping match
\* against that prefix, then the five literals left by longest_match.
\* The final literal-only command has a token even for an empty tail.
VARIABLES seed, length, out
vars == <<seed,length,out>>
Init == /\ seed \in UNION {[1..n -> {0,255}] : n \in 1..3}
        /\ length \in {7,18,19,20}
        /\ out = seed
D == Len(seed)
Header == IF length<19 THEN length-4 ELSE 15
Extra == IF length>=19 /\ Fault#"extension" THEN length-19 ELSE 0
End == D+4+Header+Extra
Done == Len(out) = End
Next == \/ /\ ~Done
           /\ out' = Append(out,out[Len(out)+1-(IF Fault="distance" THEN 1 ELSE D)])
           /\ UNCHANGED <<seed,length>>
        \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Parity == Done => out = [i \in 1..(D+length) |-> seed[((i-1)%D)+1]]
Report == Done =>
    /\ Measure("packed-run","payload-bytes",D+length+5,1+D+1+Bit(length>=19)+1+5,seed \o <<length>>)
    /\ Measure("packed-run","match-writes",0,Len(out)-D,seed \o <<length>>)
====
