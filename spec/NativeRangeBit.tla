---- MODULE NativeRangeBit ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* range_lz::Encoder::bit. Offsets are relative to the low endpoint.
\* Both ends of both subintervals are checked, before delayed carries.
VARIABLES p, span, bit, rate, last, width, updated
vars == <<p,span,bit,rate,last,width,updated>>
Init == /\ p \in {128,448,1024,1600,1920} /\ span \in {33554432,33555233}
        /\ bit \in BOOLEAN /\ rate \in {8,16} /\ last \in BOOLEAN
        /\ width=0 /\ updated=0
Bound == (span \div 2048)*p
Portion == IF bit THEN span-Bound ELSE Bound
Normalize == Portion<16777216
Adjust(x,r) == IF x THEN p-(p \div r) ELSE p+((2048-p) \div r)
Done == width>0
Next == \/ /\ ~Done
           /\ width'=IF Normalize THEN Portion*256 ELSE Portion
           /\ updated'=Adjust(bit,IF Fault="rate" THEN 8 ELSE rate)
           /\ UNCHANGED <<p,span,bit,rate,last>>
        \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Code == (IF bit THEN Bound ELSE 0)+(IF last THEN Portion-1 ELSE 0)
Read == IF Fault="boundary" THEN Code>Bound ELSE Code>=Bound
Parity == Done =>
    /\ Read=bit /\ updated=Adjust(Read,rate) /\ updated \in 1..2047
    /\ width>=16777216 /\ (IF Normalize THEN width \div 256 ELSE width)=Portion
Report == Done => Measure("range-bit","normalizations",0,Bit(Normalize),<<p,span,Bit(bit),rate>>)
====
