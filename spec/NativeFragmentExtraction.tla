---- MODULE NativeFragmentExtraction ----
EXTENDS OptimizationCosts
CONSTANT Fault

\* A matched fragment may carry a stack input, a live local update,
\* a literal, or an accessor selector. The caller must restore the live
\* local even if the fragment leaves via a continuation tag.
VARIABLES mode,sites,site,exit,live,phase
vars == <<mode,sites,site,exit,live,phase>>
Init ==
    /\ mode \in {"straight","literal","accessor","stack","closed"}
    /\ sites \in {4,16} /\ site \in 1..sites
    /\ exit \in BOOLEAN /\ live \in BOOLEAN /\ phase = "match"
Next == \/ /\ phase = "match" /\ phase' = "call"
           /\ UNCHANGED <<mode,sites,site,exit,live>>
        \/ (phase = "call" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(phase = "call")
Value(i) == CASE mode = "literal" -> i
              [] mode = "accessor" -> 5 + (i % 2)
              [] mode = "stack" -> 2*i
              [] OTHER -> 3
Input(i) == IF mode = "accessor" THEN i % 2 ELSE Value(i)
Run(i) == <<Value(i)+1, IF live THEN Value(i) ELSE 9, exit>>
Helper(v) ==
    LET x == IF mode = "accessor" THEN 5+v ELSE v
    IN <<x+1,x,Bit(exit)>>
Extract ==
    LET out == Helper(Input(IF Fault="site" THEN 1 ELSE site))
    IN <<out[1],IF live /\ (Fault # "forget" \/ ~exit) THEN out[2] ELSE 9,
         out[3] = (IF Fault="tag" THEN 0 ELSE 1)>>
Parity == phase="call" => Extract = Run(site)
\* Changed operations per call. Accessor counts stop at its invocation;
\* its implementation is additional work. For a branching fragment one
\* continuation tag and the br_table dispatch are always necessary.
Report == phase="call" =>
    LET input == Bit(mode \in {"stack","literal","accessor"})
        output == 2*Bit(live)
        tag == 2*Bit(exit)
        f == <<sites,Bit(exit),Bit(live)>>
    IN /\ Measure("outline-" \o mode,"boundary-ops",0,1+input+output+tag,f)
       /\ (mode="straight" /\ ~live /\ ~exit =>
           Pair("straight-body",sites*24,24+4+2*sites,0,1,f))
       \* The same constant suffix is moved to an adapter. Prefix =
       \* one argument, suffix = four two-byte literals. The direct call
       \* and signature indices all fit one byte, the type already exists.
       /\ (sites=16 => Pair("constant-adapter",10*sites,2*sites+2+8+2+4,5,7,f))
====
