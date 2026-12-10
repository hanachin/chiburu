---- MODULE NativeIntegerLiterals ----
EXTENDS Naturals, Sequences
CONSTANT Fault
VARIABLES literal, global, mutable, now, result, phase
Vars == <<literal, global, mutable, now, result, phase>>
Operands == [width: {32, 64}, bits: 0..1]

Init == /\ literal \in Operands /\ global \in Operands /\ mutable \in BOOLEAN
        /\ now = global /\ result = <<>> /\ phase = 0
CanReuse == /\ (~mutable \/ Fault = "mutable-global")
            /\ (global.width = literal.width \/ Fault = "wrong-width")
            /\ (global.bits = literal.bits \/ Fault = "wrong-bits")
Write == /\ phase = 0 /\ phase' = 1
         /\ now' = IF mutable THEN [global EXCEPT !.bits = 1 - @] ELSE global
         /\ UNCHANGED <<literal, global, mutable, result>>
Read == /\ phase = 1 /\ phase' = 2
        /\ result' = <<IF CanReuse THEN now ELSE literal>>
        /\ UNCHANGED <<literal, global, mutable, now>>
Next == Write \/ Read \/ (phase = 2 /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase = 2 => result = <<literal>>
EventuallyDone == <>(phase = 2)
====
