---- MODULE NativeNumericFolding ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* simplify_generated::fold. For nonnegative i32 inputs an exact shift
\* into bit 30 changes the signed LEB width from one to five bytes.
VARIABLES x, y, operation, done, result
vars == <<x,y,operation,done,result>>
Init == /\ x \in {0,1,2,31,63,64,8192} /\ y \in {0,1,2,7,14,28,30,32,33}
        /\ operation \in {"add","shl","eq","if"}
        /\ result = 0 /\ done = FALSE
Reference == CASE operation = "add" -> x+y
               [] operation = "eq" -> Bit(x=y)
               [] operation = "if" -> IF x = 0 THEN 0 ELSE y
               [] OTHER -> x * 2^(IF y >= 32 THEN y-32 ELSE y)
\* Keep this domain within TLC's positive signed integer range.
InRange == operation # "shl" \/ x = 0 \/ (x = 1 /\ y < 31) \/ y % 32 <= 14
Fold == CASE operation = "add" -> x+y
          [] operation = "eq" -> Bit(y=x)
          [] operation = "if" -> IF (x # 0) = (Fault # "flip") THEN y ELSE 0
          [] OTHER -> x * 2^(IF Fault = "shift" /\ y >= 32 THEN 0 ELSE y % 32)
Next == \/ /\ ~done /\ done' = TRUE /\ result' = IF InRange THEN Fold ELSE 0
           /\ UNCHANGED <<x,y,operation>>
        \/ (done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>done
Parity == (done /\ InRange) => result = Reference
\* Count expression operators. A constant if executes its condition,
\* the if and one arm. Control delimiters are excluded from this count.
Report == (done /\ InRange) =>
    IF operation = "if"
    THEN Pair("constant-arm",Lit(x)+2+Lit(y)+1+Lit(0)+1,2+Lit(result)+1,3,1,<<x,y>>)
    ELSE Pair("binary-fold",Lit(x)+Lit(y)+1,Lit(result),3,1,<<x,y,Bit(operation="shl")>>)
====
