---- MODULE NativeEntropyStep ----
EXTENDS OptimizationCosts
CONSTANT Fault
\* entropy::encode. The 254 absent symbols have zero frequency.
\* The bounded interval of states needs at most one renormalization.
VARIABLES a,b,symbol,state,encoded
vars == <<a,b,symbol,state,encoded>>
Base == 8388608
Init == /\ a \in {1,4,1023} /\ b \in {1,4,1023} /\ symbol \in 0..1
        /\ state \in {Base,Base+1,Base+255,2*Base-1} /\ encoded=0
Cut == 1+(a*1022) \div (a+b)
Frequency(x) == IF x=0 THEN Cut ELSE 1024-Cut
Start(x) == IF x=0 THEN 0 ELSE Cut
Emit == state \div 2097152 >= Frequency(symbol)
Low == IF Emit THEN state \div 256 ELSE state
Encode == (Low \div Frequency(symbol))*1024 + (Low%Frequency(symbol)) +
          (IF Fault="start" THEN 0 ELSE Start(symbol))
Done == encoded#0
Next == \/ /\ ~Done /\ encoded'=Encode /\ UNCHANGED <<a,b,symbol,state>>
        \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyDone == <>Done
Decoded == Bit(encoded%1024 >= Cut)
Partial == Frequency(Decoded)*(encoded \div 1024) + ((encoded%1024) - Start(Decoded))
Restore == IF Partial<Base THEN Partial*256+(IF Fault="byte" THEN 0 ELSE state%256) ELSE Partial
Parity == Done => /\ Decoded=symbol /\ Restore=state /\ (Partial<Base) = Emit
                  /\ encoded>=Base
Report == Done => Measure("entropy","stream-bytes",1,Bit(Emit),<<a,b,symbol,state>>)
====
