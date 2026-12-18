---- MODULE NativeOperandFrame ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* families::share and frame::Encoding. One varying unsigned operand,
\* three rows, and candidates with byte- and halfword-width differences.
VARIABLES values, row, phase
vars == <<values,row,phase>>
Init == /\ values \in {<<0,1,2>>,<<3,3,3>>,<<5,8,11>>,<<300,301,309>>,
                       <<300,601,309>>,<<3,260,261>>,<<128,130,129>>}
        /\ row \in 0..2 /\ phase = "choose"
Next == \/ /\ phase="choose" /\ phase'="decode" /\ UNCHANGED <<values,row>>
        \/ (phase="decode" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>(phase="decode")
Base == values[1]
Stride == values[2] - Base
Affine == (Fault = "first-two" \/ values[3] = Base + 2*Stride)
Narrow == \A i \in DOMAIN values : values[i]-Base < 256
Width == IF Narrow \/ Fault = "truncate" THEN 1 ELSE 2
Bias == IF Narrow THEN Base ELSE 0
Packed == [i \in 1..3 |-> (values[i]-Bias) % (IF Width=1 THEN 256 ELSE 65536)]
Get == IF Affine THEN Base+row*Stride ELSE
          Packed[1+row] + (IF Fault="no-bias" THEN 0 ELSE Bias)
Parity == phase="decode" => Get=values[1+row]
\* Cost inside the shared body. A table read receives its row
\* address, an affine column receives its row number.
Report == phase="decode" =>
    LET read == IF Affine THEN IF Stride=0 THEN 1 ELSE
                     1+2*Bit(Stride#1)+2*Bit(Base#0)
                ELSE 2+2*Bit(Bias#0)
    IN /\ Measure(IF Affine THEN "affine" ELSE "biased-table","ops",1,read,values)
       /\ Measure("frame-column","data-bytes",12,IF Affine THEN 0 ELSE 3*Width,values)
====
