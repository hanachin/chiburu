---- MODULE NativeStackForward ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* locals::forward_values uses the stack height above the saved value.
\* Positive values push a constant, zero pops. A negative read depth or
\* a write to the same local ends the search for a forwarding site.
Programs == {<<>>,<<2,0>>,<<2,3,0,0>>,<<0>>,<<0,2>>,<<2>>,<<9>>}
VARIABLES code, later, value, i, height, safe
vars == <<code,later,value,i,height,safe>>
Init == /\ code \in Programs /\ later \in BOOLEAN /\ value \in {0,1}
        /\ i = 1 /\ height = 0 /\ safe = TRUE
Done == i > Len(code)
Step ==
    /\ ~Done /\ i' = i+1
    /\ safe' = (safe /\ (code[i] # 9 \/ Fault = "overwrite")
                    /\ (code[i] # 0 \/ height > 0 \/ Fault = "borrow"))
    /\ height' = IF code[i] = 9 THEN height ELSE IF code[i] = 0 THEN IF height = 0 THEN 0 ELSE height-1 ELSE height+1
    /\ UNCHANGED <<code,later,value>>
Next == Step \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Forward == safe /\ (height = 0 \/ Fault = "height")
KeepWrite == ~Forward \/ (later /\ Fault # "lose-save")
\* Execute both versions including the live stack prefix. 9 overwrites
\* the local, 0 consumes the top of the stack.
RECURSIVE Eval(_,_)
Eval(s,xs) == IF xs = <<>> THEN s ELSE
   LET x == Head(xs)
       t == CASE x = 9 -> [s EXCEPT !.slot = 8]
              [] x = 0 -> [s EXCEPT !.stack = SubSeq(@,1,Len(@)-1)]
              [] OTHER -> [s EXCEPT !.stack = Append(@,x)]
   IN Eval(t,Tail(xs))
Run(f,k) ==
    LET r == Eval([slot |-> IF k THEN value ELSE 7,
                   stack |-> IF f THEN <<6,value>> ELSE <<6>>],code)
    IN <<IF f THEN r.stack ELSE Append(r.stack,r.slot), IF later THEN r.slot ELSE 0>>
Parity == Done => Run(FALSE,TRUE) = Run(Forward,KeepWrite)
Report == Done =>
    LET n == Bit(KeepWrite) + Bit(~Forward)
    IN Pair("stack-forward",4,2*n,2,n,<<Bit(later),Len(code),Bit(safe)>>)
====
