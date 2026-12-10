---- MODULE NativeConstantFloat ----
EXTENDS Integers, Sequences
CONSTANT Fault
VARIABLES n, numerator, denominator, kind, operation, admitted, result, done
Vars == <<n,numerator,denominator,kind,operation,admitted,result,done>>
Rel(a,b) == CASE operation="eq" -> a=b [] operation="ne" -> a#b
 [] operation="lt" -> a<b [] operation="le" -> a<=b
 [] operation="gt" -> a>b [] OTHER -> a>=b
Eligible == kind#"finite" \/ numerator%denominator=0
Reference == CASE kind="nan" -> operation="ne"
 [] kind="positive" -> Rel(-1,0)
 [] kind="negative" -> Rel(1,0)
 [] OTHER -> Rel(n*denominator,numerator)
Init ==
 /\ n \in -4..4 /\ numerator \in -5..5 /\ denominator \in {1,2}
 /\ kind \in {"finite","nan","positive","negative"}
 /\ operation \in {"eq","ne","lt","le","gt","ge"}
 /\ admitted = FALSE /\ result = FALSE /\ done = FALSE
Run ==
 /\ ~done /\ UNCHANGED <<n,numerator,denominator,kind,operation>>
 /\ admitted' = (Eligible \/ Fault="fractional")
 /\ result' = CASE kind="nan" -> IF Fault="nan-equal" THEN Rel(0,0) ELSE operation="ne"
    [] kind="positive" -> Rel(-1,0)
    [] kind="negative" -> IF Fault="negative-infinity" THEN Rel(-1,0) ELSE Rel(1,0)
    [] OTHER -> Rel(n,numerator\div denominator)
 /\ done' = TRUE
Spec == Init /\ [][Run \/ (done /\ UNCHANGED Vars)]_Vars /\ WF_Vars(Run)
Parity == done => admitted=Eligible /\ (admitted => result=Reference)
EventuallyDone == <>done
====
