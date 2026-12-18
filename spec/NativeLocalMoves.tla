---- MODULE NativeLocalMoves ----
EXTENDS Naturals, Sequences
CONSTANT Fault

\* src/wasm_compact/locals.rs::moves. The run has no control entry inside
\* it. Local indices straddle the one-byte ULEB boundary. "observe"
\* models escaping the run; a later write cannot erase this observation.
Slots == {0,128}
Op(kind,i) == [op |-> kind, arg |-> i]
Get(i) == Op("get",i)
SetTo(i) == Op("set",i)
Tee(i) == Op("tee",i)
Drop == Op("drop",0)
Observe == Op("observe",0)
Size(x) == IF x.op \in {"drop","observe"} THEN 1 ELSE IF x.arg < 128 THEN 2 ELSE 3
Inputs == UNION {
    {<<SetTo(i),Get(j)>>, <<Get(i),SetTo(j)>>, <<Tee(i),Drop>>,
     <<Get(i),Drop>>, <<SetTo(i),SetTo(j)>>, <<Tee(i),SetTo(j)>>,
     <<SetTo(i),Observe,SetTo(j)>>, <<SetTo(i),Get(i),SetTo(j)>>}
    : i,j \in Slots}

Rewrite(xs) ==
    LET a == xs[1]
        b == xs[Len(xs)]
        same == a.arg = b.arg \/ Fault = "wrong-slot"
    IN CASE Len(xs) > 2 ->
              IF Fault = "cross-use" /\ same THEN <<Drop,xs[2],b>> ELSE xs
         [] b.op = "drop" ->
              IF a.op = "tee" THEN IF Fault = "lose-write" THEN <<Drop>> ELSE <<SetTo(a.arg)>>
              ELSE <<>>
         [] a.op = "get" /\ same -> <<>>
         [] b.op = "get" /\ same ->
              IF Fault = "extra-read" THEN <<Tee(a.arg), Get(a.arg), Drop>> ELSE <<Tee(a.arg)>>
         [] b.op = "set" /\ same -> IF a.op = "tee" THEN <<b>> ELSE <<Drop,b>>
         [] OTHER -> xs

Empty(loc,s) == [loc |-> loc, stack |-> s, seen |-> <<>>, bytes |-> 0, ops |-> 0]
Exec(state,x) ==
    LET s == state.stack
        v == s[Len(s)]
        l == state.loc
    IN [loc |-> IF x.op \in {"set","tee"} THEN [l EXCEPT ![x.arg] = v] ELSE l,
        stack |-> CASE x.op = "get" -> Append(s,l[x.arg])
                    [] x.op \in {"set","drop"} -> SubSeq(s,1,Len(s)-1)
                    [] OTHER -> s,
        seen |-> IF x.op = "observe" THEN Append(state.seen,l) ELSE state.seen,
        bytes |-> state.bytes + Size(x), ops |-> state.ops + 1]
RECURSIVE Run(_,_)
Run(init,xs) == IF xs = <<>> THEN init ELSE Run(Exec(init,Head(xs)), Tail(xs))

VARIABLES input, initial, before, after, done
vars == <<input,initial,before,after,done>>
Init == /\ input \in Inputs
        /\ initial \in {Empty(l,<<s,t>>) : l \in [Slots -> 0..1], s,t \in 0..1}
        /\ before = initial /\ after = initial /\ done = FALSE
Next == \/ /\ ~done /\ done' = TRUE
           /\ before' = Run(initial,input)
           /\ after' = Run(initial,Rewrite(input))
           /\ UNCHANGED <<initial,input>>
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Parity == /\ before.loc = after.loc /\ before.stack = after.stack /\ before.seen = after.seen
SizeBound == after.bytes <= before.bytes
InstructionBound == after.ops <= before.ops
EventuallyDone == <>done
====
