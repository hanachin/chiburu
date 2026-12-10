---- MODULE NativeBacktrace ----
EXTENDS Sequences
CONSTANT Fault
VARIABLES explicit, kind, captured, message, phase
Vars == <<explicit,kind,captured,message,phase>>
Original == IF explicit THEN <<"manual">> ELSE <<"raise","call">>
Init == /\ explicit \in BOOLEAN /\ kind \in {"user","intrinsic"}
        /\ captured = <<>> /\ message = "pending" /\ phase = "raise"
Capture ==
    /\ phase = "raise" /\ phase' = "rescue"
    /\ captured' = IF explicit /\ Fault # "replace-explicit" THEN <<"manual">>
                    ELSE IF Fault = "lose-caller" THEN <<"raise">> ELSE <<"raise","call">>
    /\ message' = IF kind = "intrinsic" /\ Fault # "reuse-message" THEN "private" ELSE "source"
    /\ UNCHANGED <<explicit,kind>>
Reraise ==
    /\ phase = "rescue" /\ phase' = "done"
    /\ captured' = IF Fault = "recapture" THEN <<"rescue">> ELSE captured
    /\ UNCHANGED <<explicit,kind,message>>
Next == Capture \/ Reraise \/ (phase = "done" /\ UNCHANGED Vars)
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Parity == phase # "raise" =>
    /\ captured = Original /\ message = IF kind = "intrinsic" THEN "private" ELSE "source"
EventuallyDone == <>(phase = "done")
====
